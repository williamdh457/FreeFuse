# FreeFuse

原生 macOS 播放器、媒体库后端及 Android 客户端，参考 Infuse 的公开交互与可观察分层。macOS App 构建使用 `scripts/build_app.sh`，加 `run` 可启动；各阶段进度与未验证能力见 [AGENTS.md](AGENTS.md)。

## 下载与安装（macOS 15+ Apple Silicon）

从 [GitHub Releases](https://github.com/williamdh457/FreeFuse/releases/latest) 下载最新的 `FreeFuse-*-arm64.dmg`：

1. 双击打开 `.dmg`，将 **`FreeFuse.app`** 拖入 **`Applications`（应用程序）** 文件夹。
2. 首次打开若弹出 **“Apple 无法验证 FreeFuse 是否包含恶意软件”**（无需任何终端命令）：
   - 点击 **「完成」**
   - 打开 **「系统设置」→「隐私与安全性」**
   - 下滑找到提示，点击 **「仍要打开」** 并验证密码/指纹即可（仅首次需要，之后直接打开）
3. 如果习惯使用终端，拖入应用程序后也可直接运行：
   ```sh
   xattr -dr com.apple.quarantine /Applications/FreeFuse.app
   ```

自建独立分发 DMG（收拢依赖动态库并由内而外 Ad-hoc 重签）：
```sh
scripts/package_release.sh 0.1.0
```

音频无声现场、PCM 供数修复、HDR SEI 修复和功能验收台账见 [Mac 播放成熟度记录](docs/playback-maturity.md)。测试通过与耳机/显示器实际输出分开记录。

原生云盘已接通 10 个提供商的来源、授权、浏览/扫描/播放与凭据设置；新增 Dropbox 团队空间与 OneDrive 多驱动器/指定共享文件夹。真实账号尚未验收，MEGA、光鸭仍未完成；CloudKit 按用户要求暂停。使用方法、验证范围和限制见 [云盘接续记录](docs/cloud-drives.md)。

Mac 画中画使用 AVPlayerLayer + 本机 HLS 转封装，已实际验证浮窗、暂停/播放、精确续播和返回；默认音轨可用，本机字幕、画面处理和音频增强不随浮窗输出。H.264/HEVC 视频可转发，其他视频编码不支持这条路径。AirPlay 复用中继与进度管理，真实接收设备尚未验收。本轮变更与剩余项见 [Mac 接续记录](docs/mac-remaining-work.md)。

已对本机 `/Applications/Infuse.app` 8.5.9 做只读结构检查，并核对一个小型重连方法。证据、推断和自主实现的对应关系见 [本机内核观察](docs/local-infuse-engine.md)。未修改 Infuse，也未复制私有 shader。

第三方可用 `freefuse://search?q=片名` 搜索本地资料库，或用 `freefuse://movie/电影TMDB编号`、`freefuse://series/剧集TMDB编号-季号-集号` 打开已入库条目。剧集链接可省略季号和集号，电影和剧集链接加 `?play` 可直接播放。`freefuse://play?url=…&sub=…&time=…` 接收单个媒体链接、可选外挂字幕和秒数，`x-callback-url/play` 路径也可作为入口。媒体和字幕 URL 需分别做百分号编码。

## 构建

需要当前 Mac 已安装的 FFmpeg/libass/libbluray、Rust 和 Swift。libdovi 已按批准的版本下载；首次在其他机器准备依赖前须取得下载许可。

```sh
scripts/bootstrap_dovi.sh      # 默认离线，校验固定源码 SHA-256
swift build -c release
swift test
(cd Packages/MediaLibrary && FREEFUSE_OFFLINE=1 swift test)
(cd Packages/MediaSources && FREEFUSE_IT=1 swift test) # 需要已有本地测试服务
scripts/engine_regress.sh
```

目前以当前 Mac 为验证目标。Homebrew dylib 按 macOS 27 构建，与包声明的 macOS 15 存在链接警告；独立分发/旧系统兼容尚未验收。

## 使用 CLI

所有后端操作均无需窗口。测试可用独立数据目录，避免混入个人媒体库。

```sh
.build/release/freefuse-backend-cli --data-dir /tmp/freefuse-demo --offline add-local /path/to/Movies
.build/release/freefuse-backend-cli --data-dir /tmp/freefuse-demo --offline scan SOURCE_UUID
.build/release/freefuse-backend-cli --data-dir /tmp/freefuse-demo --offline movies
.build/release/freefuse-backend-cli --data-dir /tmp/freefuse-demo --offline artwork movie MOVIE_ID
.build/release/freefuse-backend-cli --data-dir /tmp/freefuse-demo --offline play movie MOVIE_ID --duration 5 --mute
.build/release/freefuse-backend-cli help
```

支持 SMB、WebDAV、Jellyfin/Emby、Plex 添加来源；凭据通过指定环境变量传入并存入 Keychain，CLI 不回显秘密。TMDB 可用 `set-tmdb-key --key-env ENV_NAME` 保存，或由调用方注入；无 key 仍可扫描、读取 NFO、生成封面并播放。

Direct Mode 按需访问媒体服务器，不做强制全量入库；开启 Library Mode 才同步选定库。服务器资料优先，不用 TMDB 覆盖。服务器合集与播放列表的本地副本只读。每个连接固定对应一个服务器账号；切换账号使用新连接 ID。

服务器播放可选择原文件或请求服务器转码，码率单位为 bit/s：

```sh
.build/debug/freefuse-backend-cli --data-dir /tmp/freefuse-demo play-server SOURCE_UUID ITEM_ID --quality automatic --max-bitrate 8000000 --max-height 1080 --cache limited --mute
```

`--quality` 支持 `original|automatic|transcode`，`--cache` 支持 `automatic|limited|memoryOnly|legacy`。普通文件播放默认使用有界内存与会话磁盘缓存；关闭会清理缓存，磁盘不可用时退回内存。HLS 使用独立的有界资源读取，单清单最多4MB、单资源64MB、累计128MB（包括下载预留）；超大单文件 BYTERANGE 和 `crypto+http` URL 不支持。当前服务器转码目标为 H.264/AAC TS HLS，不保留 DV/Atmos；Plex/Emby 实际转码服务仍待验收。

## 开发接口

- `FuseCore`：`PlayerEngine.OpenRequest.decoderPreference` 选择 automatic/nativeVT/software；`renderPreference` 选择 automatic/metal/system。原生 VT 直接管理 session、参数集、异步回调、帧重排与 flush，失败可回退软件解码。`CancellationToken` 连接 Swift 任务取消与阻塞 IO。
- `OpenRequest.videoOutput` 由显示宿主提供能力；headless 默认没有系统显示宿主。`updateVideoOutput` 响应能力变化，`setRenderSettings` 响应 HDR/DV 设置变化；字幕合成转 Metal，关闭字幕可重新判断系统路线。初始化、格式变化或系统显示失败均可回退。支持从 Annex-B 参数集构造 hvcC/dvcC；macOS 通用 HDR 探测不证明 DV 支持，能力未知时自动使用 Metal DV 重建。
- 音频选路查询 CoreAudio 输出设备与系统解码格式，联合倍速、DSP 与失败记录选择压缩输入或 PCM。监听设备、声道配置和采样率变化。诊断中的 `atmosStatus` 明确区分 E-AC3 JOC 已提交与功放效果未确认，`hdrOutputStatus` 不把源 DV 标签当作实际输出认证。
- `setAudioOutputMode(.automatic/.stereoPCM/.multichannelPCM)` 提供明确的输出选择；PCM 连续合并为 1024 采样块（EOF 保留尾部），`stats.audioOutput` 提供供数/时间戳/音量诊断。播放器高级选项→媒体信息可导出诊断 JSON。
- `ServerPlaybackOptions` 控制码率、分辨率、起点和轨道；转码 seek 重新协商，旧 stop／新 start 使用原影片时间线并按顺序持久化。替换会话保留暂停意图、音量和倍速。
- 编码清理与播放事件使用独立持久化队列；网络失败后可在启动或 `flushEncoderCleanup()` 重试，表内仅保存连接／会话标识与播放方式。进程在登记清理之前被强杀，仍依赖服务器超时回收。
- `FreeFuseBackend` actor：添加/删除来源、扫描/取消、设置索引模式、技术信息准备、图片准备、文件解析、播放会话与进度报告；现有 `LibraryStore` 提供海报墙查询、筛选、搜索和详情数据。
- `BackendPlaybackSession`：无界面驱动、播放控制、只读快照和事件流。先持久化进度/服务器事件，再尝试发送；未完成事件顺序重试。使用后显式 close。
- 扫描按 connection ID + 相对路径定位；不持久化带 token 的播放 URL。目录不可达、取消和分页失败不确认删除，探测失败可重试。同来源扫描有进程锁；启动可恢复中断任务。
- 图片保留比例，支持本地图片、在线图片、内嵌封面与抽帧。远程 sidecar 经过来源认证读取并限量暂存。缓存与临时测试输出可重建。

## 验证边界

原生 H.264、HEVC HDR10、AV1、DV P5/P8.1 已有样片验证；P5 的 libdovi 参数与 FFmpeg 元数据路径已数值对照，同帧渲染约 59.7 dB PSNR。HDR10+ 只实现单窗口曲线，额外窗口/保留变换回退 HDR10；P7/FEL 不做完整增强层重建。

系统 sample-buffer 路径保留原始 DV RPU，并把完整 HDR10+ T.35（含多窗口）提交系统；这不代表已证明目标设备实际应用这些元数据。Metal 仍只实现单窗口 HDR10+ 子集及部分 DV 显示管理，未实现完整 target trim／多窗口参考变换。

DVD 支持本地未加密顺序 IFO PGC、cell 路由和章节。本地 ISO/IMG 优先交给 libbluray；DVD/UDF 镜像通过系统只读挂载后复用 IFO/VOB 读取，取消或关闭只卸载本次创建的私有挂载。没有 DVD VM／菜单、多角度和完整时间戳间隙修正；网络镜像、加密盘和复杂光盘尚未覆盖。生成式 UDF/PGS／ASS／IFO 测试证明对应路径，不能代表所有光盘/字幕兼容。外置位图字幕使用64MiB有界压缩缓存，超限报错而非静默丢失。

实际系统 DV/EDR 画质、Atmos 输出设备及物理音画同步仍待验收。Headless syncErr 只表示时钟与视频 PTS 的差。

长测默认最多 10 分钟；无必要不重复扩大测试。压力测试示例：`fusecore-cli stress Samples/Engine/avsync.mp4 --duration 600 --mute`。
