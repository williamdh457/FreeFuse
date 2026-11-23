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

### 本轮补充落地（P1–P3 补齐及第二轮深度安全与内核闭环修复，含阶段 1 跨模块集成）
9. **二次元线条增强 / 去色带 / 自研 CAS / 自定义 Metal 着色器管线**（Commit `38b01e1` / `30795d4` / `14e693c` + 深度闭环）
   - 内核：`Sources/FuseCore/Render/Shaders/postprocess.metal`、`ShaderPipeline.swift`、`MetalVideoView.swift`。
   - `PostUniforms` 显式传递 `(lumaScale, isLinear, gamutMode)`，按 `OutputConfig` 精准区分 `.rgba16Float` 线性 BT.709 / 线性 Display P3、`.bgra8Unorm_srgb` 与 `.bgra8Unorm` 编码域（Deband 抖动仅在编码域生效）；预绘制失败直绘原帧、`nextDrawable() == nil` 不误提交叠加版本、清除自定义着色器立即停掉 `DispatchSource` watcher 并递增 `compileGeneration` 丢弃在途编译。
   - 界面：CAS 锐化诚实标注为“自研对比度自适应锐化 (CAS)”；处于画中画 / AirPlay 系统视频输出时明确提示并禁用 Metal 后处理控件。
10. **MusicPlayer Hi-Fi 硬件采样率自动匹配与独占模式**（Commit `38b01e1` / `14e693c` + 深度闭环）
    - 内核：`Sources/FuseCore/Audio/CoreAudioHardwareControl.swift` 升级为多设备字典租约 `savedRatesByDevice` 与 `ownedHogDevices`，切换默认设备不覆盖未恢复记录，严格区分本实例租约与外部同 PID 已持有状态，读回失败（`nil`）保留租约记录不误丢弃。
    - 交互：`MusicPlayer.swift` 先经 `av_find_best_stream` 确认实际选中音轨采样率再启动输出，实时响应设置页 Hi-Fi 开关重配，状态胶囊分别展示“硬件标称采样率”与“系统音频输出路由”；已在 macOS 静音状态下完成本机 CoreAudio 只读探测断言。
    - 待实机验收：**外接 USB DAC** 的实际独占模式与硬件采样率切换仍待外接硬件实测。
11. **杜比视界（DV L1/L2/L8 Target Trim + P7 FEL 12-bit 重建）与多窗口 HDR10+**（Commit `3ad1c89` / `14e693c` + 深度闭环）
    - 内核：`DolbyVision.swift`、`DolbyRPUParser.swift`、`DoviELDecoder.swift`、`NativeVTDecoder.swift`、`HDR10Plus.swift`、`video.metal`、`VideoRenderer.swift`、`PlayerEngine.swift`。
    - HDR10+ 局部窗隔离：主窗 0 无 `tone_mapping_flag` 时保持 `hasGlobalCurve = false`（回退 BT.2390），局部窗 1/2 独立走 `ext.hdr10pWin1/2` 且不污染全局 `srcPeak`，支持旋转椭圆遮罩与 `.pixel`/`.normalized` 坐标校验。
    - DV Trim/FEL 路由与诚实状态：`DoviTrimPass` 保留 L10 `targetMinNits`/`targetPrimaries`（同峰值优先匹配色域 > L8 > 黑位），L1 黑位/均亮经 `ext.trim2` 传入 shader；`PlayerEngine` 将 `RenderSettings.requiresMetalForDolbyVision(_:)` 纳入 `_open` 与 `reconsiderVideoRoute`；`DoviELDecoder.reset()` 保留参数集防 seek 丢失；`MetalVideoView` 同步 `renderer.lastFrameFELApplied` 至引擎，`stats` 仅在真实完成 EL 上传与有效 NLQ 合成后报 `"Metal-DV-P7-FEL-reconstructed"`，否则诚实报 `"Metal-DV-P7-BL+RPU"` / `"Metal-DV-disabled"`；已在真实 DV 样片（`Test Jellyfin 1080p DV P5.mp4`、`P8.1.mp4`）上通过 RPU + 离屏像素校验与合成 P7 FEL/MEL 独立断言。
    - 待实机验收：**真实商业 P7 FEL Remux** 片源与外接 EDR 显示对比仍待实机验收。
12. **蓝光（HDMV IGS / BD-J）与纯 Swift DVD 交互菜单引擎**（Commit `df87c4e` / `30795d4` / `14e693c` + 深度闭环）
    - 内核：`DiscMenuEngine.swift`、`DVDMenuSource.swift`、`BlurayMenuSource.swift`、`Demuxer.swift`、`PlayerEngine.swift`、`PlaybackSession.swift`。
    - DVD 真 IFO 解析与节目换代重建：`DVDIFOParser` 解析 `VIDEO_TS.IFO`（`TT_SRPT`）与 `VTS_xx_0.IFO`（`VTS_PTT_SRPT`/`VTS_PGCI`），按 PGC cell 扇区切片播放并精确对齐 `libdvdnav` 全部指令与比较位字段；`PlayerEngine.handleDiscProgramChange` 在 `.programChanged`/`.jumpTitle` 时停止旧 `Demuxer`/解码器、保留 `menu` 并调用 `prepareForProgramSwitch()`，以新 `Demuxer`（新 AVIO/流表/队列）与新解码器执行真实节目换代重建；已在 `ffmpeg` 合成的真实多标题 DVD（含 980 字节 PCI NAV 包、`VIDEO_TS.IFO`/`VTS_01_0.IFO`、`VTS_01_1.VOB`）上端到端验证菜单绘制 → `JumpTT 1/2` → 换代重建并解出 720×480 与 352×240 视频帧。
    - 蓝光与叠加同步：`BlurayMenuSource` 接入 `CancellationToken`、移除假 EOF 计数、全 `libbluray` 调用串行至 `bdQueue`、维护按 PTS 排序的 BG/PG/IG 叠加层；`DiscMenuOverlay` 3 槽纹理环绑定 `MTLCommandBuffer.addCompletedHandler` 同步释放；`PlayerController` 将 `userRotation`/`flipHorizontal`/`flipVertical` 同步至 `discMenu?.overlay.transform`，与 `PlayerInteractionView.normalizedVideoPoint` 使用统一几何映射。
    - 待实机验收：**真实 BD-J 实体盘**（含 JVM/Xlet 复杂交互）仍待实机盘片验收。
