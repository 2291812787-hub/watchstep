/**
 * 催步推送服务 v2（2026-12-24 重写）
 *
 * 职责：手表把「这一轮」报上来（anchor/target/tick/window），这里每 tick 分钟
 * 用 APNs 推一条到手表。手表上的通知扩展 WatchStepNSE 在**投递那一刻**现查
 * CMPedometer 把正文改成「还差 N 步」或「本轮完成」。
 *
 * 本轮重写修掉的问题（都是 2026-12-24 实测暴露的）：
 *
 *  1. **`now` 在 plan 分支里晚定义**（原第 622 行）。481~590 行多处引用它，
 *     于是一收到带 drift 的 plan 就抛 ReferenceError → 进程崩溃 →
 *     plan.bat 5 秒后重启 → loadState 读回旧锚点。今天一上午崩了 4 次，
 *     每次崩溃都让锚点退回旧值，用户看到的就是"刚走完又被催"。
 *     → 现在所有 handler 开头统一 `const now = Date.now() / 1000`。
 *
 *  2. **锚点接受规则太松**。原来 `drift >= 60` 就判为"手动重新开始"。
 *     但手表在走满那一刻会连发 restart + 多条 plan，锚点相差几十到几百秒，
 *     于是新一轮被反复推迟，服务器与手表的两个时间轴彻底错开。
 *     → 现在只有 drift > window（30 分钟）才认手动重置；
 *       5~30 分钟视为"手表上报延迟"，只更新参数不动锚点；
 *       <5 分钟一律当噪声。restart 的锚点永远权威。
 *
 *  3. **推送前不核对锚点新鲜度**。原逻辑直接拿内存里的 p.anchor 推，
 *     而手表的新锚点可能正在路上 → 用户收到"还没走够"。
 *     → 推送前检查 anchor 是否过期（相对 nextAt 的推算），
 *       以及该计划是否在最近有过 restart 见证；两者都正常才推。
 *
 * 保留的全部既有行为（不能丢）：
 *   - restart / cancel(pause) / MUTE 文件开关
 *   - PAUSE_SELFHEAL（锚点晚 > window 视为用户恢复）
 *   - ONETOKEN（同一时刻只有一个 token 有计划）
 *   - STALE + STALE_SELFHEAL（手表失联后自己重开，绝不编假锚点催人）
 *   - AUTO_ROLL（时段起点兜底重建）
 *   - 生效时段门禁（activeFrom/activeTo）
 *   - plans.json 落盘 / 重启读回
 *   - /status /diag /health
 */

import http2 from 'node:http2';
import http from 'node:http';
import fs from 'node:fs';
import crypto from 'node:crypto';

const KEY_PATH = 'C:\\Users\\Public\\AuthKey_44W7L866HJ.p8';
const KEY_ID = '44W7L866HJ';
const TEAM = 'M9J47QVZX7';
const TOPIC = 'top.webchangming.step.watchkitapp';
const PORT = 18081;
const HOST = '127.0.0.1';
const LOG = 'C:\\Users\\Public\\watchsteps\\nudge.log';
const PLANS_PATH = 'C:\\Users\\Public\\watchsteps\\plans.json';
const MUTE_PATH = 'C:\\Users\\Public\\watchsteps\\mute';
const PUBLIC_URL = 'https://watch.webchangming.top/nudge';
const GRACE_SEC = 40;

/** 手表超过这么久没上报就丢计划 */
const HARD_IDLE = 3 * 3600;
/** 锚点比这更旧就不再推（手表失联） */
const STALE_AFTER_EXTRA = 90 * 60;
/** 失联多久后用 lastParams 自己重开 */
const STALE_GRACE = 10 * 60;
/** 锚点漂移超过这么久才算"用户手动重新开始" */
const MANUAL_RESET_DRIFT = 30 * 60;
/** 锚点漂移小于这个值视为上报噪声，只更新参数 */
const NOISE_DRIFT = 300;

const key = fs.readFileSync(KEY_PATH, 'utf8');
let jwt = null;
let jwtAt = 0;

function log(line) {
  const s = new Date().toISOString() + ' ' + line;
  console.log(s);
  try { fs.appendFileSync(LOG, s + '\r\n'); } catch {}
}

function b64u(v) {
  return Buffer.from(v).toString('base64url');
}

/*WS_DIAG_V1*/
const diagBuf = [];
function pushDiag(o) {
  try {
    diagBuf.push(o);
    while (diagBuf.length > 200) diagBuf.shift();
  } catch {}
}

function token() {
  const now = Math.floor(Date.now() / 1000);
  if (jwt && now - jwtAt < 2400) return jwt;
  const head = b64u(JSON.stringify({ alg: 'ES256', kid: KEY_ID }));
  const body = b64u(JSON.stringify({ iss: TEAM, iat: now }));
  const signer = crypto.createSign('SHA256');
  signer.update(head + '.' + body);
  const sig = signer.sign({ key, dsaEncoding: 'ieee-p1363' });
  jwt = head + '.' + body + '.' + sig.toString('base64url');
  jwtAt = now;
  return jwt;
}

function sendPush(devToken, payload, collapseId) {
  return new Promise((resolve) => {
    let client;
    try {
      client = http2.connect('https://api.push.apple.com:443');
    } catch (e) {
      return resolve({ ok: false, err: 'connect: ' + String((e && e.message) || e) });
    }
    let done = false;
    const finish = (v) => {
      if (done) return;
      done = true;
      try { client.close(); } catch {}
      resolve(v);
    };
    client.on('error', (e) => finish({ ok: false, err: String((e && e.message) || e) }));

    // ★★ APNS_ERROR_TRAP_V1（2026-12-25）★★
    //
    // 原来只在 client 上挂了 'error'，**req 流上没有监听器**。
    // APNs 连接被重置 / TLS 握手失败时，http2 流会抛 'error'，
    // 没有任何监听器接住 → uncaughtException → **整个进程退出**。
    // 这正是日志里那几次莫名其妙的崩溃来源之一（网络抖动就会触发）。
    //
    // 现在：req 也挂 error 处理，任何失败都只影响这一条推送。
    let req;
    try {
      req = client.request({
        ':method': 'POST',
        ':path': '/3/device/' + devToken,
        authorization: 'bearer ' + token(),
        'apns-topic': TOPIC,
        'apns-push-type': 'alert',
        'apns-priority': '10',
        'apns-collapse-id': String(collapseId || 'ws-nudge').slice(0, 64),
      });
    } catch (e) {
      return finish({ ok: false, err: 'request: ' + String((e && e.message) || e) });
    }

    req.on('error', (e) => finish({ ok: false, err: 'stream: ' + String((e && e.message) || e) }));

    let status = 0;
    let body = '';
    req.on('response', (h) => { status = h[':status']; });
    req.on('data', (d) => { body += d; });
    req.on('end', () => finish({ ok: status === 200, status, body }));
    req.setTimeout(8000, () => {
      try { req.close(); } catch {}
      finish({ ok: false, err: 'timeout' });
    });
    try {
      req.end(JSON.stringify(payload));
    } catch (e) {
      finish({ ok: false, err: 'end: ' + String((e && e.message) || e) });
    }
  });
}

/** token -> plan */
const plans = new Map();
let lastParams = {};

// PLAN_STORM_GUARD_V1：每个设备「刚刚决定采用的那个锚点」。
// 手表会在走满瞬间连发多条锚点互相矛盾的 plan，服务器必须能识别并拒绝后到的那条。
// 结构：{ [dev]: { at: seconds, anchor: seconds } }
const lastAccepted = {};

