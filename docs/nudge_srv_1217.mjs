// 催步推送服务（本机 127.0.0.1:18081）
//
// 手表把「这一轮催命」报上来（anchor/target/tick/window），这里每 tick 分钟
// 用 APNs 推一条到手表。手表上的通知扩展 WatchStepNSE 在**投递那一刻**现查
// CMPedometer，把正文改成"还差 N 步"或"本轮完成 ✓"。
//
// 为什么必须这样：本地预排的通知正文在排进去那一刻就冻死了，表睡着的时候
// 没有任何进程能在弹出前改它，所以「还差 140 步」会一路重复到走够为止。
//
// 2026-12-09 修：**计划落盘**。
// 之前 plans 只在内存里，node 每次退出（23:44 / 00:28 / 00:49 各一次）就全丢，
// 手表那边不知道，本地预排照响、服务器静默 —— 用户看到的就是"笨的那条在响，
// 推送停了"。更糟的是走够后 NSE 发来的 restart 找不到 p 就被直接丢弃，
// 这一轮彻底哑掉。现在：plans.json 落盘，重启读回；restart 找不到就重建；
// 崩溃也记日志。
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
// 静音开关：存在就一律不推（见 MUTE_V1）
const MUTE_PATH = 'C:\\Users\\Public\\watchsteps\\mute';
// 手表通知扩展走够后回吐用的地址（走 watch_api 的 /nudge 代理）
const PUBLIC_URL = 'https://watch.webchangming.top/nudge';
// 本地备胎比网格点晚多少秒，必须与 WatchEngine.chainGrace 一致。
// 推送下来带给扩展，扩展据此算「同刻还挂着的那条」是哪个窗口。
const GRACE_SEC = 40;
// 手表超过这么久没上报就丢计划（防止手表离线后无限期推下去）
const HARD_IDLE = 3 * 3600;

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
// GET /diag?n=N -> 最近 N 条埋点（进程内存，重启即清）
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
    const client = http2.connect('https://api.push.apple.com:443');
    let done = false;
    const finish = (v) => {
      if (done) return;
      done = true;
      try { client.close(); } catch {}
      resolve(v);
    };
    client.on('error', (e) => finish({ ok: false, err: String((e && e.message) || e) }));
    const req = client.request({
      ':method': 'POST',
      ':path': '/3/device/' + devToken,
      authorization: 'bearer ' + token(),
      'apns-topic': TOPIC,
      'apns-push-type': 'alert',
      'apns-priority': '10',
      'apns-collapse-id': String(collapseId || 'ws-nudge').slice(0, 64),
    });
    let status = 0;
    let body = '';
    req.on('response', (h) => { status = h[':status']; });
    req.on('data', (d) => { body += d; });
    req.on('end', () => finish({ ok: status === 200, status, body }));
    req.setTimeout(8000, () => {
      try { req.close(); } catch {}
      finish({ ok: false, err: 'timeout' });
    });
    req.end(JSON.stringify(payload));
  });
}

// token -> { anchor, target, tick, window, nextAt, sent, lastErr }
const plans = new Map();

// 每个设备最后一次用过的参数 —— restart 找不到计划时拿它重建。
// NSE 发的 restart 只带 token，不带参数，没有这个就只能猜。
let lastParams = {};

