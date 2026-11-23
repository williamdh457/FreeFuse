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

### 本轮补充落地（P1–P3 补齐及第一轮 Review 闭环修复，Commit `38b01e1` / `3ad1c89` / `df87c4e` / `5f4a1d7` / `30795d4` / `14e693c` + 本次闭环修复）
9. **二次元线条增强 / 去色带 / CAS / 自定义 Metal 着色器管线**（Commit `38b01e1` / `30795d4` / `14e693c`）
   - 内核：`Sources/FuseCore/Render/Shaders/postprocess.metal`、`ShaderPipeline.swift`、`MetalContext.swift`，接入 `MetalVideoView` 后处理管线。
   - 支持二次元线条增强（快速/高画质，自研同分辨率线条强化与去振铃滤镜，可独立开关并自动从系统视频层切回 Metal）、去色带（Deband）、对比度自适应锐化（CAS，零强度严格透传、按 EDR headroom 归一化）与自定义 `.metal` 后台防抖热重载（保留上一有效管线）。
10. **MusicPlayer Hi-Fi 硬件采样率自动匹配与独占模式**（Commit `38b01e1` / `14e693c`）
    - 内核：`Sources/FuseCore/Audio/CoreAudioHardwareControl.swift`（HAL 标称采样率切换、正确校验 `kAudioDevicePropertyHogMode` toggle 语义与 owner、默认设备切换监听与安全恢复）。
    - 交互：`MusicPlayer.swift` 状态胶囊区分精确/整数倍/独占/共享输出，窗口关闭先同步停音频再恢复 HAL 设备状态（实际 DAC 独占效果仍待真实硬件验收）。
11. **杜比视界（DV L1/L2/L8 Target Trim + P7 FEL 12-bit 重建）与多窗口 HDR10+**（Commit `3ad1c89` / `14e693c`）
    - 内核：`DolbyVision.swift`、`DolbyRPUParser.swift`、`DoviELDecoder.swift`、`NativeVTDecoder.swift`、`HDR10Plus.swift`（1–3 窗口，含原生 VT 像素坐标归一化与多窗峰值/混合规则）、`video.metal`、`VideoRenderer.swift`、`PlayerEngine.swift`。
    - 支持基于 RPU L1/L2/L8 的 Target Trim 插值（含 `msWeight`/`clipTrim` 与中性透传）、按规范码值数学重建 P7 FEL `LINEAR_DZ`（严格区分 FEL 与 MEL，EL 解码从参数集推导分辨率并有界等待配对；真实 P7 FEL 片源与硬件 EDR 对比仍待实机验收）。
12. **蓝光（HDMV IGS / BD-J）与纯 Swift DVD 交互菜单引擎**（Commit `df87c4e` / `30795d4` / `14e693c`）
    - 内核：`DiscMenuEngine.swift`、`BlurayMenuSource.swift`（`libbluray` 顺序事件泵、回调生命周期屏障与 PG/IG 独立叠加层）、`DVDMenuSource.swift`（纯 Swift DVD PCI NAV 有界解析 + DVD-Video 规范 VM 状态机 + 3 纹理环形缓冲 Metal 叠加层，零外部下载），经 `DirectSequentialInput` 旁路预读避免假 EOF。
    - 交互：`PlayerController`、`PlayerInteractionView`、`AdvancedOptionsPanel` 支持鼠标悬停/点击（含旋转翻转逆变换）、键盘方向/确认/返回、光盘菜单遥控面板及节目切换管线重置（完整真实蓝光 BD-J/DVD 盘片导航仍待实机盘片验收）。
13. **IINA 级 JS 插件系统**（Commit `14e693c`）
    - 内核：`App/FreeFuse/Plugins/{PluginManifest,PluginRuntime,PluginManager}.swift`（独立串行 `jsQueue` 持有的 `JavaScriptCore` 沙盒、500 ms 超时保护与递归限制、细粒度权限审批与 SHA-256 哈希绑定、`ff.http` 仅 HTTPS 与逐跳 DNS/私网 SSRF 拦截、同卷原子替换安装）。
    - 界面：设置页“插件”面板支持明确人工授权并启用/重载/安装/打开目录/查看控制台日志，首次启动在 `~/Library/Application Support/FreeFuse/Plugins/` 生成 2 个默认停用（`defaultEnabled: false`）的示例脚本（`auto-speed-by-genre`、`chapter-skip-helper`）。
14. **国内网盘与 NAS 专协议直连**（Commit `5f4a1d7` / `14e693c`）
    - 内核：`Packages/MediaSources` 新增夸克网盘（Cookie 仅限授权官方域、跨源剥离）、天翼云盘（分片/短页分页与 `checkBatchTask` 轮询，`.cookieSession` 凭据存 Keychain）以及飞牛影视（`FnOSClient`）、极空间（`ZSpaceClient`）专连适配器（合并并发登录、`itemsPage` 完整性校验防误删、默认 HTTPS）。
    - 界面：`CloudShareForm`、`AddShareSheet`、`FilesViews`、`Components.swift` 补齐对应表单（HTTP 明文连接需显式勾选局域网开关）与图标配色（真实固件接口兼容性仍待授权真机验收）。

### 最新验证结果
- `swift test --filter FuseCoreTests`：**128 项执行，1 项预置缺失跳过（`SubtitleSyncTests.testAlignerOnRealDialogue`），0 失败**（涵盖 `ShaderAndHiFiTests` 7/7、`DolbyVisionFullTests` 8/8、`ProcessingTests` 12/12、`DiscMenuTests` 7/7、`ColorMathTests` 5/5、`StaticHDRMetadataTests` 3/3 等全部核心测试）。
- `swift test --filter BackendTests`：**22 项执行，2 项预置测试服务跳过，0 失败**。
- `(cd Packages/MediaSources && swift test)`：**7 项 XCTest + 96 项 Swift Testing 全部通过，0 失败**（包含 `CloudTests` 与 `ChinaServerTests`）。
- `./scripts/build_app.sh`：Debug 签名版 `FreeFuse.app` 编译成功（0 错误），静默无声启动冒烟通过（macOS 输出保持静音，示例插件目录成功生成）。

---

## 三、明确暂缓 / 留待后续排期的功能清单

以下功能按用户要求 **本轮暂不做** 或留待后续排期：

| 优先级 | 功能模块 | 代表竞品 | 说明 / 暂缓原因 |
| --- | --- | --- | --- |
| **暂缓** | **在线弹幕自动匹配源（如弹弹 play API）** | SenPlayer / Fileball | 用户明确不需要在线弹幕（本地 XML 弹幕引擎已保留） |
| **暂缓** | **外链视频解析（`yt-dlp`）与 SponsorBlock 跳广告** | mpv / Haruna | 用户要求本轮先不做网页/外链抓取 |
| **暂缓** | **iCloud / CloudKit 跨端同步** | Infuse 8 | 用户要求本轮先不做跨端同步（且需 Apple 付费开发者账号 Entitlements） |
| **暂缓** | **Chromecast / DLNA 主动投屏** | Elmedia / VLC | 用户要求本轮先不做投屏 |
| **暂缓** | **字幕离线/AI 实时翻译与 TTS 朗读** | PotPlayer / Movist Pro | 用户要求本轮先不做字幕翻译与 TTS |
| **远期** | **AI 智能插帧（光流补帧）** | SenPlayer | 需 Apple `Vision` / `Metal` 光流估算与高帧率帧调度，GPU 功耗高 |
| **远期** | **VR 360° 全景播放** | VLC 4.0 | 需球面投影与头部/陀螺仪映射 |
