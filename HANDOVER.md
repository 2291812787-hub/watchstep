# 催步 WatchStep 项目交接文档

> 生成时间：2026-12-31
> 交接人：小满（前一个接手改代码的 AI）
> 接手人请从「第七节 现状与已知问题」读起，那里是我留下的坑。

---

## 一、这个项目要实现什么

**用户原话（产品红线，不要改）**：

> 步数是一定要写的，写步数还差多少，这是一个非常关键的点。只有这个东西才会催着你马上走起来。
> 看到步数在不断减少，就会有一种激励感。

**核心规则**：

| 项 | 值 |
|---|---|
| 一轮长度 | 30 分钟 |
| 目标步数 | 150 步（可配） |
| 一轮内走满 | **立刻**弹「走够了」，并归零开新一轮 |
| 一轮没走满 | 到 30 分钟开始催，之后每 3 分钟一条 |
| 提醒正文 | `本轮还差 N 步（X/150）· 已坐 M 分钟` |
| 充电 / 摘下 / 暂停 | 一律不提醒 |
| 生效时段 | 08:00 – 00:30（可配，跨午夜） |

**用户的强诉求**：
1. 走满要**立刻**知道，不能等下一轮催促期（他曾明确抱怨「以前 30 秒内走满马上就弹，现在要等 3 分钟」）。
2. **不许静默**：宁可多响一条，也不能整轮一条都不响。
3. 主界面和通知**必须显示同一组数字**。

---

## 二、仓库

```
https://github.com/2291812787-hub/watchstep
```

- 主分支：`main`
- 本地路径（我这台设备上）：`/var/minis/shared/watchstep`
- 最新提交：`6cbb2a3` → 版本 **4.62(105)**
- 分支 `ci-build`：CI 产出的未签名 IPA 放在这里（`WatchStep.ipa`）

**目录结构**：

```
Sources/
  WatchStep/            手机端 App（目前很薄）
  WatchStepCore/        纯逻辑，可在 Linux 上跑测试
    AnchorStore.swift      锚点存取（核心状态）
    SharedState.swift      主 App 与通知扩展共享的 App Group 状态
    RuleEngine.swift       唯一的判定入口 decide()
    WindowEntry.swift      跨进生效时段时抬锚点（我新加的，未真机验证）
    Config.swift / NudgeText.swift / Surroundings.swift
  WatchStepWatch/       watchOS 主 App
    Core/WatchEngine.swift   1711 行，全部核心逻辑（tick / apply / reconcile）
    Core/NotificationPlanner.swift  本地通知排期（kickoff）
    Core/NudgePush.swift     向服务器上报 plan / restart
    Core/StepReader.swift    CMPedometer 读取 + 缓存
    UI/ContentView.swift     主界面（三档状态 + 倒计时）
  WatchStepNSE/        通知扩展（529 行）
    NotificationService.swift  收到推送时现查步数、改写正文、判走够
  WatchStepWidget/     表盘复杂功能
Tests/WatchStepCoreTests/   单元测试（Linux 可跑）
docs/nudge_srv_live_20261231.mjs   服务器脚本（线上版本快照）
.github/workflows/
  ci.yml          编译 + 产出未签名 IPA
  testflight.yml  签名 + 上传 TestFlight
project.yml       由 xcodegen 生成 .xcodeproj
```

---

## 三、三大部分分别跑在哪

### 3.1 手表 App（watchOS）

- **编译**：GitHub Actions，`.github/workflows/ci.yml`，`runs-on: macos-15`
- **签名上传**：`.github/workflows/testflight.yml`
- **分发**：TestFlight → 手表

### 3.2 推送服务器（Windows，机器名「长明」）

| 项 | 值 |
|---|---|
| 主脚本 | `C:\Users\Public\nudge_srv.mjs` |
| 大小 | 54514 字节（v35） |
| 监听 | `127.0.0.1:18081` |
| 日志 | `C:\Users\Public\watchsteps\nudge.log` |
| 诊断日志 | `C:\Users\Public\watchsteps\diag.jsonl` |
| 计划状态 | `C:\Users\Public\watchsteps\plans.json` |
| 启动脚本 | `C:\Users\Public\nudge_run.bat` |
| 自启 | 计划任务 `watch-nudge`（node 退出 5 秒后自动重拉） |
| 对外域名 | `https://watch.webchangming.top/nudge`（Cloudflare → frp 隧道） |
| APNs Key | `C:\Users\Public\AuthKey_44W7L866HJ.p8`，KEY_ID=`44W7L866HJ`，TEAM=`M9J47QVZX7` |
| APNs Topic | `top.webchangming.step.watchkitapp` |

