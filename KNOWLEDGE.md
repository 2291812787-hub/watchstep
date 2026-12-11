# WatchStep 踩坑账本（KNOWLEDGE.md）

**这份文件是给"下一个接手的 AI/人"的。** 每修一个坑、每否决一个方向，都要在这里留一行。
不写这里的后果是：同一个坑绕一圈再踩一遍，用户每次都要重新解释一遍他的需求。

规则：
1. **先读这份再看代码。** 里面每一条都是花钱花时间换来的。
2. 修完一个坑，把那条从「待修」移到「已修」，写明版本号和提交、验证方式。
3. 否决过的方向不许再提，除非用户主动要求重新评估。
4. 用户的原话尽量照抄 —— 他的表达比我们的技术转述准确。

---

## 产品红线（用户原话，优先级高于一切技术方案）

**步数一定要写。**
> 步数是一定要写的，写步数还差多少，这是一个非常关键的点。只有这个东西才会催着你马上走起来。

→ 任何"把步数拿掉 / 换成模糊文案 / 只写已坐 N 分钟"的优化都算跑偏，不要再提。

**重复的容忍度**
> 重复的通知不要太多，有一个向下减少的趋势就挺好的。

**充电 = 暂停**
> 充电其实很简单，你只要识别到在充电了，就直接在系统里给它按暂停不就好了。

**发版一律走 TestFlight**（2026-12-10）
> 插到电脑上，你推测试版不就好了？

→ 不要默认走侧载/插线。侧载只作为兜底。

---

## 架构决策：谁负责什么（2026-12-10 用户定案）

> 启动靠手表，提醒的步数全部靠服务器端，结束也靠手表

| 环节 | 负责方 | 说明 |
|---|---|---|
| 启动一轮 | 手表 | 锚点写在手表本地，第 0 秒开始计时 |
| 每条提醒（步数） | **服务器（唯一投递者）** | 扩展在投递那一刻现查 CMPedometer，正文是真实数字 |
| 结束一轮（走够） | 手表 | 判定后立刻发结束通知 + 通知服务器开下一轮 |

**这条决策的由来**：本地排程的正文在排进系统那一刻就冻死了，表睡着时没人能改 ——
这就是"还差 140 步"重复一整轮、以及步数不准的根。服务器的价值在于**扩展是被 APNs
叫醒的，它能在弹出前一刻现查真实步数**。所以服务器必须在。

### ⚠️ 但"本地零排程"曾经把提醒搞哑过（4.28）

用户原话：
> 你本地零排之前出过的呀，结果到点了都不会启动。

4.28 把 `remoteNudgeOnly = true`，本地一条都不排，只等服务器推。结果是一条都不响。
**根因（当时认定）**：APNs 推送到不了，而本地没有任何兜底 —— 不是"预测不准"，
是"没有任何东西在投递"。所以用户后来反复强调"掉了得知道"。

**因此这条决策必须带着一个条件**：
> 本地零排程 = 服务器**确定活着**时才允许。判定标准必须是**真实的推送回执**
> （扩展每次投递写入 `ws.lastPushAt`），而不是 `serverOK`（那只说明 POST 出得去）。

---

## 被否决/关闭的方向（不要再提）

- **备路（电脑连手机）**：卧室 WiFi 独立网段隔离，两方向都不通。用户明确不改卧室路由器。已关闭。
- **Termux 外部守护**：网络命名空间隔离，看不见沙盒 127.0.0.1。方案地基不成立。
- **定时自愈任务**：用户明确否决（自愈把沙盒搞挂过几次）。要自愈用系统里现成的守护循环。
- **`WKRunsIndependentlyOfCompanionApp=true`**：实测无效，不改变通知转发路径。
- **`ITSWatchOnlyContainer` 侧载**：装不上（`WatchOnlyAppContainerNotInstallable`），纯手表形态只有 TestFlight/App Store。

---

## 踩过的技术坑（按时间倒序）

### 2026-12-10 · NSE 的埋点一直打在空气里
`NSE_DROP` / `NSE_RESTART` 从 8 月起就 POST 到 `/diag`，但 **`/diag` 只有 POST 没有 GET**，
所以"为什么还双响"永远查不到证据。
→ 已补：`nudge_srv.mjs` 内存环形缓冲 200 条（备份 `.bak_diag1210`），
`watch_api.py` 的 GET `/diag?k=TOKEN` 转发到 18081（备份 `.bak_diag1210`）。
**路由必须插在 `/health` 的 if 之外** —— 第一次插进大括号里，永远进不去。

### 2026-12-10 · 线上服务的真实结构（之前记错过两次）
`watch.webchangming.top/nudge` **不是**直连 node，是长明上 `watch_api.py`（8085）
转发到 `127.0.0.1:18081` 的 `nudge_srv.mjs`（只监听本机）。
服务在**长明**这个设备上，不是 LMX-20250424UUL。程序 `C:\Users\Public\nudge_srv.mjs`，
计划任务 `\watch-nudge` 跑 `nudge_run.bat`（`:loop` 永续，RestartCount 999）。
重启：`schtasks /End /TN "\watch-nudge"` → `schtasks /Run /TN "\watch-nudge"`。
watch_api 的重启是 `\watch-steps-api`。

