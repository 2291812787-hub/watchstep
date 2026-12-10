# 接手必读（给 AI 的第一句话）

**在写任何代码、提任何方案之前，先读 `KNOWLEDGE.md`。**

这个项目（WatchStep / 催步）已经做了两个多月，踩过的坑几十个。用户的典型抱怨是：

> 边做边忘，边做边忘，踩过的坑又绕个圈再绕回去。

`KNOWLEDGE.md` 就是为了终结这件事 —— 里面是**产品红线（用户原话）**、
**已定案但没做成的架构决策**、**被否决的方向**、**技术坑清单**、**当前待修**。

## 每次开工的动作

1. `cat KNOWLEDGE.md` —— 尤其「产品红线」和「架构决策」两节。
2. `git log --oneline -15` 看最近改了什么，`KNOWLEDGE.md` 里的版本号能否对上。
3. 用户说的现象，先在 `KNOWLEDGE.md` 的「技术坑」里找有没有同款。
   有同款就说明**之前修过**，先去看当时为什么没修死，而不是重新发明。

## 每次收工的动作（不许省略）

1. 改了代码 → 在 `KNOWLEDGE.md` 更新「待修 / 已修」，写**版本号 + 提交 + 怎么验证的**。
2. 试了不行 → 写进「技术坑」，写清**为什么不行**，这样下一个人不会重试同一招。
3. 用户明确否决的方向 → 写进「被否决」，照抄他的原话。
4. `git commit` 时把 `KNOWLEDGE.md` 一起提交（它跟着代码走，不放在聊天记录里）。

## 事实

- app：催步 `top.webchangming.step`，Watch 壳 `...step.watchkitapp`，NSE `...NotificationService`
- ASC app id `6845323836`；内部测试组 `0f098939-91ab-437f-83ae-5e9ed8988465`
- 推送服务：长明这台电脑，`C:\Users\Public\nudge_srv.mjs`（18081）← `watch_api.py`（8085）
  ← `https://watch.webchangming.top/nudge`
- 发版走 TestFlight：`testflight.yml`，dispatch 时 `build=<号>, watch_only=false, upload=true`，
  传完必须 `PATCH /v1/builds/{id}` 写 `usesNonExemptEncryption:false`，再挂进内部测试组。