**接口**：
- `POST /nudge` — 手表上报（`plan` / `restart` / `cancel` / `resume`）
- `GET /status` 或 `/health` — 当前计划
- `GET /diag?n=40` — 服务器内存里的诊断环（注意：公网那层要 token）
- `GET /pushlog` — 每设备最近推送判定依据

**⚠ 重要**：公网 `watch.webchangming.top` 和长明上的 v35 **不一定是同一份**。
我实测时公网 `/status`、`/pushlog` 都是 404，根路径是「输入口令」页，
说明前面还有一层别的服务。**接手第一件事：确认公网到底转发到了哪个进程。**

### 3.3 手机上的 Linux 沙盒（我用的环境）

用于：编辑代码、跑 git、调 GitHub / ASC API、通过 `nanomuse-pc` 操作长明。

---

## 四、完整发版流程

### 4.1 改代码 → 出包

```bash
cd /var/minis/shared/watchstep
# 改 Sources/ 下的代码
# 升版本号（必须在 project.yml 里改）
#   MARKETING_VERSION: "4.63"
#   CURRENT_PROJECT_VERSION: "106"
git add -A && git commit -m "..."
git push https://x-access-token:$(cat /var/minis/shared/keys/gh_token)@github.com/2291812787-hub/watchstep.git main
```

### 4.2 等 CI 编译

```bash
TOKEN=$(cat /var/minis/shared/keys/gh_token)
curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.github.com/repos/2291812787-hub/watchstep/actions/runs?per_page=1"
```

看两个 job：
- `逻辑测试`（`swift test`）—— 编译通过的基本信号
- `无签名 IPA` —— 出包

**macOS runner 排队被取消是常态**。我遇到过一天七次 `conclusion: cancelled`。
`swift test` 过了但 IPA 被取消 → 推一个空提交重触发即可：

```bash
git commit --allow-empty -m "ci: retrigger" && git push ...
```

### 4.3 触发 TestFlight

```bash
curl -X POST -H "Authorization: Bearer $TOKEN" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/2291812787-hub/watchstep/actions/workflows/447819719/dispatches" \
  -d '{"ref":"main","inputs":{"build":"106","watch_only":"true","upload":"true"}}'
```

`workflow id`: **447819719**（TestFlight）
`build workflow id`: **442886013**（build，只能 push 触发，不支持 dispatch）

### 4.4 加进内测组

```bash
# 1) 生成 ASC JWT（脚本已存在）
cd /var/minis/shared/keys/asc && python3 query_build.py list
# 2) 拿到新 build 的 id 后加入组
curl -X POST -H "Authorization: Bearer <JWT>" -H "Content-Type: application/json" \
  "https://api.appstoreconnect.apple.com/v1/betaGroups/0f098939-91ab-437f-83ae-5e9ed8988465/relationships/builds" \
  -d '{"data":[{"type":"builds","id":"<buildId>"}]}'
```

| 常量 | 值 |
|---|---|
| APP_ID | `6845323836` |
| GROUP_ID（催步 内部测试） | `0f098939-91ab-437f-83ae-5e9ed8988465` |

**注意**：反向操作（PATCH build 的 betaGroups 关系）会 409，只能从组这一端加。

---

## 五、凭据位置（敏感，移交时单独处理）

| 用途 | 路径 |
|---|---|
| GitHub PAT | `/var/minis/shared/keys/gh_token`（40 字符） |
| ASC API Key | `/var/minis/shared/keys/asc/AuthKey_9RRYYCR8HW.p8` |
| ASC Issuer | `/var/minis/shared/keys/asc/issuer.txt` |
| 签名证书 p12 | `/var/minis/shared/keys/certs/watchstep_ci_1217_pw.p12`（口令 `watchstep2026`） |
| 描述文件 | `/var/minis/shared/keys/profiles_watchstep/` 共四张 |

**描述文件名必须和 workflow 的 `--map` 对得上**：
`WatchStep AS app` / `WatchStep AS watchkitapp` / `WatchStep AS widgets` / `WatchStep AS NotificationService`

**GitHub Secrets 需要**：`CERT_P12_B64`、`CERT_P12_PASSWORD`、ASC 相关若干。

**证书须知**：Apple 只签发一次，签完必须立刻把私钥拼成 p12 存下来。
丢了就得 DELETE 证书重新签发（`DELETE /v1/certificates/<id>` 返回 204 可用）。

---

## 六、踩过的坑（血泪，务必读）

### 6.1 Xcode 26 门槛（2026-12-30 才踩到）

```
SDK version issue. This app was built with the iOS 18.5 SDK.
iOS apps must be built with the iOS 26 SDK or later,
included in Xcode 26 or later, in order to be uploaded.
```

