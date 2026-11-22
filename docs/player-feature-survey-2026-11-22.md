# 全球商用与开源播放器功能调研及 FreeFuse 补齐与排期清单（2026-11-22）

## 一、调研范围与代表产品核心特性对照

本次调研覆盖 **macOS / Windows / Linux / 移动与 TV / NAS 自带** 共 27 款主流商用与开源播放器/媒体生态：

| 阵营 | 产品 / 项目 | 平台 | 核心护城河与特色功能 |
| --- | --- | --- | --- |
| **macOS / Apple 商用** | **Infuse 8** | macOS / iOS / tvOS / visionOS | 零配置海报墙、TMDB 刮削、iCloud 同步、杜比视界 P5/P8 硬解与认证、空间音频 / E-AC-3 Atmos、按剧记忆音轨字幕 |
| | **VidHub** | macOS / iOS / tvOS / Android / 鸿蒙 | 类 Infuse 海报墙、双字幕、阿里云盘/百度/115 等国产网盘直连、极空间/绿联直连、跳过片头片尾 |
| | **SenPlayer** | macOS / iOS / tvOS | AI 超分与插帧、SDR 转 HDR、蓝光 ISO 菜单、弹幕、双字幕、飞牛/Emby/Jellyfin/115 聚合 |
| | **Movist Pro** | macOS | 无限多字幕同时显示与独立样式、Core Image 画面调色、旋转/翻转、去隔行、音视频均衡器、逐帧/截图、per-file 记忆 |
| | **Elmedia Player Pro** | macOS | 10 段音频图形均衡器、Video Tuner 实时调色、A-B 段循环、逐帧与连续截图导出、Chromecast / DLNA / AirPlay 投屏 |
| | **Fileball / Forward** | macOS / iOS / tvOS | Alist / 多协议网盘挂载、强大文件管理、轻量跨端串流 |
| **NAS / 国内跨端商用** | **网易爆米花 (Filmly)** | 全平台 | 全网盘大满贯（含独家天翼云盘）、免费无广告、多端历史同步 |
| | **极空间 / 飞牛影视** | NAS + 全客户端 | NAS 原生开箱即用、高准确率中文刮削、局域网/异构挂载与外网 P2P |
| **Windows / 硬件商用** | **PotPlayer** | Windows | 开箱全格式、A-B 循环、逐帧、实时书签、缩略图故事板、画面调色/旋转/翻转、10 段 EQ、字幕翻译、录屏 |
| | **madVR / PowerDVD** | Windows | 极限 GPU 缩放 (NGU)、高精度 HDR 色调映射与色域压缩、完整 BD-J 蓝光原盘菜单 |
| **跨平台 / 桌面开源** | **IINA** | macOS (`libmpv`) | 原生 AppKit 窗口比例锁、浮窗 OSC、半透明侧栏、触控板手势、插件体系、截图、A-B 循环、自定义 mpv 参数 |
| | **mpv + 社区生态** | 全平台 | `libplacebo` 参考级色彩/色调映射、`uosc` 现代 UI、`Anime4K` 实时着色器、`yt-dlp` + `SponsorBlock`、双字幕、`scaletempo2` 不变调 |
| | **VLC 4.0** | 全平台 | 重写时钟与输出管线、无缝音频 (Gapless)、VR 360° 头部追踪、DLNA/Chromecast 投屏 |
| | **MPC-BE / Haruna / SMPlayer** | Windows / Linux | 极致轻量启动、LAV Filters、永久断点/状态记忆、`yt-dlp` 流媒体直放 |
| **开源媒体中心与移动** | **Kodi / Nova / Jellyfin / Emby / Plex** | TV / 桌面 / 移动 | 10-foot 客厅 UI、自动刮削、服务端动态转码、Direct Play、MediaSegments 片头片尾标记 |
| | **mpvKt / KSPlayer** | Android / Apple | 现代 Compose / Swift 原生壳封装 `libmpv` / 自研 FFmpeg+VT+Metal 管线 |

---

## 二、FreeFuse 本次已补齐的 8 大功能模块