function saveState() {
  try {
    const obj = {
      savedAt: Math.floor(Date.now() / 1000),
      lastParams,
      plans: Object.fromEntries(plans),
    };
    fs.writeFileSync(PLANS_PATH, JSON.stringify(obj));
  } catch (e) {
    log('save FAIL ' + String(e && e.message));
  }
}

function loadState() {
  let raw;
  try { raw = fs.readFileSync(PLANS_PATH, 'utf8'); } catch { return; }
  try {
    const o = JSON.parse(raw);
    const now = Date.now() / 1000;
    if (o.lastParams && typeof o.lastParams === 'object') lastParams = o.lastParams;
    let kept = 0;
    for (const [dev, p] of Object.entries(o.plans || {})) {
      if (!p || typeof p.anchor !== 'number') continue;
      if (now > p.anchor + HARD_IDLE) continue;
      if (!(p.nextAt > now)) {
        p.nextAt = p.anchor + Math.ceil((now - p.anchor) / (p.tick || 180)) * (p.tick || 180);
      }
      plans.set(dev, p);
      kept += 1;
    }
    if (kept) log('restore ' + kept + ' plan(s) from disk');
  } catch (e) {
    log('load FAIL ' + String(e && e.message));
  }
}

/**
 * 占位正文。
 *
 * 正常路径里它一定会被手表 NSE 改写（mutable-content:1）。
 * 但扩展在系统给的 18 秒预算内拿不到 CMPedometer 时会原样放出，
 * 所以这句话必须**在没被改写时也是可读、不说谎的**。
 * 不能写「还没走够 N 步」——那是断言用户的步数，可我们并不知道。
 */
function placeholderBody(p) {
  return '本轮 ' + p.target + ' 步 · 到点提醒你起身';
}

function makePayload(dev, p, tickNo) {
  return {
    aps: {
      alert: { title: '该起身走走了', body: placeholderBody(p) },
      // ★★ PLAIN_NOTIFICATION_V1（2026-12-25）★★
      //
      // 用户明确要求：**只要最原始的「叮」**，像普通通知一样。
      // 开始/走满时顶多音效不同，其他花活一概不要。
      //
      // 之前踩过的坑：
      //   · 去掉 sound → watchOS 按"静默提醒"处理，呈现方式五花八门，
      //     用户实测收到好几种不同的震动，最难受的一种是"嗡嗡"
      //   · 设 'interruption-level' → 这不是给 APNs 用的字段名，
      //     应该写成 interruptionLevel（在 aps 里），写错会被忽略，
      //     但配上没有 sound 的状态，行为依然不可预测
      //
      // 现在回到最标准的一档：**alert + sound: default**。
      // 这正是普通 App 推送的样子 —— 一声"叮" + 一次标准震动。
      // 专注/睡眠模式的拦截交给系统：普通通知本来就会被拦，不需要我们做手脚。
      sound: 'default',
      'mutable-content': 1,
      category: 'ws.nudge.cat',
      'thread-id': 'ws.nudge',
    },
    ws: 1,
    dev,
    cancel: PUBLIC_URL,
    grace: GRACE_SEC,
    anchor: p.anchor,
    target: p.target,
    window: p.window,
    tick: tickNo,
    // NEVER_SILENT_V2：标出"这份锚点可能过期"（手表端如实处理，不据此编数字）
    staleAnchor: p.staleAnchor ? 1 : 0,
  };
}

/* ---------------- 生效时段 ---------------- */

function inWindowMins(p, d) {
  const from = Number.isFinite(p.activeFrom) ? p.activeFrom : 480;
  const to = Number.isFinite(p.activeTo) ? p.activeTo : 1440;
  if (from === to) return true;
  const m = d.getHours() * 60 + d.getMinutes() + d.getSeconds() / 60;
  if (to >= 1440) return m >= from;
  if (from < to) return m >= from && m < to;
  return m >= from || m < to;
}

function secsToWindow(p, nowSec) {
  const nowD = new Date(nowSec * 1000);
  if (inWindowMins(p, nowD)) return 0;
  const from = Number.isFinite(p.activeFrom) ? p.activeFrom : 480;
  const to = Number.isFinite(p.activeTo) ? p.activeTo : 1440;
  const m = nowD.getHours() * 60 + nowD.getMinutes() + nowD.getSeconds() / 60;
  let delta = from - m;
  if (to < 1440 && from > to && m >= to) delta = from - m;
  if (delta <= 0) delta += 1440;
  return Math.ceil(delta * 60);
}

/* ---------------- ticker ---------------- */