function saveState() {
  try {
    const obj = { savedAt: Math.floor(Date.now() / 1000), lastParams, plans: Object.fromEntries(plans) };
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
      // 重启期间错过的槽位不要一口气补推：对齐到下一个未来网格点。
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

function makePayload(dev, p, tickNo) {
  return {
    aps: {
      // 占位字会在投递前被手表上的通知扩展换成实时数字
      alert: { title: '该起身走走了', body: '本轮还没走够 ' + p.target + ' 步' },
      sound: 'default',
      'mutable-content': 1,
      category: 'ws.nudge.cat',
      'thread-id': 'ws.nudge',
    },
    ws: 1,
    dev: dev,                       // 扩展走够时用它回来取消，扩展自己拿不到 APNs token
    // 扩展走够后要回吐的地址。没有这一行，扩展就不知道往哪报，
    // 4.30 的「走够后自动开下一轮」等于死代码 —— 之前一直没生效就是这个原因。
    cancel: PUBLIC_URL,
    // 本地备胎比网格点晚多少秒（对应 WatchEngine.chainGrace）。
    // 扩展撤槽位时要用它算窗口，写死在两边容易不一致。
    grace: GRACE_SEC,
    anchor: p.anchor,
    target: p.target,
    window: p.window,
    tick: tickNo,
  };
}

// ---- 生效时段门禁 ----
//
// 服务端只认时间，不知道用户的生效时段；本地链一过 23:30 就收工，
// 而这里会把 3 分钟一条一路推到 HARD_IDLE（3 小时）——整夜吵人。
// 手表的 plan 请求会带 activeFrom/activeTo（分钟）；没带就用默认 08:00–24:00，
// 与 Config 的默认 startMinute=480 / endMinute=0 一致。
function inWindowMins(p, d) {
  const from = Number.isFinite(p.activeFrom) ? p.activeFrom : 480;
  const to = Number.isFinite(p.activeTo) ? p.activeTo : 1440;
  if (from === to) return true;
  const m = d.getHours() * 60 + d.getMinutes() + d.getSeconds() / 60;
  if (to >= 1440) return m >= from;
  if (from < to) return m >= from && m < to;
  return m >= from || m < to;
}

// 现在不在窗口内 → 返回距下一次开始的秒数；在窗口内 → 0
function secsToWindow(p, nowSec) {
  const now = new Date(nowSec * 1000);
  if (inWindowMins(p, now)) return 0;
  const from = Number.isFinite(p.activeFrom) ? p.activeFrom : 480;
  const to = Number.isFinite(p.activeTo) ? p.activeTo : 1440;
  const m = now.getHours() * 60 + now.getMinutes() + now.getSeconds() / 60;
  let delta = from - m;
  if (to < 1440 && from > to && m >= to) delta = from - m;   // 跨午夜时段，等今晚的起点
  if (delta <= 0) delta += 1440;
  return Math.ceil(delta * 60);
}

async function ticker() {
  const now = Date.now() / 1000;
  let dirty = false;
  for (const [dev, p] of plans) {
    // 只有手表彻底失联（很久没上报）才丢计划；坐得越久越该催，
    // 不能拿 anchor+window 当寿命 —— 那刚好是「坐满 30 分钟」那一刻。
    if (now > p.anchor + HARD_IDLE) {
      plans.delete(dev);
      dirty = true;
      log('expire ' + dev.slice(0, 8));
      continue;
    }
    // 生效时段：不在窗口内就把下一次推到窗口起点，一次都不推。
    const waitSec = secsToWindow(p, now);
    if (waitSec > 0) {
      const target = now + waitSec;
      // 每 5 秒 ticker 都会跑到这里，别每轮都改写/刷日志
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

    // STALE_V1（2026-12-11，撤掉 ROLL_V1）
    //
    // 之前我在这里写了一段「窗口过了就把锚点往前滚一格」的逻辑 —— 那是错的：
    // 服务器并不知道手表什么时候开的新一轮，自己编一个锚点只会继续拿假时间催。
    // 日志里 `roll 62a23089 -> 01:00:00` 就是这么来的。
    //
    // 现在：如果锚点已经超出窗口太多（说明手表那头很久没上报了），
    // **直接停推**，把 nextAt 放到很远，等手表重新上报新锚点。
    // 宁可静默，也绝不拿一个假锚点去催人。
    // STALE_V2（2026-12-11）
    //
    // 我上一版把门槛设成 `window + tick`（33 分钟）——**那是错的**。
    // 按用户定的语义：锚点是「这一轮开始的时刻」，坐满 30 分钟之后
    // 应该**一直每 tick 催下去，直到走够为止**。
    // 33 分钟就停推 = 坐满半个小时它自己闭嘴，用户看到的就是
    // 「20 分钟了只响过一次，然后完全没声」。
    //
    // 真正的失联判据是「手表很久没上报」，和窗口无关。
    // 这里用 HARD_IDLE（3 小时）的一半作为界线：
    // 超过它说明手表很可能断网/关机，停推是合理的——但绝不自己编锚点。
    const STALE_AFTER = (p.window || 1800) + 90 * 60;
    if (now > p.anchor + STALE_AFTER) {
      // ★★ STALE_SELFHEAL_V1（2026-12-17）★★
      //
      // 旧行为：把 nextAt 推到 now+86400，然后**一直等手表重新上报**。
      // 但手表那头 thinking "我已经在跑了"，只在锚点变化时才 sync ——
      // 于是两边互相等待，死锁 2.5 小时（2026-12-17 15:00~16:25 实测）。
      //
      // 新行为：stale 不是终点，是"手表很久没说话"的信号。
      //   ① 先按原逻辑停推（避免拿假锚点催人）
      //   ② 但超过 staleGrace 后，**用 lastParams 自己重开一轮**（锚点=现在-窗口，
      //      于是下一次推送就在一个 tick 之后），不再无限期干等。
      //   ③ 重开前检查是否在生效时段内，时段外照旧 quiet。
      const far = now + 86400;
      const staleSince = p.staleSince || now;
      const staleGrace = 10 * 60;          // 静默 10 分钟后就自己重开
      if (!p.staleSince) { p.staleSince = staleSince; dirty = true; }
      if (Math.abs((p.nextAt || 0) - far) > 60) {
        p.nextAt = far;
        dirty = true;
        log('stale ' + dev.slice(0, 8) + ' anchor=' +
            new Date(p.anchor * 1000).toISOString().slice(11, 19) +
            ' 已超窗口，停推等手表上报');
      }
      if (now - staleSince >= staleGrace && !secsToWindow(p, now)) {
        const src = lastParams[dev] || p;
        const t = Math.max(60, Math.round(Number(src.tick) || p.tick || 180));
        const w = Math.max(t, Math.round(Number(src.window) || p.window || 1800));
        const newAnchor = Math.floor(now - w);
        Object.assign(p, {
          anchor: newAnchor,
          target: Math.max(1, Math.round(Number(src.target) || p.target || 150)),
          tick: t, window: w,
          nextAt: newAnchor + w + t,          // 一个窗口 + 一个 tick 后再开始催
          sent: 0, lastErr: null,
          staleSince: null, anchorFromRestart: false,
        });
        dirty = true;
        log('stale self-heal ' + dev.slice(0, 8) + ' 静默超 ' +
            Math.round((now - staleSince) / 60) + ' 分钟，用 lastParams 重开一轮 anchor=' +
            new Date(newAnchor * 1000).toISOString().slice(11, 19) +
            ' nextIn=' + Math.round(p.nextAt - now));
      }
      continue;
    }
    if (p.staleSince) { p.staleSince = null; dirty = true; }

    if (now < p.nextAt) continue;
    // 4.34：没坐满 window 绝对不推。
    // 旧逻辑从 anchor+tick 就开始推，走够一重置，3 分钟后又来一条 ——
    // 那就是「明明刚走完还在催」的刷屏来源。
    const n = Math.round((p.nextAt - p.anchor) / 60);
    p.nextAt += p.tick;
    p.sent += 1;
    dirty = true;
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

function json(res, code, obj) {
  const s = JSON.stringify(obj);
  res.writeHead(code, { 'content-type': 'application/json', 'content-length': Buffer.byteLength(s) });
  res.end(s);
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  if (req.method === 'GET' && (url.pathname === '/health' || url.pathname === '/status')) {
    const out = [];
    for (const [dev, p] of plans) {
      out.push({
        token: dev.slice(0, 8),
        anchor: new Date(p.anchor * 1000).toISOString(),
        windowMin: Math.round(p.window / 60),
        tickMin: Math.round(p.tick / 60),
        nextIn: Math.round(p.nextAt - Date.now() / 1000),
        sent: p.sent,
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
  if (req.method !== 'POST' || url.pathname !== '/nudge') return json(res, 404, { ok: false });

  let raw = '';
  req.on('data', (d) => {
    raw += d;
    if (raw.length > 4096) req.destroy();
  });
  req.on('end', () => {
    let b;
    try { b = JSON.parse(raw || '{}'); } catch { return json(res, 400, { ok: false, err: 'bad json' }); }
    const dev = String(b.token || '').trim().toLowerCase();
    if (!/^[0-9a-f]{32,200}$/.test(dev)) return json(res, 400, { ok: false, err: 'bad token' });

    if (b.cancel || b.stop) {
      const p = plans.get(dev);
      // 走够了：这一轮结束，但不是永久停 —— 把锚点推到此刻，立刻开下一轮。
      // 不这么做的话，走够一次就再也不提醒了（手表不重新打开就不会再 plan）。
      if (b.restart) {
        const src = p || lastParams[dev] || null;
        const tick = Math.max(60, Math.round(Number(src && src.tick) || 180));
        const base = p || {
          target: Math.max(1, Math.round(Number(src && src.target) || 150)),
          tick,
          window: Math.max(tick, Math.round(Number(src && src.window) || 1800)),
          activeFrom: src && Number.isFinite(src.activeFrom) ? src.activeFrom : 480,
          activeTo: src && Number.isFinite(src.activeTo) ? src.activeTo : 1440,
          sent: 0,
          lastErr: null,
        };
        // RESTART_ANCHOR_V1（2026-12-10）
        // 以前这里用 Date.now()：手表走够那一刻到请求到达服务器可能差几秒到
        // 几十秒，新网格就从错的地方开始，下一轮第一条会偏。改成用手表传上来
        // 的真锚点；只有它明显不合理（缺失 / 太旧 / 在未来）时才退回 now。
        const wantAnchor = Number(b.anchor);
        const nowS = Math.floor(Date.now() / 1000);
        if (isFinite(wantAnchor) && wantAnchor > 0
            && wantAnchor <= nowS + 120 && nowS - wantAnchor < 3600) {
          base.anchor = Math.floor(wantAnchor);
        } else {
          base.anchor = nowS;
          log('restart anchor fallback (got ' + b.anchor + ')');
        }
        // AUTH_ANCHOR_V1：标记这个锚点是 restart 见证的真实时刻，
        // 后续 plan 不许覆盖它（除非 plan 的锚点更早，说明又换了一轮）。
        //
        // ★★ CHARGE_GUARD_V1（2026-12-14）★★
        // 用户充电时手表休眠，NSE 在"没在走"的状态下报了一次 restart，
        // 那个时刻被当成了权威锚点（21:03）。之后每次手动「重新开始」发的是
        // plan，全被 anchor locked 拒掉 → 通知按 21:03 算"已坐 78 分钟"，
        // 主界面按 22:16 算"25 分钟 0 步"，两边差 73 分钟，重置多少次都没用。
        //
        // 判据：restart 报的锚点如果**比上一轮的锚点新得离谱**
        //   （上一轮锚点存在、且 restart 锚点比它晚超过一整个 window），
        // 说明这是休眠/充电后补上来的一次假事件，不能当权威。
        const prevAnchor = p && typeof p.anchor === 'number' ? p.anchor : 0;
        const prevWindow = (p && p.window) || base.window || 1800;
        const suspicious = prevAnchor > 0 && (base.anchor - prevAnchor) > prevWindow;
        base.anchorFromRestart = !suspicious;
        if (suspicious) {
          log('restart anchor not authoritative (prev=' + prevAnchor +
              ' gap=' + (base.anchor - prevAnchor) + 's > window, 疑似充电/休眠补报)');
        }
        // PLAN_V2：新一轮第一次推送在一整个窗口之后
        base.paused = false;   // PAUSE_V1：新一轮 = 恢复推送
        base.nextAt = base.anchor + (base.window || 1800);
        base.sent = 0;
        base.lastErr = null;
        plans.set(dev, base);
        saveState();
        log('restart ' + dev.slice(0, 8) + (p ? '' : ' (rebuilt)') + ' tick=' + base.tick);
        return json(res, 200, { ok: true, active: true, restarted: true, nextIn: base.tick });
      }
      // PAUSE_V1（2026-12-11）
      //
      // 以前 `cancel` 是「删掉计划」。后果很严重：手表暂停时发 cancel，
      // 但主 App 的 sync() 每轮 tick 还会发 plan，一收到 plan 就重建计划 ——
      // 于是用户按了暂停，服务器照样每 3 分钟推，连推几十分钟。
      // 日志铁证：07:03:19 cancel → 07:06:01 push → 07:36 起一直推。
      //
      // 现在 `cancel` = **进入暂停态**（保留计划、标记 paused）。
      // 暂停期间收到 plan 一律不复活；只有显式 restart / resume 才恢复。
      const keep = plans.get(dev) || { anchor: 0, target: 150, tick: 180, window: 1800, sent: 0 };
      keep.paused = true;
      keep.nextAt = Number.MAX_SAFE_INTEGER;
      plans.set(dev, keep);
      saveState();
      log('pause ' + dev.slice(0, 8) + ' (计划保留，等 resume)');
      return json(res, 200, { ok: true, active: false, paused: true, nextIn: 86400 });
    }

    // MUTE_V1（2026-12-11）
    // 用户在手表外面、没法改设置，需要「先别推」的紧急开关。
    // 存在 C:\Users\Public\watchsteps\mute 文件里：
    //   文件在 → 所有 plan 一律不建计划，直接回 muted:true（手表会理解为本地接管）
    //   文件删 → 恢复正常
    // 用文件而不是变量，是为了重启服务后依然生效，也方便远程/远程开机后手动控制。
    if (fs.existsSync(MUTE_PATH)) {
      plans.delete(dev);
      saveState();
      log('muted ' + dev.slice(0, 8) + ' (plan ignored)');
      return json(res, 200, { ok: true, active: false, muted: true, nextIn: 86400 });
    }

    const anchor = Number(b.anchor);
    const target = Math.max(1, Math.round(Number(b.target) || 150));
    const tick = Math.max(60, Math.round((Number(b.tickMinutes) || 3) * 60));
    const window = Math.max(tick, Math.round((Number(b.windowMinutes) || 30) * 60));
    const activeFrom = Number.isFinite(Number(b.activeFrom)) && b.activeFrom !== undefined
      ? Math.max(0, Math.min(1440, Math.round(Number(b.activeFrom)))) : 480;
    const activeTo = Number.isFinite(Number(b.activeTo)) && b.activeTo !== undefined
      ? Math.max(0, Math.min(1440, Math.round(Number(b.activeTo)))) : 1440;
    if (!isFinite(anchor) || anchor <= 0) return json(res, 400, { ok: false, err: 'bad anchor' });
    lastParams[dev] = { target, tick, window, activeFrom, activeTo };

    const existing = plans.get(dev);
    // PAUSE_V1：暂停态收到 plan 只更新参数，绝不复活。
    // 恢复必须靠 restart（走够/重新开始）或显式 resume。
    if (existing && existing.paused && !b.resume) {
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      // ANCHOR_KEEP_V1：暂停期间**不要用 plan 的锚点覆盖**。
      // plan 里的锚点是"手表此刻认为的起点"，而 restart 里的是"扩展判定走够的
      // 真实时刻"。后者更准（那一刻发生的），前者只是近似。
      // 2026-12-13 实测：19:09 走够（NSE_RESTART），19:15 手表醒来发 plan，
      // 锚点被改成 19:15 —— 于是通知说"已坐 30 分钟"而主界面说"还剩 6 分钟"，
      // 两个界面用了两个锚点，用户看到的就是自相矛盾。
      log('paused ' + dev.slice(0, 8) + ' (plan ignored)');
      return json(res, 200, { ok: true, active: false, paused: true, nextIn: 86400 });
    }

    // ★★ AUTH_ANCHOR_V1（2026-12-13 第二次改）★★
    //
    // 我上一版加的 "anchor kept（只允许往早推）" 是**错的，已撤掉**。
    // 它的前提是"plan 的锚点总是偏差"，但实际发生过：
    //   restart 21:04 → 服务器锚点是 21:04
    //   21:34 手表报锚点 21:34（新一轮），drift +1800s 被当成"误差"忽略
    //   → 服务器永远停在 21:04，扩展查 [21:04, 21:34] 把上一轮的步算进来
    //   → 一步没走却报"走满了"。**规则把真实的新一轮锁死了。**
    //
    // 现在的规矩：**锚点的权威来源是 `restart`（扩展在走够那一刻写的真实时刻）**。
    //   · 收到 restart → 无条件用它的锚点（扩展刚刚确认过走够，这是事实）。
    //   · 收到 plan    → 只有在"本轮还没有 restart 记录"时才用它的锚点；
    //                    有 restart 记录就只更新参数，不碰锚点。
    // 这样扩展、服务器、主界面用的是**同一个起点**，不可能再出现
    // "通知说已坐 30 分钟、主界面说还剩 6 分钟"这种自相矛盾。
    if (existing && existing.anchorFromRestart) {
      const drift = Math.floor(anchor) - existing.anchor;
      // ★★ STICKY_V1（2026-12-16）★★
      // 2026-12-16 实测：手表在「走够那一刻」连发 restart + 多次 plan，
      // 报上来的锚点相差 2~6 秒。旧规则 `drift > -5` 是硬边界，
      // 同一秒里 A 请求算出 -3（locked）、B 请求算出 -6（override）
      // → 服务器把同一轮处理两遍，日志：
      //   08:46:28 anchor locked
      //   08:46:28 anchor override → plan nextIn=147
      //   08:46:29 plan nextIn=1772
      // 用户看到的就是「一条通知到了、刚坐下又来一条」。
      //
      // 新规则（分三段，已在 sim_anchor2.js 里验证）：
      //   drift >  window    → 明显手动重置（如 73 分钟）
      //   drift >= 60s       → 偏晚也可信，视为手动重置（小步重置也要生效）
      //   -30s <= drift <60s → 抖动带：保守 reuse，不改锚点、不重置网格
      //   drift < -30s       → 明显偏早，是真的换轮了，接受 plan
      if (drift > window) {
        log('anchor accept manual reset ' + dev.slice(0, 8) +
            ' (plan=' + Math.floor(anchor) + ' 比 restart 见证 ' + existing.anchor +
            ' 晚 ' + drift + 's > window)');
        existing.anchorFromRestart = false;
      } else if (drift >= 60) {
        log('anchor accept manual reset ' + dev.slice(0, 8) +
            ' (plan 晚 ' + drift + 's, 视为手动重新开始)');
        existing.anchorFromRestart = false;
      } else if (drift >= -30) {
        existing.target = target;
        existing.tick = tick;
        existing.window = window;
        existing.activeFrom = activeFrom;
        existing.activeTo = activeTo;
        saveState();
        log('anchor sticky ' + dev.slice(0, 8) + ' (drift=' + drift +
            's 在抖动带内，保持 restart 见证 ' + existing.anchor + ')');
        return json(res, 200, { ok: true, active: true, reuse: true,
                                nextIn: Math.round(existing.nextAt - Date.now() / 1000) });
      } else {
        log('anchor override ' + dev.slice(0, 8) + ' (plan 早 ' + (-drift) +
            's，按换轮处理)');
      }
    }

    if (existing && Math.abs(existing.anchor - anchor) < 5) {
      existing.target = target;
      existing.tick = tick;
      existing.window = window;
      existing.activeFrom = activeFrom;
      existing.activeTo = activeTo;
      saveState();
      // ACTIVE_V1（2026-12-11）
    // `active: true` 是手表端判断「服务器真的在替我推」的唯一凭据。
    // 光有 2xx 不算 —— 那只说明消息发出去了，不代表服务器记下了这一轮。
    // 手表端 pushAlive() 只看这个字段，它直接决定「本地要不要排通知」。
    return json(res, 200, { ok: true, active: true, reuse: true,
                            nextIn: Math.round(existing.nextAt - Date.now() / 1000) });
    }

    const now = Date.now() / 1000;
    // PLAN_V2：新一轮的第一次推送 = anchor + window（窗口期不催）。
    // 锚点一变，旧计划立刻作废，重新等满一个窗口。
    const first = anchor + window;
    let nextAt;
    if (now <= first) {
      nextAt = first;
    } else {
      nextAt = first + Math.ceil((now - first) / tick) * tick;
      if (nextAt <= now) nextAt += tick;
    }
    // plan 建的锚点没有 restart 见证，标记为 false —— 后续 restart 可以覆盖它。
    plans.set(dev, { anchor, target, tick, window, activeFrom, activeTo, nextAt,
                     sent: 0, lastErr: null, anchorFromRestart: false });
    saveState();
    // ONETOKEN_V1（2026-12-12）
    //
    // **同一个时刻只可能有一块表在报**，所以除当前 token 之外的所有计划都是
    // 失效的旧 token（重装 / 重签 / 系统更新都会换 APNs token）。
    // 以前这些旧计划会一直推到 HARD_IDLE（3 小时）才过期，于是两个 token
    // 各自按自己的 3 分钟网格推 —— 用户看到的就是「隔 1 分 45 秒又来一条」。
    // 日志铁证：02:14~02:29 期间 `a1443188` 和 `754a68f1` 交替各推一条，同一 tick 号。
    for (const [other] of plans) {
      if (other !== dev) {
        plans.delete(other);
        log('drop-old-token ' + other.slice(0, 8) + ' (superseded by ' + dev.slice(0, 8) + ')');
      }
    }

    const box = { ok: true, active: true, target, tickMin: tick / 60,
                  windowMin: window / 60, nextIn: Math.round(nextAt - now) };
    log('plan ' + dev.slice(0, 8) + ' ' + JSON.stringify(box));
    return json(res, 200, box);
  });
});

// ★★ AUTO_ROLL_V1（2026-12-15）★★
//
// 问题：计划过期（HARD_IDLE 3 小时）后就从 plans 里删掉，ticker 手上是空的。
// 到了当天生效时段的起点（比如 08:00）它**什么都不会做**——只能等手表下一次
// 醒来发 plan。手表在你点进主界面之前都在睡觉，于是 08:00 该开始的这一轮
// 一直拖到 08:47 你点进去才开工，08:30 那条直接漏掉（2026-12-15 实测）。
//
// 修法：服务端**自己守时段起点**。手上没有计划、但有该设备的 lastParams 时，
// 一到从时刻就自己建一轮（锚点 = 起点，nextAt = 起点 + window）。
// 参数全部取自 lastParams —— 也就是手表最后一次真实上报的值。
//
// 注意：用户改了时段（在手表上改 activeFrom/activeTo），会作为 plan 上报，
// lastParams 随之更新并落盘；所以下次起点自动跟着新时段走，**不会硬编码 08:00**。
// 默认值 480 只在"该设备从来没上报过"时才会用到。
function autoRoll() {
  const now = Date.now() / 1000;
  const nowDate = new Date(now * 1000);
  let dirty = false;
  // ★ 只要有一个设备有心跳（还在报 plan / restart），就不能替别的设备瞎建计划。
  //   否则会给「早已换掉的旧 token」建一份，它每条都推给无效 token（BadDeviceToken 堆积）。
  //   只有当所有设备都静默（超 STALE_AFTER）时，时段起点这条兜底才生效 ——
  //   这正是 2026-12-15 早上那个场景：昨夜 19:05 起计划全空，08:00 没人开工。
  for (const p of plans.values()) {
    const hb = Math.max(p.anchor || 0, p.anchorFromRestart ? p.anchor : 0);
    if (now - hb < ((p.window || 1800) + 90 * 60)) return;   // 有活设备，不插手
  }
  for (const dev of Object.keys(lastParams)) {
    if (plans.has(dev)) continue;                 // 已有计划，不插手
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
    if (!inWindowMins(p, nowDate)) continue;      // 不在时段内，什么都别做
    // 起点 = 今天（或跨午夜时区的今天）的窗口开始时刻，取最近一个不晚于现在的
    const from = p.activeFrom;
    const start = new Date(nowDate.getTime());
    start.setHours(Math.floor(from / 60), from % 60, 0, 0);
    let anchor = Math.floor(start.getTime() / 1000);
    if (anchor > now) anchor -= 86400;            // 还没到今天的起点 → 用昨天的（跨午夜时段）
    plans.set(dev, {
      anchor, target: p.target, tick, window,
      activeFrom: p.activeFrom, activeTo: p.activeTo,
      nextAt: anchor + window, sent: 0, lastErr: null,
      anchorFromRestart: false, paused: false,
    });
    dirty = true;
    log('auto-roll ' + dev.slice(0, 8) + ' 时段起点重建 anchor=' +
        new Date(anchor * 1000).toISOString().slice(11, 19) +
        ' nextIn=' + Math.round(anchor + window - now));
  }
  if (dirty) saveState();
}

// 崩了也要留下证据 —— 之前 node 退出后 nudge.out 里只有一行
// "node exited, restart in 5s"，没有任何栈，等于没线索。
process.on('uncaughtException', (e) => {
  log('CRASH ' + (e && (e.stack || e.message) || e));
  saveState();
  process.exit(1);
});
process.on('unhandledRejection', (e) => {
  log('REJECT ' + (e && (e.stack || e.message) || e));
});

loadState();
// 每分钟守一次时段起点（ticker 5 秒一轮，这里不需要那么密）
setInterval(autoRoll, 60000);
// 注意：启动时不立刻 autoRoll。loadState 刚读回的计划需要先被 ticker
// 跑一轮判定 stale/quiet，否则会在"旧计划还在"的瞬间被误判成静默。
server.listen(PORT, HOST, () => log('listening ' + HOST + ':' + PORT + ' topic=' + TOPIC));
