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

### 本轮补充落地（P1–P3 补齐及第三、四轮安全/内核收尾集成）
9. **二次元线条增强 / 去色带 / 自研 CAS / 自定义 Metal 着色器管线**（Commit `38b01e1` / `30795d4` / `14e693c` + 第三/四轮收尾）
   - 内核：`Sources/FuseCore/Render/Shaders/postprocess.metal`、`ShaderPipeline.swift`、`VideoRenderer.swift`、`VideoEnhancer.swift`、`MetalVideoView.swift`。
   - `PostUniforms` 显式传递 `(lumaScale, isLinear, gamutMode)`，按 `OutputConfig` 区分 `.rgba16Float`（线性 BT.709 / 线性 Display P3 / BT.2020）、`.bgra8Unorm_srgb` 与 `.bgra8Unorm` 编码域（含 BT.2020 `luma2020` 权重与编码域 Deband 抖动）；`VideoRenderer.encodeStatus` 与 `VideoEnhancer.drawTexture` 均返回明确绘制成功标志（预绘制或超分叠加失败自动回退直绘原帧）；`nextDrawable() == nil` 不误提交叠加版本；清除自定义着色器立即停掉 `DispatchSource` watcher 并递增 `compileGeneration` 丢弃在途编译。
   - 界面：CAS 锐化标注为“自研对比度自适应锐化 (CAS)”；画中画 / AirPlay 外部输出（`usesExternalVideoOutput`）下同步禁用 MetalFX 超分、环境光、二次元增强、去色带、CAS 与自定义着色器控件；`PlayerController` 将 `upscale != .off || ambient != .off || postProcess.isActive` 统一通知 `engine?.setPostProcessActive(...)`，本地 `AVSampleBufferDisplayLayer` 系统视频层直出时提示“当前由系统视频层直出；开启以下选项将自动切回 Metal 管线”，开启后经 `reconsiderVideoRoute()` 自动切回 Metal。
10. **MusicPlayer Hi-Fi 硬件采样率自动匹配与独占模式**（Commit `38b01e1` / `14e693c` + 第三/四轮收尾）
    - 内核：`Sources/FuseCore/Audio/CoreAudioHardwareControl.swift` 维护多设备租约字典 `savedRatesByDevice` 与 `ownedHogDevices`，切换默认设备不覆盖未恢复记录，区分本实例租约与外部同 PID 已持有状态；Hog 获取或释放读回失败（`nil`）均保守保留租约以便关闭时尝试恢复。
    - 交互：`LocalPlaybackSession.start(..., beforePlay:)` 在 `engine.open`（`autoplay = false`）完成实际流选择后、调用 `engine.play()` 启动播放时钟（clock）前同步执行回调，`MusicPlayer.swift` 基于实际选中的 `engine.tracks.audio` 采样率在启动播放时钟前完成 HAL 匹配（不含 `open` 阶段的解码预缓冲），并实时响应设置页 Hi-Fi 开关重配；状态胶囊分别展示“硬件标称采样率”与“系统音频输出路由”；测试仅覆盖本机 macOS CoreAudio 只读探测与模拟 HAL 租约生命周期。
    - 待实机验收：**外接 USB DAC** 的真实独占模式（Hog Mode）与无重采样标称采样率切换仍待外接硬件实测。
