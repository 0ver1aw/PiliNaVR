# PiliNaVR

面向 **PICO / VR 头显（眼动追踪 + 捏合）** 的 [`Starfallan/PiliNara`](https://github.com/Starfallan/PiliNara) 自动同步增强版。

采用 **Patch Queue + GitHub Actions** 架构：自动跟踪上游 Release 标签，叠加本仓库 `vr/patches/` 下的补丁，并替换为独立包名（`com.example.pilinavr`，可与原版共存）与本仓库内置更新源，定时构建签名 `arm64-v8a` Release APK。

## 设计概览

所有 VR 改动均已收拢为单个自包含补丁 [`vr/patches/0001-pilinavr-vr-all.patch`](vr/patches/0001-pilinavr-vr-all.patch)（代码即事实，此处仅述设计思路）：

- **统一 VR 设置页**：在原生「设置」中新增独立「VR 设置」入口，所有开关与尺寸参数均独立存放在设置存储的字符串键中，零侵入上游配置结构，支持一键恢复默认。
- **零占位全局悬浮层**：
  - 右侧透明边缘滚动条：不占用页面宽度、不附带额外倍速标签，拖动时向屏幕中心派发真实滚轮事件。
  - 底部居中水平返回胶囊：黑名单制，在所有可返回的二级页面显示，根标签页与软键盘弹出场景自动隐藏。
- **主题统一的凝视反馈与最小热区**：
  - 悬停反馈严格跟随应用自身的 `colorScheme.primary`，并区分深色 / 浅色模式透明度。
  - 采用内缩胶囊样式避免撑破工具栏，同时保留外扩的最小点击热区，并移除全局 `shrinkWrap` 对热区的压缩。
- **播放器与高频交互优化**：
  - 进度条加粗、滑块放大，拖动预览图居中放大并带视口双限幅。
  - 放宽播放器画质列表行高与直播间醒目留言关闭按钮热区。
  - 放大首页竖卡、横卡及动态卡片的 `⋮` 按钮（保持居中并预留防遮挡间距）。
  - 将「稍后再看」从二级菜单提至首页卡片封面右上角及视频动态底栏第 4 个同样式按钮。

## 目录说明

- `vr/patches/0001-pilinavr-vr-all.patch`：全部 VR 交互与界面补丁。
- `vr/apply_branding.py`：构建时应用独立包名、应用名及更新源地址。
- `vr/check_patches.ps1`：本地预检脚本（语法检查 + `git apply --check`）。
- `.github/workflows/pilinavr-release.yml`：上游 Release 自动检测、补丁叠加与 APK 发布工作流。

## 上游说明

本仓库基于 [`Starfallan/PiliNara`](https://github.com/Starfallan/PiliNara)（Flutter / PiliPlus 分支）构建，原始客户端代码与许可证归上游项目所有。
