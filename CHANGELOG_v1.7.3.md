# StarNote v1.7.3（10707）变更记录

本版本基于已发布的 v1.7.2。版本号为 `1.7.3+10707`，提供 arm64-v8a、armeabi-v7a 与 x86_64 单 ABI 安装包。

## 播放页动态背景

- 默认开启“动态背景兼容模式”，播放页使用标准渐变和封面纹理模糊，避开旧自定义网格着色器路径，以适配更多电视图形驱动。
- 在播放设置中关闭兼容模式后，播放页切换到原项目使用的 MeshGradient 动态高级渲染和往返动画。此模式需要设备着色器支持，某些电视可能无法正常绘制。遇到异常时，重新开启兼容模式即可恢复。
- 兼容模式开关仅在启用播放页动态背景时生效。关闭动态背景时，该设置不可用。

## 停播与无缝切歌

- 为异步准备、暂停、停止及预载完成回调增加状态校验，避免旧请求在用户切歌或停止之后覆盖当前播放状态。
- 原生无缝切歌已经进入下一首后，即使用户在过渡期间关闭无缝模式，也会提交正确的当前歌曲和队列位置。
- 在停止后恢复、清空或修改队列，以及切换媒体等待元数据时，忽略已失效的迟到事件。

## TV 焦点与版本信息

- 调整方向导航的同区域查找与边界回退，改善底部播放栏和其他焦点区域间的遥控器操作。
- 应用版本为 `1.7.3+10707`。

## 验证范围

- Flutter 全量回归 305 项通过，0 跳过；播放/gapless 专项 45 项、TV 焦点专项 35 项、动态背景与色板/设置 22 项通过。
- GitHub Actions 对 arm64-v8a、armeabi-v7a 和 x86_64 均完成签名构建。发布证书 SHA-256、包名、版本、单 ABI 目录、核心库与 ELF 架构均通过严格校验。
- 播放与焦点自动化使用 Flutter 测试环境和模拟播放器。真实 mpv 音频时序、特定电视图形驱动表现和遥控器实机体验需按设备另行验收。


---

## English

This version is based on the published v1.7.2 release. The app version is `1.7.3+10707`. It provides single-ABI APKs for arm64-v8a, armeabi-v7a and x86_64.

### Playback page background

- “Dynamic background compatibility mode” is enabled by default. The playback page uses standard gradients and blurred album artwork, avoiding the former custom mesh shader path to support a wider range of TV graphics drivers.
- Turn compatibility mode off in Playback settings to use the original project’s animated MeshGradient advanced renderer and its reversing animation. This mode requires device shader support and may render incorrectly on some TVs. Turn compatibility mode back on to restore the compatible renderer.
- The compatibility switch is available only while the playback page dynamic background is enabled.

### Stop and gapless playback

- Validate asynchronous prepare, pause, stop, and preload callbacks so stale requests cannot replace playback state after a user changes or stops a track.
- When native gapless playback has already advanced to the next track, closing gapless mode during that transition still commits the correct current track and queue position.
- Ignore stale events after stop, queue clearing or edits, and track changes that are still waiting for metadata.

### TV focus and version

- Adjust directional navigation within a focus area and its boundary fallback to improve remote control movement around the bottom playback bar and other focus areas.
- The app version is `1.7.3+10707`.

### Verification scope

- All 305 Flutter tests passed with no skips. The focused playback/gapless suite passed 45 tests, TV focus passed 35 tests, and dynamic-background, palette and settings tests passed 22 tests.
- GitHub Actions built signed APKs for arm64-v8a, armeabi-v7a and x86_64. The release-certificate SHA-256, package name, version, single-ABI contents, core libraries and ELF architectures passed strict checks.
- Automated playback and focus regressions use Flutter tests and a simulated player. Real mpv audio timing, individual TV graphics drivers and physical remote-control behavior require device-specific validation.