**根因**：workflow 里从没指定过 Xcode，用的是 macos-15 runner 的默认 **16.4**。
runner 上其实装了 Xcode 26.0/26.1/26.2/26.3。

**修法**（`ci.yml` 和 `testflight.yml` 两处都已加）：

```yaml
- name: 固定 Xcode 26
  run: |
    sudo xcode-select -s /Applications/Xcode_26.2.app/Contents/Developer
    xcodebuild -version | head -2
```

**教训**：`swift test` 通过 ≠ 能上传。Apple 的 SDK 门槛只在 altool 上传那一刻检查，
编译和签名都会成功，最后一步才被拒。

### 6.2 通知扩展（NSE）无法阻止通知显示

这是一个**根本性的限制**，我在这里栽了两次：

- 只要 `didReceive` 里把内容交给 `contentHandler`，系统就会弹。
- 想「不呈现」只能靠**不交回**（让扩展超时报废），但那意味着这一条彻底丢失。
- 我试过「交给它但清空正文」，结果用户看到的是**服务器写的占位正文**
  （「本轮 150 步 · 到点提醒你起身」），比不弹更糟。

**结论**：任何「该不该弹」的判断，都必须在**服务器侧**决定，不能指望扩展拦截。

### 6.3 App Group 配置

- 主 App 和 NSE 通过 `SharedState` 共享锚点，group id = `group.top.webchangming.step`
- 四个 target 的 `.entitlements` 和四张描述文件都必须包含这个 group
- 描述文件里缺这个 group → `suite` 为 nil → 静默退回 `.standard` →
  两边的锚点永远对不上，且**不会报任何错**

### 6.4 `plans.json` 的编码

- **不能带 BOM**。PowerShell `Set-Content -Encoding UTF8` 会写 BOM → `load FAIL`
- 正确写法：
  ```powershell
  [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
  ```
- **改这个文件前必须先停服务**，否则服务会把内存里的旧值写回
- 我有一次把 `WriteAllText` 传了空字符串，**文件被写成 0 字节，计划全丢**

### 6.5 PowerShell 引号地狱

通过 shell 传 PowerShell 命令时，`$` 变量和引号会被吃掉。
**正确做法**：写成 `.ps1` 文件传上去再执行，且**脚本内容必须是纯 ASCII**
（中文注释会导致行尾解析错位，把下一行吞掉）。

### 6.6 时区

服务器日志全是 **UTC**，用户说的是本地时间（+8）。
**每次对日志都要显式 +8**，我在这上面误判过很多次。

---

## 七、现状与已知问题（**接手重点**）

### 7.1 当前线上状态

| 项 | 状态 |
|---|---|
| 手表版本 | **4.62(105)**，已进内测组，`VALID` |
| 服务器 | v35（`nudge_srv.mjs`，54514 字节，2026-12-30 09:30） |
| 编译 | 正常（Xcode 26 已固定） |
| 上传 | 正常 |

### 7.2 系统结构性问题：**锚点有三份副本**

这是所有故障的根源。同一个「这一轮从几点开始」，存在于三个地方：

1. 主 App：`AnchorStore.anchor`（App Group 里的 `ws.shared.anchor`）
2. 通知扩展：读同一份 `SharedState.anchor`，另有自己的 `Local.anchor`
3. 服务器：`plans.json` 里每个设备的 `anchor`

三方靠「手表上报」同步，任何延迟/漂移都会变成：

- 主界面显示「已坐 51 分钟」，通知说「已坐 35 分钟」（**12-30 实拍**）
- 服务器按旧锚点自顾自催，不管手表那边还剩 7 分钟（**12-30 实拍**）
- 手表走满后 11 分钟服务器才知道（**12-30 日志证实**）

**我试过的两个方向都失败了**：
- 让服务器「自己判断何时该催」→ 开环定时器，出任何意外就错位
- 让扩展「按自己的锚点决定弹不弹」→ 扩展没能力阻止通知，只能弹出模板

**这个需要从头重新设计**，不是继续打补丁能解决的。

### 7.3 我改坏的东西（重点排查）

按时间倒序，这些都是我自己引入的问题：

| 版本 | 改动 | 后果 |
|---|---|---|
| 4.62(105) | 撤 `QUERY_CAP`、`maxPlausible` 固定 600 | **未真机验证** |
| 4.61(104) | `window` 按秒解析；早到的推送改正文不拦截 | 已修 4.60 的模板问题 |
| 4.60(103) | `GATE_IN_EXTENSION`：扩展判定 `age < window` | **根本性错误**：扩展拦不住通知，弹出了服务器模板正文 |
| 4.58(101) | `anchorStale: age > window` | **废掉了「走满立刻弹」**：催命期 age 必然 > window |
| 4.57(100) | `STALE_SATISFIED_GUARD`：reset 到 `now - window` | 界面显示「已坐 30 分」假数字 |