在既有自研 **FuseCore**（FFmpeg + 自管 VideoToolbox + Metal + `libdovi` + `AVSampleBufferAudioRenderer`）、Infuse 风格影库/3D Cover Flow 与 IINA 风格交互基础上，本次零外部下载补齐了以下高价值桌面/内核能力：

1. **视频实时调色（Video Equalizer）与手动旋转/翻转**（Commit `75e8fe8`）
   - 内核：`Sources/FuseCore/Render/VideoRenderer.swift` + `video.metal` 新增 `VideoEqualizer`（亮度、对比度、饱和度、伽马、色调）、`userRotation`（0°/90°/180°/270°）、`flipHorizontal`、`flipVertical`；默认 `isIdentity` 时 shader 零改动，保持原色彩精度位级一致。
   - 联动：手动 90°/270° 旋转自动更新窗口锁定比例；按片持久化至 `PlaybackMemory`。
2. **10 段音频图形均衡器（10-Band Audio EQ）+ 变速不变调开关**（Commit `75e8fe8`）
   - 内核：`Sources/FuseCore/Audio/PCMProcessor.swift` 新增 `AudioEqualizer`（31Hz–16kHz 10 频段 + 9 种音效预设：平坦/影院/人声/低音增强/高音增强/深夜/摇滚/流行/古典），经 FFmpeg `equalizer` + `alimiter` 实时处理。
   - `AudioOutput.swift` 新增 `preservePitch` 切换 `.timeDomain` / `.varispeed`。
3. **逐帧步进（Frame Step）与精准截图（Snapshot）**（Commit `75e8fe8`）
   - 内核：`FramePresenter.stepForward()` + `PlayerEngine.stepFrame(forward:)` 支持暂停单帧前进/后退（默认快捷键 `.` / `,`）。
   - `PlayerEngine.captureCurrentFrame(includeSubtitles:)` 通过 `OffscreenRenderer` 抓取带调色/旋转/主副字幕/弹幕的当前帧为桌面 PNG 或复制进剪贴板（默认快捷键 `⇧⌘S`）。
4. **双字幕同时渲染（Dual Subtitles）**（Commit `675ecf3`）
   - 内核：`SubtitleStyle.topAligned` + `AssEngine.swift` 顶部居中对齐（`ass_set_line_position(96)` + `Alignment=6`）+ `PlayerEngine.selectSecondarySubtitle(_:)`。
   - 交互：底部主字幕 + 顶部第二字幕同时显示（支持内嵌与外挂任意组合）。
5. **本地 XML 弹幕引擎（Bilibili XML → ASS 实时渲染）**（Commit `675ecf3`）
   - 内核：`Sources/FuseCore/Subtitles/DanmakuParser.swift` 解析标准 `<i><d p="...">` XML，支持滚动/顶部/底部模式、车道防碰撞排版与密度限制；`PlayerEngine` 缓存弹幕项支持实时调节透明度、字号缩放、显示区域（1/4、半屏、3/4、全屏）与滚屏时长。
   - 交互：支持拖入 `.xml`、右键菜单/字幕侧栏一键载入同名旁挂 `.xml`、快捷键 `⇧D` 显示/隐藏。
6. **A-B 段循环 + 列表循环模式（单曲/列表/随机）**（Commit `eb87354`）
   - `PlayerController` 实现三态 A-B 循环（`⇧L`）、进度条 A-B 高亮区间与起止竖标、标题栏点击取消胶囊，以及播放列表单曲循环/列表循环/随机播放开关。
7. **时间书签（Bookmarks）**（Commit `eb87354`）
   - `PlaybackMemory` 持久化每部影片的书签列表；进度条绘制金色书签刻度点；播放列表侧栏新增“书签”页签（`⌘B` 快速打点、点击跳转、支持删除）。
8. **睡眠定时（Sleep Timer）+ 窄竖屏窗口 OSC 修复**（Commit `eb87354`）
   - 支持 15/30/45/60 分钟倒计时或“本集结束后暂停”，标题栏实时显示剩余时间胶囊。
   - 修复了窄竖屏窗口（如 `300×533`）下悬浮控制条左右边缘裁切问题（`width < 420` 自动进入紧凑模式）。