11. **杜比视界（DV L1/L2/L8 Target Trim + P7 FEL 双层合成路径）与多窗口 HDR10+**（Commit `3ad1c89` / `14e693c` + 第三/四轮收尾）
    - 内核：`DolbyVision.swift`、`DolbyRPUParser.swift`、`DoviELDecoder.swift`、`NativeVTDecoder.swift`、`HDR10Plus.swift`、`video.metal`、`VideoRenderer.swift`、`MetalVideoView.swift`、`PlayerEngine.swift`。
    - HDR10+ 局部窗隔离与非方形帧几何：主窗 0 无 `tone_mapping_flag` 时保持 `hasGlobalCurve = false`（回退 BT.2390），局部窗 1/2 独立走 `ext.hdr10pWin1/2` 且不污染全局 `srcPeak`；`window_blend` 在各向同性坐标空间按帧宽高比计算旋转椭圆遮罩与重叠模式，已通过 160×90 16:9 旋转椭圆与双窗重叠像素隔离测试。
    - DV Trim/FEL 路由与主画面 GPU 代次状态：`DoviTrimPass` 保留 L10 `targetMinNits`/`targetPrimaries`，L1 黑位/均亮经 `ext.trim2` 传入 shader；`PlayerEngine` 将 `RenderSettings.requiresMetalForDolbyVision(_:)` 纳入 `_open` 与 `reconsiderVideoRoute`，并维护线程安全的 `renderEpoch`（在 `_open`/`_close`/`seek`/`rebuildForDiscProgramSwitch` 递增）；`DoviELDecoder.reset()` 保留参数集；`MetalVideoView.step`/`draw` 在调用 `engine.presenter.frame(...)` 之前捕获 `epochBefore = engine.renderEpoch`，并在编码及归因主画面 `mainFELApplied` 前再次校验 `engine.renderEpoch == epochBefore`，在 `MTLCommandBuffer.addCompletedHandler`（`.completed`）按 `forEpoch:` 回写引擎，避免跨代次帧或晚到 GPU 回调污染新代次。
    - 测试范围与边界：已在既有 DV 样片（`Test Jellyfin 1080p DV P5.mp4`、`P8.1.mp4`）上通过 RPU + 离屏像素校验，并完成**合成 FEL/MEL 参考数值对照**断言（不构成 Dolby 官方认证或完整 12-bit 输出认证）。
    - 待实机验收：**真实商业 P7 FEL Remux** 片源与外接 EDR 显示对比仍待实机验收。
12. **蓝光（HDMV IGS / BD-J）与纯 Swift DVD 交互菜单引擎**（Commit `df87c4e` / `30795d4` / `14e693c` + 第三/四轮收尾）
    - 内核：`DiscMenuEngine.swift`、`DVDMenuSource.swift`、`BlurayMenuSource.swift`、`Demuxer.swift`、`PlayerEngine.swift`、`PlaybackSession.swift`。
    - **合成多标题 DVD 的 IFO 选片与解封装**：`DVDIFOParser` 解析 `VIDEO_TS.IFO`（`TT_SRPT`、`VMGM_PGCI_UT`）与 `VTS_xx_0.IFO`（`VTS_PTT_SRPT`/`VTS_PGCI`/`VTSM_PGCI_UT`），支持 VMGM/VTSM/FirstPlay/Title 域分离与 `menuID` 对应菜单 PGC 路由；`DVDMenuSource` 显式基于 `currentDomain`（而非 `inMenu`）查询命令表（修复无按钮初始菜单 PGC 误查 Title 域），在 PGC EOF 且存在 `postCommands` 时仅返回干净 EOF 并置 `pendingPostCommands`（不在预读阶段提前触发 `onProgramChange`），由 `PlayerEngine` 在实际播放结束调用 `discMenu.onPlaybackEnded()` 时再执行 `executePostCommands`，避免截断尾帧；同时将触发切换（暂存 `pendingProgramTarget` 并发出带 `generation` 的 `onProgramChange`）与实际切换（`prepareForProgramSwitch()`）解耦；`PlayerEngine` 在 `_open` 与 `rebuildForDiscProgramSwitch` 的 `onProgramChange` 回调中严格校验 `self.discMenu === menu` 与 `generation`，**先停止并释放旧 `Demuxer`** 再调用 `prepareForProgramSwitch()` 与重建新 `Demuxer`；首次 `_open` 或换代重建探测失败均自动关闭交互菜单并回退常规 `DVDSource`/`BluraySource` 正片播放。
    - 蓝光事件泵与叠加保护：`BlurayMenuSource` 非菜单态 `BD_EVENT_NONE` 不再锁死 FFmpeg EOF，`BD_EVENT_ERROR` 返回 `EIO`，连续节目事件合并为单次带 `generation` 交接；限定条件下的前缀交接：当且仅当当前节目已交付字节且 libbluray 先发出切节目事件再交付新节目首包时，将新节目首包暂存 `pendingProgramPrefix` 并向旧 `Demuxer` 返回干净 EOF，由新 `Demuxer` 优先吐出（已提前被 FFmpeg 读走的旧字节无法倒推）；`PlayerEngine._open` 在绑定 `onProgramChange` 后立即检查 `menu.hasPendingProgramSwitch` 消费初始探测期间的切流，并对 `generation > lastDiscProgramGeneration` 的 `.selectAudio`/`.selectSubtitle` 暂存 `pendingDiscTrackSelection` 待新 `Demuxer` 流表就绪后应用；`Demuxer` 增加 `interactiveProbeTimeout`（默认 8s），并以同一把 `lock` 保护 `probeFinished`、watchdog 取消与 `pb.error`/`pb.eof_reached` 复位；`DiscMenuOverlay` 3 槽纹理环在饱和超时时跳过覆写且不推进 `lastPresentedVersion`，由 `MetalVideoView` 下一帧自动重试，BG 平面合成于 PG/IG 之下；`PlayerController` 将旋转/翻转同步至 `discMenu?.overlay.transform`。
    - 测试范围与边界：已在 `ffmpeg` 合成的多标题 DVD 上通过 `PlayerEngine.open` → `JumpTT 1` → 自动换代 Title 1（720×480 解码出帧）→ 过期 generation 忽略 → 返菜单 `JumpTT 2`（352×240 解码出帧）以及交互菜单探测失败自动回退常规正片端到端测试；蓝光事件泵与前缀保留通过 `DirectSequentialInput` + 模拟 `BlurayReadBackend` 覆盖。
    - 待实机验收：**真实 BD-J 实体盘**（含 JVM/Xlet 复杂交互）与商业多角度加密/复杂 DVD 光盘仍待实机盘片验收。