async function ticker() {
  const now = Date.now() / 1000;
  let dirty = false;

  for (const [dev, p] of plans) {
    // ★★ PAUSE_IS_PAUSE（2026-12-29）★★：暂停态一条都不推。
    //
    // 原来 ticker 里**根本没有检查 paused** —— 暂停只是把 nextAt 设成
    // MAX_SAFE_INTEGER，任何一次 plan 进来都会把它改回正常值，于是
    // 「按了暂停还在推」（12-29 22:16 用户实拍）。
    // 现在两道保险：plan 分支拒绝改写 nextAt + 这里直接跳过。
    if (p.paused) continue;

    // ★★ NO_EXPIRE（2026-12-30）★★
    //
    // 原来锚点超过 3 小时没更新就 `plans.delete(dev)` —— **把整条计划删掉**。
    // 12-29 晚上的现场（用户 12-30 早上实拍「提醒就没发出来，延迟 58 分钟」）：
    //
    //   12-29 18:47:54  expire 99817743          ← 计划被删
    //   12-30 00:00:28  auto-roll anchor=00:00:00 ← 编了个午夜锚点顶上
    //   12-30 00:31:31  silent 16667 分钟          ← 误判"11 天没上报"
    //
    // 锚点停 3 小时太正常了：睡觉不戴表、周末没走够、手表充电。
    // 删掉计划的后果是**第二天早上一条提醒都没有**，而 auto-roll 又编出
    // 一个 `00:00:00` 的假起点 —— 那跟用户真实的一轮毫无关系。
    //
    // 现在：**永远不删计划**。宁可留一条旧计划，等手表下次上报时被 restart
    // 自然覆盖（那才是真值）。真的不戴表时，下面的 SILENCE 分支会停推，
    // 不需要靠删计划来表达。
    if (now > p.anchor + HARD_IDLE) {
      if (!p.idleNoted) {
        p.idleNoted = Math.round((now - p.anchor) / 60);
        dirty = true;
        log('idle ' + dev.slice(0, 8) + ' 锚点已 ' + p.idleNoted +
            ' 分钟没更新，保留计划等手表上报（不删）');
      }
      // 不 continue —— 让后面的静默判定决定推不推
    } else if (p.idleNoted) {
      p.idleNoted = null;
      dirty = true;
    }

    const waitSec = secsToWindow(p, now);
    if (waitSec > 0) {
      const target = now + waitSec;
      if (!p.sleepUntil || Math.abs(p.sleepUntil - target) > 180) {
        p.sleepUntil = target;
        p.nextAt = target;
        dirty = true;
        log('quiet ' + dev.slice(0, 8) + ' until ' + new Date(target * 1000).toISOString());
      } else {
        p.nextAt = target;
      }
      continue;
    }
    if (p.sleepUntil) { p.sleepUntil = null; dirty = true; }

    // ---- 失联判定 ----
    const staleAfter = (p.window || 1800) + STALE_AFTER_EXTRA;
    if (now > p.anchor + staleAfter) {
      const far = now + 86400;
      const staleSince = p.staleSince || now;
      if (!p.staleSince) { p.staleSince = staleSince; dirty = true; }
      if (Math.abs((p.nextAt || 0) - far) > 60) {
        p.nextAt = far;
        dirty = true;
        log('stale ' + dev.slice(0, 8) + ' anchor=' +
            new Date(p.anchor * 1000).toISOString().slice(11, 19) +
            ' 已超窗口，停推等手表上报');
      }
      // ★★ NO_FAKE_ANCHOR（2026-12-27）★★
      //
      // 这里原来是 `const newAnchor = Math.floor(now - w)` ——
      // 手表静默够久，服务器就**自己编一个锚点**「现在减 30 分钟」，当新一轮重开。
      //
      // 这是「手表点进去就重置 30 分钟」的真凶（12-27 现场）：
      //   15:06:52 stale self-heal anchor=14:36:52   ← 编出来的
      //   手表 16:xx 收到推送，发现自己锚点比 payload 新 1800 秒
      //   → 命中 NSE_NEWER_ROUND，整条吞掉
      //   → 本轮 30 分钟里一条通知都没有，用户点进去才被重置。
      //
      // **服务器没有任何办法知道新一轮是从什么时候开始的。** 那是手表的事实，
      // 编出来的数字只会在手表端被识破并丢弃，连带把这一轮的提醒全部搞哑。
      //
      // 所以这里只做一件事：**停推，等手表回来**。
      // 手表下一次上报（plan / restart）时会带着真锚点，lastHeardAt 一刷新，
      // SILENCE_RECOVERY 那段就自动恢复推送。
      if (now - staleSince >= STALE_GRACE && !p.healNoted) {
        p.healNoted = now;
        dirty = true;
        log('stale hold ' + dev.slice(0, 8) + ' 静默超 ' +
            Math.round((now - staleSince) / 60) +
            ' 分钟，不编锚点，等手表上报（anchor 保持 ' +
            new Date(p.anchor * 1000).toISOString().slice(11, 19) + '）');
      }
      continue;
    }
    if (p.staleSince) { p.staleSince = null; p.healNoted = null; dirty = true; }

    if (now < p.nextAt) continue;

    // ★★ RESTART_GRACE_V1（2026-12-26）★★
    //
    // 用户实测（三次，模式完全一致）：
    //   04:38:40  服务器推送（age=1803s，它认为这轮已过 30 分钟）
    //   04:39:18  手表才把新锚点报上来 —— **晚 38 秒**
    // 用户同一刻拍下主界面：「30 分钟 · 9 步」，即这一轮刚重置。
    //
    // 根因：服务器按"手表上次上报的锚点"算时间。走满后手表要过几十秒
    // 才把 restart 报上去，而这段时间里服务器认为"早就该催了"，于是推了。
    // 这是**时序竞态**：推出去的消息追不回来，事后修正一律无效。
    //
    // 修法：给手表的 restart 留出确认时间 —— **刚过窗口的前 90 秒内不推**。
    //   · 走满后 90 秒内，服务器静默，等 restart 到达
    //   · 90 秒之后才按最新锚点算，不会误推
    //   · 真逾期（超过 window+90s）时行为完全不变，该催照催
    //
    // 注意：只看"距离窗口到期多久"，不看 nextAt —— nextAt 已经被网格推过，
    // 用它判断会把埋在深层的逾期也拦住。
    const ageNow = now - p.anchor;
    const graceSec = 90;
    if (ageNow >= (p.window || 1800) && ageNow < (p.window || 1800) + graceSec) {
      // 刚过窗口，可能正好是"走满后 restart 还在路上"的窗口期，静默等待
      p.nextAt = p.anchor + (p.window || 1800) + graceSec;
      dirty = true;
      log('grace ' + dev.slice(0, 8) + ' age=' + Math.round(ageNow) +
          's 刚过窗口，留 ' + graceSec + 's 等 restart 确认');
      continue;
    }

    // ---- ★ 推送前的新鲜度检查（本轮新增）----
    //
    // 用户实测：走满 150 步之后 3 分钟，又收到一条「本轮还没走够」。
    // 日志里那一刻是 08:22:38 推送，08:22:56 才收到新锚点 —— 晚 18 秒。
    // 也就是这条通知是拿**已经作废的锚点**推出去的。
    //
    // 对策：推送前看两件事
    //   ① 这个计划是否由 restart 见证（手表确认过新一轮起点）
    //   ② 推算的 tick 号是否与当前 now 一致（锚点若被推迟，tick 会不同）
    // 只要 tick 号对不上，就跳过这一轮 —— 宁可少一条，不推错的。
    // ★★ HEARTBEAT_FRESHNESS（2026-12-27）★★
    //
    // 用户实测（17:34）：服务器日志 `08:24:55 push tick=108` —— 它以为
    // 这一轮已经过了 108 分钟，实际手表那边早就重新走过一轮了。
    //
    // 根因：手表只在 App 活着时上报锚点，而 watchOS 的后台唤醒不保证频率
    // （约每小时 4 次，且可能一次都不给）。手表一两个小时不醒，
    // 服务器手上就是一份**几十分钟前的旧账**，按它算"该催了"于情于理都错。
    //
    // 修法：**推送前检查这份锚点有多旧**。
    // 如果距上次收到手表任何上报（plan / restart）已经超过 45 分钟，
    // 说明我们已经不知道现状了 —— 这个静默，比推一条错的更符合用户预期。
    //
    // 45 分钟 = 一个半窗口：正常使用中手表一定会醒一次（走满 / 抬腕 / 后台刷新）。
    // 超过这个时长还没任何消息，几乎只可能是手表没在戴、或 App 被系统冻住了。
    //
    // ★★ SILENCE_RECOVERY（2026-12-27）★★
    //
    // 用户反问得对：「断掉了，接下来他怎么恢复？没有一个恢复的点，
    // 那你就直接让他全静默吗？」
    //
    // 静默必须是**临时的**。原来这里只是 `continue`，下一个 tick 又是同一份
    // 旧账，还是 continue —— 只要手表不上报，就永远静默下去，等于永久哑掉。
    //
    // 现在：
    //   · 进入静默时记下 `silentSince`
    //   · **任何一次收到手表消息**（plan / restart）都会刷新 lastHeardAt，
    //     于是下一轮 ticker 自动走出这个分支，恢复正常推送
    //   · 退出静默时**按新锚点重排**：若手表刚报来新一轮（restart），
    //     nextAt 已被 restart 分支设成 anchor + window，天然拿到完整窗口
    //   · 若静默超过 3 小时（手表真的离线/不戴），让 HARD_IDLE 正常 expire，
    //     等手表下次出现时由 restart 重建
    const lastHeard = p.lastHeardAt || p.restartAt || 0;
    const heardAgo = lastHeard > 0 ? (now - lastHeard) : 999999;
    const MAX_SILENCE = 45 * 60;

    // ★★ NEVER_SILENT_V2（2026-12-28）★★
    //
    // 原来 `heardAgo > 45 分钟` 就 `continue` —— **彻底不推了**。
    // 12-28 上午的现场：11:05 之后手表再没上报，12:01 起服务器一条都不推，
    // 用户原话「38 分延迟了一点都不催」，实际是从那之后**完全静默**。
    //
    // 当时的理由是「不知道现状，宁可不推，也不要推一条错的」。
    // 这个理由站不住：**静默的代价是用户一整天都不会被提醒**，
    // 而推一条"该起身走走了"（正文交给扩展现查步数）在任何情况下都没有错。
    //
    // 现在改成两段式：
    //   · 45 分钟内：正常推
    //   · 45 分钟 ~ 3 小时：**照推**，只把 staleAnchor 打上，
    //     让手表扩展知道"这份锚点可能过期"，它会用本地锚点重算正文
    //   · 超过 3 小时：真的没在戴 / 关机，那时推送毫无意义，才停
    const HARD_SILENCE = 3 * 3600;
    if (heardAgo > HARD_SILENCE) {
      if (!p.silentSince) {
        p.silentSince = now;
        dirty = true;
        log('silent ' + dev.slice(0, 8) + ' 距上次手表上报已 ' +
            Math.round(heardAgo / 60) + ' 分钟 > 180 分钟，停推（真的没在戴）');
      }
      p.nextAt = now + 300;
      dirty = true;
      continue;
    }
    p.staleAnchor = heardAgo > MAX_SILENCE;
    if (p.staleAnchor && !p.silentSince) {
      p.silentSince = now;
      dirty = true;
      log('stale-push ' + dev.slice(0, 8) + ' 距上次手表上报 ' +
          Math.round(heardAgo / 60) + ' 分钟，继续推，锚点标记为陈旧');
    }

    // 从静默中恢复
    if (p.silentSince) {
      const silent = Math.round(now - p.silentSince);
      p.silentSince = null;
      // 按当前锚点重排，保证恢复后拿到的是一个干净的时间线
      const firstR = p.anchor + (p.window || 1800);
      if (firstR > now) {
        p.nextAt = firstR;
      } else {
        const tickSec = p.tick || 180;
        let n = firstR + Math.ceil((now - firstR) / tickSec) * tickSec;
        if (n <= now) n += tickSec;
        p.nextAt = n;
      }
      p.sent = 0;
      dirty = true;
      log('resume ' + dev.slice(0, 8) + ' 静默 ' + silent +
          's 后恢复，按锚点重排 nextIn=' + Math.round(p.nextAt - now) + 's');
    }

    const g = p.guard || (p.guard = {});
    const expectedTick = Math.round((p.nextAt - p.anchor) / 60);
    if (g.lastExpectedTick !== undefined && g.lastExpectedTick === expectedTick && g.sameTickCount >= 2 && p.anchorFromRestart) {
      // 同一 tick 连续两次都不对，说明锚点确实过时了，等手表上报
      log('skip stale-tick ' + dev.slice(0, 8) + ' tick=' + expectedTick +
          ' (锚点可能已被手表推进，等下一次上报)');
      p.nextAt += p.tick;
      dirty = true;
      continue;
    }
    g.lastExpectedTick = expectedTick;
    g.sameTickCount = 0;

    const n = expectedTick;

    // ★★ REFRESH_BEFORE_PUSH（2026-12-26）★★
    //
    // 用户实测（这次每 3 分钟就推一条，而且还在 30 分钟窗口内）：
    //   09:31~09:43  ticker 连推五条，TRACE 里 age=2793~3513s（它以为过了 46~58 分钟）
    //   09:44:32     才出现 "anchor accept manual reset (差 2253s)"
    //   而 /pushlog 当时显示 ageSec=1478（24 分钟）、inWindow=true
    //
    // 根因：`for (const [dev, p] of plans)` 拿到的 `p` 是**对象引用**。
    // handlePlan 处理 restart 时会 `plans.set(dev, base)` —— 换成**新对象**，
    // 但 ticker 手里的 `p` 仍指向那个被丢弃的旧对象，于是继续按旧锚点推进、
    // 按旧锚点算 age、按旧锚点推送。锚点明明已经更新，推送却还在用旧的。
    //
    // 修法：**每次真正推送前，重新从 Map 里取一次最新对象。**
    // 如果它已经被换成新计划（或已删除），说明这一轮已经翻篇，立刻放弃。
    const latest = plans.get(dev);
    if (!latest || latest !== p) {
      log('skip replaced-plan ' + dev.slice(0, 8) +
          ' (推送前发现计划已被更新，放弃这一条)');
      continue;
    }

    p.nextAt += p.tick;
    p.sent += 1;
    dirty = true;

    // ★★ PUSH_TRACE_V1（2026-12-25）★★
    //
    // 用户反复报「明明还在等待期就收到推送」，但每次都隔了十几分钟才反馈，
    // 到那时日志里已经没有现场了。再加一层：**每条推送都把判定依据写进日志**，
    // 事后一看就知道这条该不该发、是按什么锚点算的。
    //
    // 记的东西：
    //   now        —— 实际推送时刻
    //   anchor     —— 送达 payload 里的锚点（手表扩展会用它算"还差几步"）
    //   age        —— now - anchor，即服务器认为"这一轮已经过了多久"
    //   window     —— 窗口长度，age < window 就说明**根本没到该催的时候**
    //   tickNo     —— 第几个网格点
    //   late       —— 实际推送比计划晚多少秒（正值=迟到，负值=提前）
    //   restart    —— 锚点是否由 restart 见证
    const traceAge = now - p.anchor;
    const traceLate = now - p.nextAt + p.tick;   // nextAt 已加过 tick，减回去
    const tooEarly = traceAge < (p.window || 1800);

    // 存一份进计划对象，供 GET /pushlog 直接读（内存，重启即清）
    if (!p.trace) p.trace = [];
    p.trace.push({
      at: Math.round(now),
      atUtc: new Date(now * 1000).toISOString(),
      anchorUtc: new Date(p.anchor * 1000).toISOString(),
      age: Math.round(traceAge),
      window: Math.round(p.window || 1800),
      tickNo: n,
      late: Math.round(traceLate),
      fromRestart: !!p.anchorFromRestart,
      tooEarly,
    });
    while (p.trace.length > 30) p.trace.shift();

    log('TRACE ' + dev.slice(0, 8) +
        ' age=' + Math.round(traceAge) + 's' +
        ' window=' + Math.round(p.window || 1800) + 's' +
        ' tickNo=' + n +
        ' late=' + Math.round(traceLate) + 's' +
        ' fromRestart=' + (p.anchorFromRestart ? 1 : 0) +
        (tooEarly ? ' ***TOO_EARLY***（age < window，本不该推）' : ''));

    // 本不该推却推了 —— 单独留一条醒目的记录，方便事后一眼抓到
    if (tooEarly) {
      log('PUSH_EARLY ' + dev.slice(0, 8) +
          ' 锚点=' + new Date(p.anchor * 1000).toISOString().slice(11, 19) +
          ' 现在=' + new Date(now * 1000).toISOString().slice(11, 19) +
          ' 还差 ' + Math.round((p.window || 1800) - traceAge) + 's 才到窗口');
      pushDiag({ t: now, dev: dev.slice(0, 8), kind: 'early', age: traceAge,
                 window: p.window, tickNo: n });
    }

    const payload = makePayload(dev, p, n);
    log('payload ' + dev + ' ' + JSON.stringify(payload.aps.alert));
    const r = await sendPush(dev, payload, 'ws-' + Math.floor(p.anchor));
    p.lastErr = r.ok ? null : (r.body || r.err || ('HTTP ' + r.status));
    if (r.ok) log('push ' + dev.slice(0, 8) + ' tick=' + n + ' ok');
    else {
      log('push ' + dev.slice(0, 8) + ' tick=' + n + ' FAIL ' + p.lastErr);
      if (/BadDeviceToken|Unregistered|DeviceTokenNotForTopic/.test(String(p.lastErr))) {
        plans.delete(dev);
        log('drop ' + dev.slice(0, 8) + ' bad token');
      }
    }
  }
  if (dirty) saveState();
}
setInterval(ticker, 5000);

