# PiliNaVR Patches

将需要叠加到上游 `Starfallan/PiliNara` Release 源码上的 `.patch` 或 `.diff` 文件放在本目录下（按文件名字典序依次执行 `git apply`）。

- 目录为空时：自动打包纯原版换皮（`com.example.pilinavr` / `PiliNaVR`）。
- 某个补丁与新版上游冲突时：GitHub Actions 会自动停止构建并在仓库开 Issue 提醒，不会发出半成品包。

后续如果要加“眼动友好大号返回按钮”或其它 VR 补丁，直接生成 `.patch` 丢进来即可。