13. **JS 插件系统（独立可终止进程 + 播放代次隔离 + DNS-Pinned HTTPS）**（Commit `14e693c` + 第三/四轮收尾）
    - 内核：`App/FreeFusePluginHost/{main.swift,PinnedHTTPSClient.swift,IPCProtocol.swift}`、`App/FreeFuse/Plugins/{PluginManifest,PluginRuntime,PluginManager}.swift`、`App/FreeFuse/Player/PlayerController.swift`、`App/project.yml`。
    - **独立可终止进程**与资源保护：每个启用插件运行在独立 `FreeFusePluginHost` 子进程（经 `getrlimit` 钳位设置 `RLIMIT_FSIZE`/`RLIMIT_CORE`/`RLIMIT_NOFILE`/`RLIMIT_CPU`，`RLIMIT_FSIZE`/`RLIMIT_NOFILE` 设置失败直接报错退出，嵌入并签名于 `FreeFuse.app/Contents/MacOS/FreeFusePluginHost`）；宿主一次性 `O_NOFOLLOW` 校验读取入口脚本（`<=512 KiB` + SHA-256）经 stdin 直传；强杀延迟分支在 `PluginProcessExitFlag` 锁保护下联合检查 `!hasExited && proc.isRunning` 与 `waitpid(..., WNOHANG) == 0` 再发 `SIGKILL`，降低延迟窗口竞态风险（仍受 POSIX PID 复用语义限制）；Helper 发送端经 `PluginIPCTokenBucket` 对 `.control`/`.log`/`.setPreference`/`.menuUpdated` 限流并合并短时菜单更新；宿主侧 `PluginControlLoopBreaker` 对 3 秒滑动窗口内高频跨事件播放控制自动熔断停用，日志上报经 `instanceID` 隔离。
    - 会话与播放代次隔离：`PlayerController` 维护稳定 `sessionID` 与每次 `load(...)` 换片轮换的 `playbackEpoch`，经 `PluginManager.registerSession` / `updatePlaybackEpoch` / `unregisterSession` 同步；`tick()` 与 `afterStart()` 在 `await` 前捕获 `(playbackEpoch, openToken)` 并在恢复后校验再经 `PluginManager.emit(..., expectedEpoch:)` 生产事件；Helper 回调/定时器/HTTP 回调捕获并回传 `(sessionID, playbackEpoch)`，宿主侧 `PluginPlaybackSessionGate` 拒绝旧影片延迟回调与已关闭会话命令。
    - 网络隔离：`PinnedHTTPSClient` 使用独立 `dnsSemaphore`（`<=4`，仅在 `getaddrinfo` 块真正退出时释放），拒绝私网/回环/链路本地/ULA/CGNAT/组播及 IPv4-mapped IPv6，直连数值 IP 并绑定 TLS SNI + `SecPolicyCreateSSL(true, originalHost)` + `Host:` 头，逐跳拦截重定向（`<=3` 跳、禁 HTTP 降级）与 `>1 MiB` 流式截断；拆出独立 `"screenshot"` 权限。