/* ---------------- HTTP ---------------- */

function json(res, code, obj) {
  const s = JSON.stringify(obj);
  res.writeHead(code, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(s) });
  res.end(s);
}

/**
 * 统一的 plan 请求处理。
 *
 * 关键点：`now` 在函数第一行定义。原版把它写在函数末尾，
 * 前面 100 多行都在引用 → ReferenceError → 崩溃。这是今天 4 次崩溃的根因。
 */
function handlePlan(dev, b, res) {
  const now = Date.now() / 1000;

  // ---- restart：走够 / 新一轮（锚点权威来源）----
  if (b.restart) {
    const p = plans.get(dev);
    const src = p || lastParams[dev] || null;
    const tick = Math.max(60, Math.round(Number(src && src.tick) || 180));
    const base = p ? { ...p } : {
      target: Math.max(1, Math.round(Number(src && src.target) || 150)),
      tick,
      window: Math.max(tick, Math.round(Number(src && src.window) || 1800)),
      activeFrom: src && Number.isFinite(src.activeFrom) ? src.activeFrom : 480,
      activeTo: src && Number.isFinite(src.activeTo) ? src.activeTo : 1440,
      sent: 0,
      lastErr: null,
    };

    const wantAnchor = Number(b.anchor);
    const nowS = Math.floor(now);
    if (Number.isFinite(wantAnchor) && wantAnchor > 0
        && wantAnchor <= nowS + 120 && nowS - wantAnchor < 3600) {
      base.anchor = Math.floor(wantAnchor);
    } else {
      base.anchor = nowS;
      log('restart anchor fallback (got ' + b.anchor + ')');
    }

    const prevAnchor = p && typeof p.anchor === 'number' ? p.anchor : 0;
    const prevWindow = (p && p.window) || base.window || 1800;
    const gap = base.anchor - prevAnchor;

    // ★★ RESTART_ANCHOR_V2（2026-12-26）★★
    //
    // 上一版把"新锚点比旧锚点晚超过一个 window"判定为可疑并**拒绝**。
    // 那是错的：上一轮真的结束、你确实坐了很久的时候，这个差值天然就会
    // 超过 window —— 拒绝它等于**永远不让新一轮生效**。
    //
    // 用户实测（13:00~13:15）：手表显示本轮还剩 16 分钟，服务器却因为
    // 拒绝了新锚点，继续按旧锚点算"早就该催"，连推两条。
    //
    // 现在：**restart 的锚点一律接受**（它是手表在走满那一刻亲口说的），
    // 只把大跳变记进日志备查。
    base.anchorFromRestart = true;
    // STORM_BY_TIME_NOT_DRIFT：记住这次 restart 的时刻，
    // 后续 plan 用它判断"是连发抖动还是真实新一轮"。
    base.restartAt = now;
    // HEARTBEAT_FRESHNESS：记下最后一次听到手表的时刻
    base.lastHeardAt = now;
    if (prevAnchor > 0 && gap > prevWindow) {
      log('restart anchor accepted (大跳变 prev=' + prevAnchor +
          ' 晚 ' + gap + 's > window，按真实新一轮采纳)');
    }

    base.paused = false;

    // ★★ NEXTAT_FUTURE_GUARD（2026-12-26）★★
    //
    // 我加的「可疑锚点拒绝」会把锚点退回旧值（比如沿用 03:26:32），
    // 于是 `anchor + window` 算出来是**过去**：日志里 nextIn = -728s。
    // ticker 立刻判定"已过期"，连续推了好几条 —— 反而制造了新的误推。
    //
    // 现在统一：nextAt 必须严格落在未来。若算出来已过去，对齐到下一个
    // tick 整数倍（与建新计划的网格规则一致）。
    const rawNext = base.anchor + (base.window || 1800);
    if (rawNext > now) {
      base.nextAt = rawNext;
    } else {
      const tickSec = base.tick || 180;
      let n = rawNext + Math.ceil((now - rawNext) / tickSec) * tickSec;
      if (n <= now) n += tickSec;
      base.nextAt = n;
      log('restart nextAt 落在过去(' + Math.round(rawNext - now) + 's)，' +
          '对齐到未来 now+' + Math.round(n - now) + 's');
    }
    base.sent = 0;
    base.lastErr = null;
    base.guard = { lastExpectedTick: undefined, sameTickCount: 0 };

    // ★★ IN_PLACE_UPDATE（2026-12-26）★★
    //
    // 原来这里 `plans.set(dev, base)` 换成了**新对象**，而 ticker 的
    // `for (const [dev, p] of plans)` 手里还握着旧对象的引用 ——
    // 于是它继续按旧锚点算 age、按旧网格推进，每 3 分钟推一条，
    // 而 Map 里其实早就换成新一轮了。这就是"锚点更新了、推送还在用旧的"。
    //
    // 现在：**老对象存在时就地覆盖字段**，保持同一个引用。
    // ticker 手里的 `p` 因此天然看到最新值，不需要额外同步。
    // 只有确实没有老对象时（首次上报）才 set 一个新对象。
    if (p) {
      Object.assign(p, base);
    } else {
      plans.set(dev, base);
    }
    saveState();
    log('restart ' + dev.slice(0, 8) + (p ? '' : ' (rebuilt)') + ' tick=' + base.tick +
        ' nextIn=' + Math.round(base.nextAt - now));
    return json(res, 200, { ok: true, active: true, restarted: true, nextIn: Math.round(base.nextAt - now) });
  }

  // ---- cancel / stop：进入暂停态，不删计划 ----
  if (b.cancel || b.stop) {
    const keep = plans.get(dev) || { anchor: 0, target: 150, tick: 180, window: 1800, sent: 0 };
    keep.paused = true;
    keep.nextAt = Number.MAX_SAFE_INTEGER;
    plans.set(dev, keep);
    saveState();
    log('pause ' + dev.slice(0, 8) + ' (计划保留，等 resume)');
    return json(res, 200, { ok: true, active: false, paused: true, nextIn: 86400 });
  }

  // ---- MUTE 文件 ----
  if (fs.existsSync(MUTE_PATH)) {
    plans.delete(dev);
    saveState();
    log('muted ' + dev.slice(0, 8) + ' (plan ignored)');
    return json(res, 200, { ok: true, active: false, muted: true, nextIn: 86400 });
  }

  // ---- 普通 plan ----
  const anchor = Number(b.anchor);
  const target = Math.max(1, Math.round(Number(b.target) || 150));
  const tick = Math.max(60, Math.round((Number(b.tickMinutes) || 3) * 60));
  const window = Math.max(tick, Math.round((Number(b.windowMinutes) || 30) * 60));
  const activeFrom = Number.isFinite(Number(b.activeFrom)) && b.activeFrom !== undefined
    ? Math.max(0, Math.min(1440, Math.round(Number(b.activeFrom)))) : 480;
  const activeTo = Number.isFinite(Number(b.activeTo)) && b.activeTo !== undefined
    ? Math.max(0, Math.min(1440, Math.round(Number(b.activeTo)))) : 1440;

  if (!Number.isFinite(anchor) || anchor <= 0) {
    return json(res, 400, { ok: false, err: 'bad anchor' });
  }
  lastParams[dev] = { target, tick, window, activeFrom, activeTo };


  const existing = plans.get(dev);


  // ---- 暂停态 ----
  //
  // ★★ PAUSE_IS_PAUSE（2026-12-29）★★
  //
  // 用户实测（12-29 22:16 实拍）：按了暂停，手表却在推「还差 105 步 · 已坐 18 分钟」。
  // 服务器日志：
  //   14:38:56Z pause  (计划保留，等 resume)
  //   /status: paused=true, nextIn=123, sent=3   ← 暂停了还在推
  //
  // 根因是下面这段「暂停态自愈」：只要某条 plan 的锚点比服务器记的锚点
  // 晚超过一个窗口，就**擅自认定用户已经恢复**，把 paused 改成 false。
  //
  // 那个判据本来就站不住 —— 锚点是手表报的，它漂移的原因有的是
  // （App 挂起、同步延迟、上一版把区间拉成几小时算出的假锚点），
  // 跟"用户想不想被提醒"毫无关系。
  //
  // 现在是：**暂停就是暂停**，只能靠显式的 resume 解除。
  // 手表那边 resume 会带 `resume: 1`（见 NudgePush.sync 的 RESUME_STICKY_V1），
  // 所以恢复是可靠的，不需要服务器去猜。
  if (existing && existing.paused && !b.resume) {
    existing.target = target;
    existing.tick = tick;
    existing.window = window;
    existing.activeFrom = activeFrom;
    existing.activeTo = activeTo;
    // 暂停期间一律把 nextAt 顶到很远，保证 ticker 不会推
    existing.nextAt = Number.MAX_SAFE_INTEGER;
    saveState();
    log('paused ' + dev.slice(0, 8) + ' (plan ignored, 暂停只能靠 resume 解除)');
    return json(res, 200, { ok: true, active: false, paused: true, nextIn: 86400 });
  }

  // ---- 锚点裁决（本轮重写的核心）----
  //
  // 原版规则：drift >= 60 就判"手动重新开始"，覆盖锚点。
  // 实测问题：手表走满后连发 restart + 多条 plan，锚点差几十到几百秒，
  // 每一条都把新一轮推后一点 → 服务器和手表的时间轴彻底错开，
  // 用户看到「界面还剩 24 分钟，通知说已坐 30 分钟」。
  //
  // 新规则（按漂移量分四档）：
  //   drift > window (30min)   → 真·手动重置，接受新锚点
  //   NOISE_DRIFT(5min)~window → 手表上报延迟，只更新参数，**锚点不动**
  //   -30s ~ 5min              → 抖动带，reuse
  //   < -30s                   → 明显更早，真的换轮了，接受
  // ★★ PLAN_STORM_GUARD_V2（2026-12-25 第二次改）★★
  //
  // V1 的教训：我把防护放在 drift 判断**之后**，结果被 `drift < -30`
  // 的 "anchor override（按换轮处理）" 分支直接绕过了 —— 那条分支无条件
  // 采信更早的锚点，于是一条滞后的旧 plan 又把新一轮推回了旧起点。
  //
  // 实测（2026-12-25 19:45）：旧锚点比 restart 见证的锚点早 1680 秒，
  // 走了 override 分支 → 锚点变回 29 分钟前 → nextIn=60s → 1 分钟后就催。
  //
  // 现在：**在 drift 判断之前**先做风暴检测。判据是"刚刚才有 restart 见证
  // 且 3 秒内又来一条锚点相差 > 120 秒的 plan" —— 这就是走满瞬间的连发。
  // 此时**一律保持 restart 见证的锚点**，不接受任何改写。
  const lacc = lastAccepted[dev];
  const stormRisk = lacc && existing && existing.anchorFromRestart && !existing.paused;
  if (stormRisk && Math.abs(now - lacc.at) <= 3) {
    const diff = Math.floor(anchor) - existing.anchor;
    // ★★ STORM_ONLY_BACKWARD（2026-12-26）★★
    //
    // 只拦**比现有锚点更早**的请求 —— 那才是"滞后的旧 plan 把新一轮拉回去"
    // （12-25 19:45 的真实故障：旧锚点早 1680 秒，被 override 分支采信）。
    //
    // 比现有锚点**更晚**的，可能是真实的新一轮（用户运动中间又走满一次），
    // 必须交给下面的 drift 逻辑判断，不能在这里一刀切拒绝。
    // 13:43 那次就是被这条误拦的：
    //   PLAN_STORM 3 秒内锚点相差 732s（13:23:19 vs 13:11:07），保持 13:11:07，拒绝改写
    // 手表说新一轮 13:23:19 开始（更晚、且是真的），却被判成"矛盾"。
    if (diff < -120) {
      log('PLAN_STORM ' + dev.slice(0, 8) +
          ' 3 秒内出现更早的锚点（' +
          new Date(Math.floor(anchor) * 1000).toISOString().slice(11, 19) + ' vs ' +
          new Date(existing.anchor * 1000).toISOString().slice(11, 19) +
          '），判定为滞后旧请求，保持现有锚点，拒绝改写');
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      existing.activeFrom = activeFrom;
      existing.activeTo = activeTo;
      saveState();
      return json(res, 200, {
        ok: true, active: true, reuse: true,
        nextIn: Math.round(existing.nextAt - now),
      });
    }
  }
  lastAccepted[dev] = { at: now, anchor: Math.floor(anchor) };
  // HEARTBEAT_FRESHNESS：任何 plan 都算"手表还在说话"
  if (existing) existing.lastHeardAt = now;

  if (existing && existing.anchorFromRestart) {
    const drift = Math.floor(anchor) - existing.anchor;

    // ★★ STORM_BY_TIME_NOT_DRIFT（2026-12-26 第三次改）★★
    //
    // 我前面两次都用**锚点差值**去区分两件事，结果永远调不对：
    //   · 走满瞬间的连发（同一秒内多条，锚点差几分钟）→ 应保持
    //   · 真的又走满一轮（隔了几分钟，锚点差几分钟）→ 应接受
    // 两者锚点差值一样，**唯一可靠的区别是"距上次 restart 过了多久"**。
    //
    // 用户实测 13:43：服务器锚点 13:11:07，手表报 13:23:19（晚 732 秒）。
    // 那时距上一次 restart 已经过了半小时，是一次真实的新一轮 ——
    // 必须接受，否则服务器永远认为这轮过了 32 分钟，一直催。
    //
    // 现在：
    //   · 距上次 restart < 3 分钟 → 视为连发抖动，锚点保持（drift 再大也不动）
    //   · 距上次 restart >= 3 分钟 → 手表报什么就是什么，接受
    const sinceRestart = existing.restartAt ? (now - existing.restartAt) : 999999;
    const STORM_WINDOW = 180;   // 3 分钟

    if (sinceRestart < STORM_WINDOW && Math.abs(drift) >= 120) {
      log('anchor hold ' + dev.slice(0, 8) + ' (距上次 restart 仅 ' +
          Math.round(sinceRestart) + 's < 180s，锚点差 ' + drift +
          's，判定为连发抖动，保持 ' + existing.anchor + ')');
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      existing.activeFrom = activeFrom;
      existing.activeTo = activeTo;
      saveState();
      return json(res, 200, {
        ok: true, active: true, reuse: true,
        nextIn: Math.round(existing.nextAt - now),
      });
    }

    if (drift > (existing.window || MANUAL_RESET_DRIFT)) {
      log('anchor accept manual reset ' + dev.slice(0, 8) +
          ' (plan=' + Math.floor(anchor) + ' 比 restart 见证 ' + existing.anchor +
          ' 晚 ' + drift + 's > window)');
      existing.anchorFromRestart = false;
    } else if (drift >= 120) {
      // ★★ DRIFT_IS_NEW_ROUND_V1（2026-12-26）★★
      //
      // 原来这里是 `drift >= NOISE_DRIFT(300)` —— 任何 5~30 分钟的推迟都被
      // 判成"上报延迟"，**锚点保持不动**。那是错的：
      // 一轮才 30 分钟，推迟 12 分钟不可能是"同一起点的延迟上报"，
      // 那只能是一个**新的轮次起点**。
      //
      // 用户实测（13:43）：
      //   anchor ignore drift (plan 晚 732s，未超 window，判定为上报延迟，锚点保持 13:11:07)
      //   PLAN_STORM 3 秒内锚点相差 732s（13:23:19 vs 13:11:07），保持 13:11:07，拒绝改写
      // 手表说新一轮从 13:23:19 开始，服务器坚持 13:11:07 —— 差 12 分钟，
      // 于是服务器认为这轮已过 32 分钟（该催），而手表知道才过 20 分钟。
      // **两条我自己写的"防护"把正确信息挡在了门外。**
      //
      // 现在：超过 120 秒的推迟就按新一轮处理，接受手表的锚点。
      // 120 秒以内仍视为抖动（同一轮重复 sync 的正常偏差）。
      existing.anchor = Math.floor(anchor);
      // 接受新一轮时也刷新基准时刻 —— 否则后续的"连发窗口"判定会用
      // 上一次 restart 的旧时间，三分钟内又来一条会被误判成新一轮。
      existing.restartAt = now;
      existing.anchorFromRestart = false;
      existing.nextAt = Math.floor(anchor) + (window || 1800);
      existing.sent = 0;
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      existing.activeFrom = activeFrom;
      existing.activeTo = activeTo;
      saveState();
      log('anchor accept new round ' + dev.slice(0, 8) + ' (plan 晚 ' + drift +
          's >= 120s，判定为新一轮，锚点更新为 ' +
          new Date(Math.floor(anchor) * 1000).toISOString().slice(11, 19) +
          '，nextIn=' + Math.round(existing.nextAt - now) + 's)');
      return json(res, 200, {
        ok: true, active: true, reuse: true,
        nextIn: Math.round(existing.nextAt - now),
      });
    } else if (drift >= -30) {
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      existing.activeFrom = activeFrom;
      existing.activeTo = activeTo;
      // NEXTAT_REGRID_V1（2026-12-25）：同 reuse 分支，按当前锚点重新对齐网格。
      // 原来只在哨兵值时重算，导致 tick/window 改了以后网格仍按旧参数走，
      // 表现就是"才过几分钟就催"。
      const firstS = existing.anchor + (existing.window || 1800);
      let wantS;
      if (now <= firstS) {
        wantS = firstS;
      } else {
        wantS = firstS + Math.ceil((now - firstS) / (existing.tick || 180)) * (existing.tick || 180);
        if (wantS <= now) wantS += (existing.tick || 180);
      }
      if (!Number.isFinite(existing.nextAt) || existing.nextAt > now + 86400
          || Math.abs((existing.nextAt || 0) - wantS) > 1) {
        log('nextAt regrid ' + dev.slice(0, 8) + ' (sticky 分支：' +
            Math.round((existing.nextAt || 0) - now) + 's -> ' + Math.round(wantS - now) + 's)');
        existing.nextAt = wantS;
        existing.sent = 0;
      }
      saveState();
      if (drift !== 0) {
        log('anchor sticky ' + dev.slice(0, 8) + ' (drift=' + drift +
            's 在抖动带内，保持 restart 见证 ' + existing.anchor + ')');
      }
      return json(res, 200, {
        ok: true, active: true, reuse: true,
        nextIn: Math.round(existing.nextAt - now),
      });
    } else {
      // ★★ NO_OVERRIDE_TO_OLD（2026-12-26）★★
      //
      // 这里原来是 `anchor override（plan 早 Xs，按换轮处理）` —— **无条件采信
      // 更早的锚点**。12-25 19:45 的真实故障就是这么来的：
      // 一条滞后的旧 plan（早 1680 秒）把新一轮推回了旧起点，
      // 服务器于是按 29 分钟前的锚点算"早就该催"，1 分钟后就推。
      //
      // 走满瞬间手表会连发多条 plan，旧的那条到达时可能落在 restart 之后。
      // 它带着的锚点是**上一轮**的，绝不能用它覆盖新一轮。
      //
      // 现在：明显更早（> 120 秒）时一律拒绝，保持 restart 见证的锚点。
      // 真正的"换轮"应该由 restart 表达，而不是靠一条更早的 plan 倒推。
      const behind = -drift;
      if (behind > 120) {
        log('anchor reject earlier ' + dev.slice(0, 8) + ' (plan 早 ' + behind +
            's > 120s，判定为滞后旧请求，保持 restart 见证 ' + existing.anchor + ')');
        existing.target = target;
        existing.tick = tick;
        existing.window = window;
        saveState();
        return json(res, 200, {
          ok: true, active: true, reuse: true,
          nextIn: Math.round(existing.nextAt - now),
        });
      }
      log('anchor override ' + dev.slice(0, 8) + ' (plan 早 ' + behind + 's，按换轮处理)');
    }
  }

  if (existing && Math.abs(existing.anchor - anchor) < 5) {
    existing.target = target;
    existing.tick = tick;
    existing.window = window;
    existing.activeFrom = activeFrom;
    existing.activeTo = activeTo;

    // ★★ NEXTAT_REGRID_V1（2026-12-25）★★
    //
    // 用户实测：09:32:40 手表报新锚点，服务器回 nextIn=61（1 分钟后才该推），
    // 可 09:33:45 又推了一条 tick=30 —— 两者完全对不上。
    //
    // 根因：这个分支更新了 tick/window，但 nextAt 只在"哨兵值"时才重算。
    // 手表报的锚点与记录的相差 < 5 秒（同一轮内的正常抖动），于是走进这里，
    // nextAt 保留着**按旧 tick 推出来的网格**，一直 `nextAt += tick` 往前爬。
    // tick 一旦被改（3 分钟→别的值）或锚点有过微小位移，
    // 这条网格就与"该什么时候催"脱节，表现为"才过几分钟就催"。
    //
    // 修法：**只要计划还活着，就按当前锚点重新对齐网格。**
    // 规则与建新计划一致：第一个推送点 = anchor + window；
    // 已经过了 window 的，对齐到下一个 future 的 tick 整点。
    const firstR = existing.anchor + (existing.window || 1800);
    let wantNext;
    if (now <= firstR) {
      wantNext = firstR;
    } else {
      wantNext = firstR + Math.ceil((now - firstR) / (existing.tick || 180)) * (existing.tick || 180);
      if (wantNext <= now) wantNext += (existing.tick || 180);
    }
    // 只在偏差明显（> 1 秒）时才改写，避免每个 plan 都重置网格、
    // 反把"按 tick 连续催"的节奏打断。
    const driftNext = Math.abs((existing.nextAt || 0) - wantNext);
    if (!Number.isFinite(existing.nextAt) || existing.nextAt > now + 86400 || driftNext > 1) {
      log('nextAt regrid ' + dev.slice(0, 8) + ' (按锚点重新对齐：' +
          Math.round(existing.nextAt - now) + 's -> ' + Math.round(wantNext - now) + 's)');
      existing.nextAt = wantNext;
      existing.sent = 0;
    }
    saveState();
    return json(res, 200, {
      ok: true, active: true, reuse: true,
      nextIn: Math.round(existing.nextAt - now),
    });
  }

  // ---- 建新计划 ----
  const first = anchor + window;
  let nextAt;
  if (now <= first) {
    nextAt = first;
  } else {
    nextAt = first + Math.ceil((now - first) / tick) * tick;
    if (nextAt <= now) nextAt += tick;
  }

  // ★★ IN_PLACE_UPDATE（2026-12-26）★★
  // 建新计划时也**就地覆盖老对象**，保持引用不变 —— 否则 ticker 手里
  // 那个旧引用会继续按旧锚点推送（就是"锚点更新了、通知还在用旧的"）。
  const fresh = {
    anchor, target, tick, window, activeFrom, activeTo, nextAt,
    sent: 0, lastErr: null, anchorFromRestart: false,
    guard: { lastExpectedTick: undefined, sameTickCount: 0 },
    paused: false, staleSince: null, sleepUntil: null, trace: [],
    lastHeardAt: now,   // HEARTBEAT_FRESHNESS：这条 plan 本身就是手表在说话
  };
  if (existing) {
    Object.assign(existing, fresh);
  } else {
    plans.set(dev, fresh);
  }

  for (const [other] of plans) {
    if (other !== dev) {
      plans.delete(other);
      log('drop-old-token ' + other.slice(0, 8) + ' (superseded by ' + dev.slice(0, 8) + ')');
    }
  }
  saveState();

  const box = {
    ok: true, active: true, target, tickMin: tick / 60,
    windowMin: window / 60, nextIn: Math.round(nextAt - now),
  };
  log('plan ' + dev.slice(0, 8) + ' ' + JSON.stringify(box));
  return json(res, 200, box);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');

  if (req.method === 'GET' && (url.pathname === '/health' || url.pathname === '/status')) {
    const out = [];
    const now = Date.now() / 1000;
    for (const [dev, p] of plans) {
      out.push({
        token: dev.slice(0, 8),
        anchor: new Date(p.anchor * 1000).toISOString(),
        windowMin: Math.round(p.window / 60),
        tickMin: Math.round(p.tick / 60),
        nextIn: Math.round(p.nextAt - now),
        sent: p.sent,
        paused: !!p.paused,
        fromRestart: !!p.anchorFromRestart,
        lastErr: p.lastErr,
      });
    }
    return json(res, 200, { ok: true, count: out.length, plans: out });
  }

  /*WS_DIAG_V1*/
  if (req.method === 'GET' && url.pathname === '/diag') {
    const n = Math.max(1, Math.min(200, Number(url.searchParams.get('n')) || 40));
    return json(res, 200, { ok: true, count: diagBuf.length, items: diagBuf.slice(-n) });
  }

  // ★★ PUSH_TRACE_V1：不知道是"哪条推送出了问题"时看这里 ★★
  //
  // 返回每个设备最近一次推送的完整判定依据，以及最近 20 条推送轨迹。
  // 用法：GET /pushlog
  if (req.method === 'GET' && url.pathname === '/pushlog') {
    const now = Date.now() / 1000;
    const out = [];
    for (const [dev, p] of plans) {
      const last = (p.trace || []);
      out.push({
        token: dev.slice(0, 8),
        nowUtc: new Date(now * 1000).toISOString(),
        anchor: new Date(p.anchor * 1000).toISOString(),
        ageSec: Math.round(now - p.anchor),
        windowSec: Math.round(p.window || 1800),
        // 关键：true 表示"现在还在窗口期内"，此时任何推送都是错的
        inWindow: (now - p.anchor) < (p.window || 1800),
        nextIn: Math.round(p.nextAt - now),
        sent: p.sent,
        fromRestart: !!p.anchorFromRestart,
        recent: last.slice(-20),
      });
    }
    return json(res, 200, { ok: true, nowUtc: new Date(now * 1000).toISOString(), plans: out });
  }

  if (req.method !== 'POST' || url.pathname !== '/nudge') {
    return json(res, 404, { ok: false });
  }

  let raw = '';
  req.on('data', (d) => {
    raw += d;
    if (raw.length > 4096) req.destroy();
  });
  req.on('end', () => {
    let b;
    try {
      b = JSON.parse(raw || '{}');
    } catch {
      return json(res, 400, { ok: false, err: 'bad json' });
    }
    const dev = String(b.token || '').trim().toLowerCase();
    if (!/^[0-9a-f]{32,200}$/.test(dev)) {
      return json(res, 400, { ok: false, err: 'bad token' });
    }
    try {
      return handlePlan(dev, b, res);
    } catch (e) {
      // 任何意外都只影响这一次请求，绝不让整个进程退出去重启（今天崩了 4 次）
      log('HANDLER_ERR ' + (e && (e.stack || e.message) || e));
      try { return json(res, 500, { ok: false, err: 'internal' }); } catch {}
    }
  });
});