### 2026-12-10 · Swift 编译两个固定错误
- 带参数的声明不能写成 `var name(param:) -> T`，必须是 `func`。
- 实例方法里引用静态量必须写 `Self.xxx`，裸写报 "static member cannot be used on instance"。
- 本地没有 swiftc，只能靠 CI；推之前 `git fetch && git rebase origin/main`。

### 2026-12-10 · 沙盒 DNS 一天被运营商 IPv6 顶掉多次
每次 git push / curl 卡住都先看 `/etc/resolv.conf`，改回 `223.5.5.5 / 119.29.29.29`。

### 2026-12-10 · TestFlight 上传"成功"但看不到
`altool` 报 `UPLOAD SUCCEEDED` 之后 ASC 还卡 `MISSING_EXPORT_COMPLIANCE`
（出口合规是 **app 级**的，新构建不继承），必须每次 `PATCH /v1/builds/{id}` 写
`usesNonExemptEncryption:false`。处理要几分钟才在列表里出现。
ASC 的 build id = altool 打的 Delivery UUID。

### 2026-12-10 · `git clone ci-build` 走 HTTPS 会超时
用 `GIT_SSH_COMMAND='ssh -i ~/.ssh/watchstep_deploy'` 走 SSH。

### 2026-12-09 · `nanomuse-pc put` 目标已存在时报 exit 3
`--force` 无效，必须先 `del /Q`。远端路径用单引号包住，双引号会被本地 sh 吃掉反斜杠。

### 2026-12-08 · 服务端 `restart` 用的是收到请求的时刻
`nudge_srv.mjs` 里 `base.anchor = Math.floor(Date.now()/1000)` —— 手表走够那一刻到
请求到达之间差几秒到几十秒，新网格开始的位置是错的。**应该用手表传上来的 anchor。**

### 2026-12-08 · 桌面上两个同名行为不同
- `CMMotionActivityManager` **没有** `requestAuthorization`：权限在第一次真正查询时弹窗。
- `HealthKit` 是另一套权限，界面读它所以显示正常、通知读 CMPedometer 所以恒 0。
  这就是"界面有步数、通知 0/150"的根（CMError 105）。

---

# 待办（截至 2026-12-11 早）

## BUG-A 同一时刻两个投递者 — 4.38~4.40 反复没修好

**证据链（`watchsteps\diag.jsonl`）**：
```
08:33:07 NSE_DROP n=2 far=2     ← 推送到达时表上还挂着 2 条本地通知
08:33:07 NSE_FIRED steps=0 remain=150 anchorAge=1985
23:17:35 NSE_RESTART status=200
```

**已确认真根因**：`pushAlive` 曾依赖扩展写的 `ws.lastPushAt`，但**扩展与主 App
没有共享 UserDefaults**（无 App Group）→ 主 App 读不到 → 永远走本地兜底。
4.40 改成用 `lastPlanAt`（plan POST 拿到 2xx）。

**4.41 再补**：
- 每轮 tick 在 switch **之前**统一 `sync()` 上报锚点（以前只有 `.nudge` 分支 plan）。
- POST 失败**排队**（`ws.pendingPlan`），下次 tick 补发（用户发现：手表断网时
  根本没有上报通道，走够那次 plan 直接丢了，服务器永远不知道新一轮开始）。
- 扩展锚点改为**以 payload 为准**，不再 `max(payload, 自己记的)` ——
  那会造出两条时间轴（数字对、节奏错）。

## BUG-B「没启动新一轮就已经走满一轮」— 服务端

**现象**：服务器按旧锚点一直推，`tick=66`、`69` 都在推。
**我犯过的错**：加过 `ROLL_V1` 让服务端**自己编锚点往前滚** —— 错的，日志
`roll -> 01:00:00` 就是它。服务器不知道手表何时开新一轮，编出来的锚点只会继续拿假时间催。
**已改（STALE_V1）**：
- 撤掉 roll。
- 锚点超出 `anchor + window + tick` 还没新上报 → **停推**（`nextIn≈86400`），日志写 `stale`。
- `plan` 的 `nextAt = anchor + window`（窗口期绝不推；原来用 `anchor + tick`，3 分钟就催）。
- `restart` 的 `nextAt` 同样按窗口。
**已验证**：新锚点 → `nextIn=1797`；50 分钟前的锚点 → `nextIn=86371`、`sent=0`。

## BUG-C 小组件（4.39 已改，待验证）
- 计时恒为 0 的根因：`Text(deadline, style: .timer)` 是**从 deadline 起算的秒表**。
  改成：窗口内「剩 N 分」靠时间线每分钟推进；逾期用 `Text(anchor, style: .timer)` 正计时。
- 点进主界面退出不刷新：`reloadTimelines` 被 180 秒节流挡住 → 前台一律立即刷新。

## 事实澄清（别再弄错）
- **服务器不算步数**。它推下去的正文永远是占位话（`本轮还没走够 150 步`）。
  真实数字是**手表上的通知扩展**在弹出那一刻查 CMPedometer 算的。
  服务器只负责「什么时候推」。
- 手表断网时，`plan` / `restart` / 步数上报**全部静默失败**，4.41 之前没有补发。