### 本轮验证结果
- `swift test --filter FuseCoreTests`：**105 项测试执行，1 项预置缺失跳过，0 失败**（包含新增 `testVideoEqualizerIdentityAndAdjustmentsAndFlip`、`testFramePresenterStepForwardAdvancesOneFrame`、`testAudioEqualizerBoostsTargetBand`、`testDanmakuXMLParsingAndASSGeneration`、`testDanmakuOverlayRendersVisiblePixelsOnOffscreenFrame`、`testDualSubtitleTopAlignedVsBottomAligned`）。
- `./scripts/build_app.sh`：Debug 签名版 `FreeFuse.app` 编译成功（0 错误）。
- 窄竖屏（`300×533`）GUI 快照冒烟验证：OSC 完整居中无裁切。

---

## 三、暂未实现、留待排期决策的功能清单

以下功能因涉及 **外部资源下载 / 第三方平台私有协议或密钥 / 真机硬件 / 较大独立子系统**，本次未擅自引入，按推荐优先级列出供排期选择：

| 优先级 | 功能模块 | 代表竞品 | 缺失原因 / 前置条件 | 预估工作量 |
| --- | --- | --- | --- | --- |
| **P1** | **Anime4K / 自定义 Metal 着色器管线** | mpv / IINA | 需引入或自研 GLSL→Metal 超分/去噪/锐化着色器包 | 中（2–3 天） |
| **P1** | **Hi-Fi 音乐独占与硬件采样率自动匹配** | Audirvana / mpv | 需 `AudioObjectSetPropertyData` 切换设备标称采样率（`MusicPlayer` 适用） | 中（1–2 天） |
| **P1** | **在线弹幕自动匹配源（如弹弹 play API）** | SenPlayer / Fileball | 涉及外部网络 API 与指纹匹配策略，需用户确认数据源 | 中（2 天） |
| **P1** | **DV Target Trim (L1/L2/L8) 与多窗口 HDR10+** | mpv `libplacebo` | 需深化 `video.metal` 元数据逐窗插值与硬件 EDR 对比校色 | 中高（3–5 天） |
| **P2** | **国内网盘专连（阿里云盘 / 115 / 百度 / 夸克 / 天翼）** | VidHub / 网易爆米花 | 需各家开放平台 OAuth / 开发者密钥或授权机制 | 高（每家 2–3 天） |
| **P2** | **飞牛影视 (fnOS) / 极空间专协议直连** | SenPlayer / VidHub | 需私有 API 文档或局域网实机抓包调试 | 中（2–4 天） |
| **P2** | **iCloud / CloudKit 跨端同步** | Infuse 8 | 需 Apple 付费开发者账号开启 iCloud Entitlements | 中（2–3 天） |
| **P2** | **Chromecast / DLNA 主动投屏** | Elmedia / VLC | 需额外引入或实现 Cast V2 / UPnP AVTransport 控制端，且需真机电视测试 | 中高（3–5 天） |
| **P2** | **外链视频解析（`yt-dlp`）与 SponsorBlock 跳广告** | mpv / Haruna | 需用户批准安装/内嵌 `yt-dlp` 二进制及网络请求 | 中（2 天） |
| **P2** | **AI 智能插帧（光流补帧）** | SenPlayer | 需 Apple `Vision` / `Metal` 光流估算与高帧率帧调度，GPU 功耗高 | 高（4–6 天） |
| **P3** | **完整蓝光 BD-J 与 DVD 交互菜单** | PowerDVD / Kodi / SenPlayer | `libbluray` BD-J 依赖 JVM 运行时，DVD 需完整 VM 状态机 | 高（1–2 周） |
| **P3** | **字幕离线/AI 实时翻译与 TTS 朗读** | PotPlayer / Movist Pro | 需对接翻译模型/API 或 macOS `Translation` / `AVSpeechSynthesizer` | 中（2–3 天） |
| **P3** | **IINA 级插件脚本体系（JS / Lua）** | IINA / mpv | 需设计稳定的 JSContext / 沙盒权限与事件总线 | 高（1–2 周） |
| **P3** | **Dolby Vision P7 FEL 完整重建 / VR 360° 全景** | Infuse / VLC 4.0 | P7 FEL 需双层解码合成；VR 需球面投影与头部/陀螺仪映射 | 高（1 周+） |