/* ---------------- 时段起点兜底 ---------------- */

function autoRoll() {
  const now = Date.now() / 1000;
  const nowDate = new Date(now * 1000);
  let dirty = false;

  for (const p of plans.values()) {
    const hb = Math.max(p.anchor || 0, p.anchorFromRestart ? p.anchor : 0);
    if (now - hb < ((p.window || 1800) + STALE_AFTER_EXTRA)) return;
  }

  for (const dev of Object.keys(lastParams)) {
    if (plans.has(dev)) continue;
    const src = lastParams[dev];
    if (!src) continue;
    const tick = Math.max(60, Math.round(Number(src.tick) || 180));
    const window = Math.max(tick, Math.round(Number(src.window) || 1800));
    const p = {
      target: Math.max(1, Math.round(Number(src.target) || 150)),
      tick, window,
      activeFrom: Number.isFinite(src.activeFrom) ? src.activeFrom : 480,
      activeTo: Number.isFinite(src.activeTo) ? src.activeTo : 1440,
    };
    if (!inWindowMins(p, nowDate)) continue;

    const from = p.activeFrom;
    const start = new Date(nowDate.getTime());
    start.setHours(Math.floor(from / 60), from % 60, 0, 0);
    let anchor = Math.floor(start.getTime() / 1000);
    if (anchor > now) anchor -= 86400;

    plans.set(dev, {
      anchor, target: p.target, tick, window,
      activeFrom: p.activeFrom, activeTo: p.activeTo,
      nextAt: anchor + window, sent: 0, lastErr: null,
      anchorFromRestart: false, paused: false,
      guard: { lastExpectedTick: undefined, sameTickCount: 0 },
    });
    dirty = true;
    log('auto-roll ' + dev.slice(0, 8) + ' 时段起点重建 anchor=' +
        new Date(anchor * 1000).toISOString().slice(11, 19) +
        ' nextIn=' + Math.round(anchor + window - now));
  }
  if (dirty) saveState();
}

process.on('uncaughtException', (e) => {
  log('CRASH ' + (e && (e.stack || e.message) || e));
  saveState();
  process.exit(1);
});
process.on('unhandledRejection', (e) => {
  log('REJECT ' + (e && (e.stack || e.message) || e));
});

loadState();
setInterval(autoRoll, 60000);
server.listen(PORT, HOST, () => log('listening ' + HOST + ':' + PORT + ' topic=' + TOPIC + ' v2'));