**`Sources/WatchStepNSE/NotificationService.swift` 里现在有这五层补丁叠加**，
建议接手的人**通读整个文件**，考虑是否推倒重写这部分。

### 7.4 服务器侧我改了什么（这几处有日志支撑，相对可靠）

| 改动 | 原因 |
|---|---|
| `NO_EXPIRE`：锚点超 3 小时不再删计划 | 删计划后次日早上一条提醒都没有，且 `auto-roll` 会编假锚点 `00:00:00` |
| `PAUSE_IS_PAUSE`：暂停只能靠 `resume` 解除 | 原来靠「plan 锚点晚 > window」擅自解除，导致按了暂停还在推 |
| ticker 里 `if (p.paused) continue` | 原来 ticker 完全不检查暂停状态 |
| `NO_FAKE_ANCHOR`：删掉 `stale self-heal` 的 `newAnchor = now - w` | 服务器自己编锚点，手表端识破后整轮丢弃 |
| `NEVER_SILENT_V2`：45 分钟没上报不停推，只打 `staleAnchor` 标记 | 原来 45 分钟静默 = 一整天不催 |

### 7.5 已知未解决的问题

1. **走满后服务器要知道得慢**（实测 11 分钟）。手表发 `restart` 的时机和服务器收到的时间差太大。
2. **`stale self-heal` 已删，但 `auto-roll` 还会编锚点**（只在「计划不存在」时触发，现在不删计划了所以很少发生，但逻辑还在）。
3. **暂停与充电的语义在服务器和手表之间存在两套**，需要统一。
4. **主界面 `+51:41` 与通知的数字不一致**（4.62 试图修，未验证）。

---

## 八、日志怎么读

### 8.1 服务器 `nudge.log`（UTC）

```
2026-12-30T07:42:30.443Z TRACE 99817743 age=2523s window=1800s tickNo=42 late=3s fromRestart=0
2026-12-30T07:42:30.444Z payload ... {"title":"...","body":"..."}
2026-12-30T07:42:31.670Z push 99817743 tick=42 ok
```

- `age` = 服务器认为这一轮已经过了多久
- `fromRestart=1` 表示锚点由 restart 见证过
- `grace` / `silent` / `stale` / `anchor hold` / `anchor accept` / `PLAN_STORM` 都是锚点裁决分支

### 8.2 手表 `diag.jsonl`（**本地时间**）

| 事件 | 含义 |
|---|---|
| `LAUNCH` / `APNS_OK` | 启动与推送注册 |
| `NSE_FIRED` | 扩展被叫起，含 `steps` / `anchorAge` / `remain` |
| `NSE_RESTART` | 扩展判定走够，通知服务器 |
| `NSE_STALE_PUSH` | 新旧锚点差太大（我改过阈值，现在是 window/6） |
| `NSE_NEWER_ROUND` | 共享锚点比 payload 新 |
| `NSE_EARLY_TEXT` | 未到点，正文明改成真实数字 |
| `NSE_GATED` | 我加的门（**已废弃**，会弹模板） |
| `SATISFIED` | 主 App 判定走够，含 `effAnchor` / `steps` / `anchorAge` |
| `IMPLAUSIBLE` | 判了可疑数据 |

---

## 九、我建议的最短路径

如果只想**先把它恢复到可用**，不考虑重构：

1. **回滚到 4.56(99)**（`git checkout 0bd63b2`），那是我介入前用户一直在用的版本。
2. **只单独保留服务器侧的修**（v35 那五处有日志支撑）。
3. 这样至少能回到「走满立刻弹、不整轮静默」的基线。

如果要做对：

1. 先**决定「这一轮从几点开始」的唯一来源**。我的看法：应该是手表，
   服务器只做「到点把信号推过去，正文由扩展按手表锚点现算」。
2. 那就要接受：**服务器发送的节奏可以和手表不一致，但内容永远由手表决定**。
3. 通知无法拦截，所以「不该弹的时候」只能让正文变得无害（不是沉默，也不是模板）。

---

## 十、其他资料

- `/var/minis/shared/watchstep/BUGS-PENDING.md` — 早期待修清单（4.13 时期）
- `/var/minis/shared/watchstep/KNOWLEDGE.md` — 早期技术笔记
- `/var/minis/memory/2026-12-*.md` — 我这几天的完整排查记录（含大量日志摘录）

---

**最后一句实话**：我接手时系统是能用的（走满会弹、会催），
现在它的问题是「数字不准、节奏错位」。这些是我改判定逻辑造成的，
不是原来的代码。**回滚到 `0bd63b2` 是安全的起点。**