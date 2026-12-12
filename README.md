# 打坐（Meditation）

iOS + watchOS。只读 Apple Watch 真正算出来的数（安静心率、SDNN），不做硬凑的 LF/HF / RMSSD。

构建在 watchstep 仓库的 `meditation.yml` / `meditation-tf.yml` 两个工作流里跑（`meditation-build` 分支取源码）：
这是同一账号下私有仓库的 Actions 启动异常，先挪到能跑的地方。

看 STATUS.md。

## 编译自检的坑（2026-12-12）

- 沙盒里没有 swiftc / xcodebuild，Swift 能不能编译只有 runner 说了算。
- **runner 的日志用 API 拿不到**（`actions/jobs/{id}/logs` 返回 BlobNotFound），所以工作流里
  必须把错误行写进 `meditation-report` 分支 —— 本仓库 `git show origin/meditation-report:report.txt`。
- 报告里 grep 出来的错误行就是全部线索；`错误` 那一节为空才是真的没编译。