14. **国内网盘与 NAS 专协议直连（安全加固 + 带条件的顶层与子列表清理保护）**（Commit `5f4a1d7` / `14e693c` + 第三/四轮收尾）
    - 内核：`Sources/FuseCore/Input/HTTPSource.swift`、`Packages/MediaSources`（`ChinaProviders.swift`、`CloudCore.swift`、`ServerLibrary.swift`、`FnOSClient.swift`、`ZSpaceClient.swift`、`KeychainStore.swift`、`SourceRegistry.swift`）、`Sources/FreeFuseBackend/ServerIndex.swift`。
    - 传输与凭据边界：播放 `RangeTransport` 禁止 HTTPS→HTTP 降级并按完整 `(scheme, host, port)` 跨源剥离 `Authorization`/`Cookie`；夸克下载校验 `QuarkAPI.isAuthorizedDownloadOrigin` 要求精确 HTTPS + 默认 443 端口 + 无 userinfo + 无首尾点/空白字符的官方下载白名单 host，并通过 `minimalDownloadCookie(from:)` 仅附带白名单认证键；NAS 会话绑定 `origin`/`username`/`configRevision`，`SourceRegistry.remove` 严格先写入递增 `configRevision` 墓碑再删凭据最后提交内存与磁盘，换绑 `origin`/`username` 且未给新密码时自动清除旧密码；明文 HTTP 仅限显式授权局域网/回环地址；错误消息经脱敏规则过滤凭据与 token 字段。
    - **带条件的顶层、子列表与版本清理保护**：`ServerItemPage.authoritativeComplete`、`ServerSublistResult.authoritativeComplete` 与 `ServerItem.versionsAuthoritative` 按唯一 ID 去重计数核验 `total`/`count` 与 `has_more`（`CloudJSON` 显式拒绝 `CFBoolean` 与截断小数，天翼按 `(isFolder, id)` 跨页去重）；`ServerIndex` 仅在顶层、全部展开子列表与版本列表均权威完整且无重复页时才允许标记 `isMissing` 或清理旧记录，否则仅做增量合并（已通过真实 GRDB 顶层短页、截断子列表与截断电影版本端到端回归测试）。
    - 待实机验收：**真实飞牛（fnOS）/ 极空间固件** 实机协议、分页字段与鉴权续期兼容性仍待授权真机验收（Round 5 按分工明确跳过飞牛 `FnOSClient.swift` 修改，保留现有实现）。

### 仍待外接硬件 / 实体环境实测的 4 项
1. **外接 USB DAC**：真实硬件独占模式（Hog Mode）与无重采样标称采样率切换。
2. **真实飞牛 / 极空间固件**：真实 NAS 设备固件接口、分页字段与鉴权续期兼容性。
3. **真实 BD-J 实体盘**：商业蓝光原盘（含 BD-J JVM / 复杂 HDMV 菜单与多角度）实盘导航。
4. **真实商业 P7 FEL Remux**：真实杜比视界 Profile 7 FEL 双层片源解码与外接 EDR 显示器实测对比。

### 最新验证结果与构建环境说明
- `swift test --filter FuseCoreTests`：**167 项执行，1 项本地预置缺失跳过（`SubtitleSyncTests.testAlignerOnRealDialogue`），0 失败**（含 `DiscMenuTests` 20/20、`PluginSandboxTests` 12/12、`ShaderAndHiFiTests` 15/15、`DolbyVisionFullTests` 14/14、`ProcessingTests` 12/12 等；其中蓝光事件泵、Hi-Fi HAL 租约、FEL 数值对照与部分插件用例基于模拟后端或合成数据验证）。
- `swift test --filter BackendTests`：**26 项执行，2 项预置测试服务跳过，0 失败**（含 `HTTPSource` 降级/跨源剥离与真实 GRDB NAS 顶层短页、截断子列表及截断电影版本清理保护端到端回归）。
- `(cd Packages/MediaSources && swift test)`：**7 项 XCTest + 106 项 Swift Testing 全部通过，0 失败**（含 `CloudTests` 与 `ChinaServerTests`）。
- `./scripts/build_app.sh`：Debug 签名版 `FreeFuse.app`（含嵌入签名的 `FreeFusePluginHost`）编译通过（0 错误）。
- **已知链接器告警**：当前本机 Homebrew 动态库（`libavcodec`/`libavformat`/`libavutil`/`libavfilter`/`libswresample`/`libswscale`/`libass`/`libbluray`）为 macOS 27.0 构建，而工程部署目标为 macOS 15.0，因此 `swift test` / 构建阶段会出现 `ld: warning: building for macOS-15.0, but linking with dylib ... which was built for newer version 27.0` 告警；当前机器通过不代表旧版 macOS 可直接运行或可独立分发。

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