13. **IINA 级 JS 插件系统（方案 A：独立可强杀 Helper 进程 + DNS-Pinned HTTPS）**（Commit `14e693c` + 方案 A 闭环）
    - 内核：`App/FreeFusePluginHost/{main.swift,PinnedHTTPSClient.swift,IPCProtocol.swift}`、`App/FreeFuse/Plugins/{PluginManifest,PluginRuntime,PluginManager}.swift`、`App/project.yml`。
    - 独立进程沙盒：每个启用插件运行在独立 `FreeFusePluginHost` 子进程（设 `setrlimit` 内存/文件/FD 上限，嵌入并签名于 `FreeFuse.app/Contents/MacOS/FreeFusePluginHost`）；宿主一次性读取并校验入口脚本字节（`O_NOFOLLOW` + `<=512 KiB` + SHA-256）通过 stdin 直传，彻底消除 TOCTOU；超时（`>500 ms`）或高频异步事件回路直接 `SIGTERM` + 50 ms 后 `SIGKILL` 强杀。
    - 网络与会话隔离：`PinnedHTTPSClient` 预留并发槽（`<=4`）后 `getaddrinfo` 全量校验并拒绝私网/回环/链路本地/ULA/CGNAT/组播及 IPv4-mapped IPv6（`::ffff:0:0/96`），经 `NWConnection` 直连数值 IP 并绑定 TLS SNI + `SecPolicyCreateSSL(true, originalHost)` + `Host:` 头，逐跳拦截重定向（`<=3` 跳、禁 HTTP 降级）与 `>1 MiB` 流式截断；拆出独立 `"screenshot"` 权限；`PlayerController` 按稳定窗口/会话身份向 `PluginManager` 注册与透传事件/菜单触发，杜绝多窗口串台；`installPlugin` 先完成落盘原子提交再切换内存与授权状态。
14. **国内网盘与 NAS 专协议直连（安全加固 + 增量防误删）**（Commit `5f4a1d7` / `14e693c` + 深度闭环）
    - 内核：`Sources/FuseCore/Input/HTTPSource.swift`、`Packages/MediaSources`（`ChinaProviders.swift`、`FnOSClient.swift`、`ZSpaceClient.swift`、`KeychainStore.swift`、`SourceRegistry.swift`）、`Sources/FreeFuseBackend/ServerIndex.swift`。
    - 播放 `RangeTransport` 禁止 HTTPS→HTTP 降级并按完整 `(scheme, host, port)` 跨源剥离 `Authorization`/`Cookie`；夸克下载域收紧至精确官方下载子域白名单；NAS 会话绑定 `origin`/`username`/`configRevision` 并通过 `setSessionIfCurrent` 防过期客户端覆盖，明文 HTTP 严格限定显式授权的局域网/回环地址。
    - 绝对防误删：`ServerItemPage.authoritativeComplete` 拒绝在缺少 `total`/`has_more` 时凭短页推定全量完成，固定 `page += 1` 翻页且遇坏行抛 `decoding`；`ServerIndex` 仅在全量权威完整且无重复页时才执行 `isMissing` 与删除（已通过真实 GRDB 数据库端到端回归测试）。
    - 待实机验收：**真实飞牛（fnOS）/ 极空间固件** 实机协议与版本差异仍待授权真机验收。

### 仍待外接硬件 / 实体环境实测的 4 项
1. **外接 USB DAC**：真实硬件独占模式（Hog Mode）与无重采样标称采样率切换。
2. **真实飞牛 / 极空间固件**：真实 NAS 设备固件接口、分页字段与鉴权续期兼容性。
3. **真实 BD-J 实体盘**：商业蓝光原盘（含 BD-J JVM / 复杂 HDMV 菜单与多角度）实盘导航。
4. **真实商业 P7 FEL Remux**：真实杜比视界 Profile 7 FEL 双层片源解码与外接 EDR 显示器实测对比。

### 最新验证结果
- `swift test --filter FuseCoreTests`：**146 项执行，1 项预置缺失跳过（`SubtitleSyncTests.testAlignerOnRealDialogue`），0 失败**（含 `PluginSandboxTests` 4/4、`ShaderAndHiFiTests` 12/12、`DolbyVisionFullTests` 13/13、`DiscMenuTests` 11/11、`ProcessingTests`、`ColorMathTests`、`StaticHDRMetadataTests` 等全量通过）。
- `swift test --filter BackendTests`：**24 项执行，2 项预置测试服务跳过，0 失败**（含 `HTTPSource` 降级/跨源剥离与真实 GRDB NAS 防误删端到端回归）。
- `(cd Packages/MediaSources && swift test)`：**7 项 XCTest + 101 项 Swift Testing 全部通过，0 失败**（含 `CloudTests` 与 `ChinaServerTests`）。
- `./scripts/build_app.sh`：Debug 签名版 `FreeFuse.app`（含嵌入签名的 `FreeFusePluginHost`）编译通过（0 错误）。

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
