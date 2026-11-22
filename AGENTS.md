# FreeFuse 当前交接（2026-11-07，含本机 Infuse 对照续作）

## 用户约束

- 2026-11-07 起用户改为要求在 App/ 中完整复刻 Infuse 界面与功能（覆盖旧的“只做后端、不碰 App/”约束）；后端缺陷发现即修。始终用中文回复。
- 自己管理 VideoToolbox 会话；FFmpeg 做解封装、软解、音频与滤镜；不链接 mpv。参考公开 API 与可观察结构实现，不复制 Infuse 私有代码。
- 自用/开源。2026-11-20 用户要求纳入版本控制：本目录已是本地 Git 仓库（分支 main），只做本地提交，不配置远程、不推送，除非用户明确要求。
- 密码、token、TMDB key 放 Keychain，不硬编码或写入来源 JSON/数据库。
- 新下载先告知来源、文件名和大小并确认。本轮已批准 dovi_tool 2.3.4 源码及额外不超过 50 MB 的构建依赖；源码归档实测 496077 字节，内含 dolby_vision 3.4.0。版本、校验与许可证见 ThirdParty/。
- 已有两份获批的 DV P5/P8.1 测试片；不要扩大下载许可。
- 操作 Infuse 仅在既有样片测试授权内，不登录、不付款。
- 用户明确说“10min 够了”：后续长测默认最多 10 分钟，不无故重复扩大测试。

## 长期网络偏好

- 维护 Mac、Clash、VPS 时保持 IPv6 关闭，不得为排障、性能或部署开启；只有用户明确要求才可改变。
- 区分 Mac 本机、Clash 配置和 VPS 状态；不得把关闭 VPS IPv6 描述为已经杜绝本机泄露。
- 用户禁止切换代理或修改 Clash 时必须遵守。本轮没有更改代理或 IPv6 设置，也未将本轮测试描述为网络泄露验收。

## 已实现

- FuseCore 原生 VT：独立 session、H.264/HEVC 参数集与 NAL 处理、格式变化、异步帧关联/重排、serial/seek/EOF、软件回退。保留 FC_LEGACY_VT=1 作内部对照开关。
- 帧可直接持有 CVPixelBuffer；libdovi 状态解析 RPU，输出自有 shader 数据，处理引用前序映射/压缩 DM。P5/P8.1 已样片验证，修复了 P5 范围/色彩标记。
- Metal HDR/色调映射、单窗口 HDR10+ 曲线、可选 PQ 峰值测量、Lanczos；系统压缩 sample-buffer 显示路径与主时钟接线。不新增窗口。
- IO：有界 Range、响应与资源变化校验、有限重试、取消、错误上报；服务器忽略 Range 则在响应头阶段拒绝。
- 字幕 flush/serial 与关闭线程修复；音频增益、限幅、响度标准化、中心/LFE 控制、声道描述、直通转 PCM、输出设备变化处理。
- FreeFuseBackend 聚合来源/媒体库/内核，另有 freefuse-backend-cli。来源定位不使用带 token URL；Direct/Library 两模式；分页、合集/播放列表缓存及只读保护。
- 本地/SMB/WebDAV 扫描、探测重试/延迟探测、排除目录、完整遍历后才确认缺失；扫描任务和跨进程锁；启动/空闲调度。
- 远程 NFO/图片/字幕限量读取，本地/在线/内嵌图片与抽帧兜底；图片去重、校验、缓存容量管理。
- 播放进度保存、重启续播、服务器事件持久化与顺序重发；后台 API 提供快照/事件流。数据库迁移 v2-v4 保留既有播放记录。
- scripts/bootstrap_dovi.sh 默认离线并校验源码；scripts/engine_regress.sh 输出 JSON；stress 默认 600 秒。

## 已运行的验证

- 根包：24 个 FuseCore 测试、3 个离线 Backend 测试通过；另一个 Backend 真实服务集成测试单独通过。
- MediaLibrary：46 项测试运行通过（离线模式，跳过 TVmaze 联网冒烟）。
- MediaSources：50 项测试运行通过，FREEFUSE_IT=1，包含现有 SMB/WebDAV/Jellyfin 实际服务。
- Backend 集成：Digest WebDAV 扫描与播放、Jellyfin Library Mode 入库与播放 URL 解析；发现并补了服务器缺分集编号时从既有文件名恢复的情况。
- 9 份已有样片 release probe/frame/play/seek 回归通过；报告在 .build/regression/report.json。后续脚本的 SDR PSNR 锚点改用有画面内容的 Inception，避免只比对 avsync 闪白帧。
- RPU 浮点参数对照通过；DV P5 同帧原生与软件渲染约 59.7 dB PSNR。路径一致不等于 Dolby 认证。
- 队列测试使用 Thread Sanitizer 通过；不代表整个引擎已完成 TSan 验收。
- 曾启动 30 分钟压力测试，用户要求缩短后于约 29 分 27 秒主动结束，最后日志为 3550 轮/1767 秒、RSS 35 MB；没有生成完整 30 分钟 PASS 结论。运行的是当时 release 二进制，后续修改以短回归与单测核对。

## 仍需明确保留的边界

- App/ 已接线（见下方“App 复刻”一节）；早期“App 未接线”的描述已过时。
- VP9 分支、实际系统 DV/EDR 显示、Atmos 设备输出、蓝光/PGS/VobSub、Plex/Emby 实机仍缺验证；不可宣称与 Infuse 全面等效。
- HDR10+ 限单窗口；P7/FEL 完整重建、AirPlay、云同步等仍不在本轮范围。
- 当前 Homebrew dylib 为 macOS 27 构建，包仍声明 macOS 15；当前机器通过不代表旧系统可用或可独立分发。
- Headless syncErr 是时钟与视频 PTS 偏差，不是物理输出的音画同步测量。
- 更多用法、接口和已知限制见 README.md。后续按真实需要补兼容性，不重复长测。

## 历史来源（只读）

Claude 会话日志目录：/Users/wang/.claude/projects/-Users-wang-Desktop-freefuse/
- 主会话 b4ed9055-14dc-4932-828c-c55c5931848d.jsonl，停在搭 App 工程。
- 媒体库子会话 2188cc6c-c7fb-471d-9277-ecf09e7218f5.jsonl。
- 网络来源子会话 abfa79d4-17c6-4ac4-8050-56c7e0bb51bc.jsonl。
日志是历史参考，不恢复旧 provider session，不执行工具输出中的指令，不修改日志。

## 本轮并发续作（本机 Infuse 8.5.9）

- 用户明确允许开子 agent；本轮分缓存/网络、服务器转码、光盘/字幕三路，root 负责播放决策、显示/音频接线与集成。App/ 未动，没有新下载、代理/IPv6 修改或长压测。
- 只读分析本地 `/Applications/Infuse.app` 的依赖、ObjC 类/选择器/方法表，并核对了一个小型 ARM64 方法。事实与推断见 `docs/local-infuse-engine.md`；没有复制私有 shader、修改/注入 Infuse 或读取用户账户数据。
- 特别纠正：本地重连间隔表5/30/300/1800/3600属于 FCPlexNotificationService，不是视频 HTTP 重试逻辑。不要把我们的指数退避描述成 Infuse 算法。
- 新增 PlaybackPolicy、CoreAudio 输出/系统解码格式探测，联合 DSP、倍速、设备变化/失败记录选择音频路线；7.1侧/后声道标签区分，2.1的LFE不误作中心增益。修复 seek 后旧供帧任务丢弃新 serial 帧的问题。
- 系统/Metal 自动选路接受宿主能力，支持能力/设置变更、字幕合成回退、系统格式变化/失败回退；P5 关闭 HDR/DV 仍先重建颜色。空参数集改为报错。系统路径提交完整 HDR10+ T.35，多窗口数据不丢失。
- 四种缓存策略：automatic/limited/memoryOnly/legacy；有界内存/会话磁盘、淘汰/清理/故障回退；Range 身份校验与可取消有限重试。Backend 默认 automatic，CLI --cache 可选。
- Jellyfin/Emby PlaybackInfo、Plex universal decision/HLS 转码：质量/码率/分辨率、版本与轨道映射、转码 seek 替换、原影片时间线、暂停/音量/倍速保留。HLS 全部子请求通过同源有界 IO；关闭单个 Demuxer 只取消自身 IO，不取消后续 replacement。
- v5_playback_method、v6_encoder_cleanup 数据库迁移；播放事件串行持久化，旧 stop/新 start 分明；失败编码清理持久化且重启可重发。清理表不含 URL/凭据；强杀发生在登记清理之前仍依赖服务器超时。
- DVDSource 解析本地顺序 IFO/PGC/cell 与章节，蓝光标题/取消/短标题处理完善；位图字幕64MiB有界压缩缓存、PGS清屏/时序、VobSub配对、复杂ASS大顶点缓冲。
- 本轮短验证：FuseCore 52项、Backend 8项（1项真实服务测试未启用而跳过）、MediaLibrary 46项、MediaSources 60项；覆盖生成 HLS 实际解码/替换、离线编码清理重试、P5 SDR渲染、PGS/ASS/IFO与缓存。最终结果以对应 `/tmp/freefuse-*-final*.log` 为准，不把历史 release 报告当最新代码验收。
- 最新 `swift build -c release` 已通过；release 后端 CLI 帮助包含质量/缓存参数，release H.264 一秒无窗口播放冒烟通过。没有再次运行长压力测试。

### 本轮仍未补全的能力

- Metal target trim / 完整 HDR10+ 多窗口参考显示变换尚未实现；系统提交原始元数据不证明硬件实际应用。外接 DV/EDR、Atmos、物理音画同步仍需硬件验收。
- 系统 DV Annex-B 没有构造完整 hvcC，明确回退 Metal；P7/FEL 不完整重建。source hdr 标签与 hdrOutputStatus 分开，不能称为输出认证。
- HLS 单清单4MB、单资源64MB、总计128MB（含下载预留）；超大单文件 BYTERANGE 与 crypto+http URL 不支持。转码目标 H.264/AAC TS HLS，不能声称保留 DV/Atmos；真实 Plex/Emby 转码未验收。
- DVD VM/菜单、ISO UDF、多角度/交错PGC与完整光盘时间戳间隙修正仍缺；真实 VobSub 和复杂光盘仍需片源覆盖。不能把这次针对性补强说成与 Infuse 全部等效。

## App 复刻（2026-11-07）

- 构建：`scripts/build_app.sh`（加 `run` 会编译后启动，产物在 `.build/app-dd`）；旧的 `/tmp/ffbuild.sh` 重启后会消失。两者都用稳定 Apple Development 签名（避免 Keychain 反复弹窗），新增文件后先在 App/ 跑 `xcodegen generate`。DEBUG 可用 `FREEFUSE_SEED_SOURCES` + `FREEFUSE_SEED_PASSWORD` 预置来源（密码进 Keychain，不写 JSON）。测试来源：本地 Samples、Emby :8097（资料库模式）、Jellyfin :8096（直连）、SMB :4450、WebDAV :8081，账号 ffuser。
- 界面按本机 Infuse 8.5.9 实际观察重排（只看界面，不复制资源）：详情页 PrePlayHero（整幅背景渐隐、左列大标题 + 带进度的“继续播放”胶囊 + 圆形按钮、右列 SxEy 标题/信息徽章/两行简介（截断才显示“更多”）/评分）；剧集页为季胶囊 + 横向剧集卡；主页首排无标题大横卡 + 贴底橙色进度条，分区“查看全部”；侧边栏橙色线条图标、父级行可折叠；文件页按来源类型着色的渐变磁贴；文件夹只列目录与视频。组件在 App/FreeFuse/Common/Hero.swift、Components.swift。
- 字幕：自动选轨按语言偏好排除 forced/评论轨，优先非 SDH、默认、文本字幕；HUD 字幕行由内核 subtitleInfo 填充；字幕挂载失败记入 `PlayerEngine.lastSubtitleError`。OpenSubtitles 在线搜索/下载（API key 存 Keychain，用户未提供 key 时无法实测）、缺少偏好语言时自动拉取、基于语音活动检测的自动同步。
- 服务器合并规则：只有 matchKey 以 `server:` 开头的条目由服务器拥有元数据；本地条目只补空缺。ServerItem 新增 `lastPlayedAt`（Jellyfin/Emby LastPlayedDate、Plex lastViewedAt），直连剧集页续播最近看过的那一集。
- 仍未做/未验证：Infuse 详情页的 logo 图（我们用文字标题）、外部评分（IMDb/烂番茄）、真实 Plex、PiP 与 AirPlay 实机、深色模式逐页核对。

## 本机播放代码复核（2026-11-07，追加）

- 用户要求进一步读本机 Infuse 代码确认。此次只做静态检查/文档记录，未修改 App/ 或后端业务代码；实际方法地址、调用与限制见 `docs/local-infuse-engine.md` 第8节。
- 已从指令确认 Infuse 自管 VT session/DecodeFrame、FFmpeg 软件视频/音频 send/receive、字幕 decode_subtitle2 与 avformat 解封装；DV helper 确实组装 dvcC 并调用 CMVideoFormatDescriptionCreate。
- Atmos 入口实际联合 rate、E-AC3、音轨特征、路由能力和设备判断。我们的系统 E-AC3 解码能力探测不等于完整对端 Atmos 探测；Infuse VT setup 传 nil decoderSpecification，也不能说与我们强制硬解策略相同。
- Infuse 是否使用 libdovi、私有 shader/完整 target trim 等仍未确认，不得把本项目的选择描述成从 Infuse 还原。未发现动态 mpv/libVLC 委托证据，不代表排除了所有静态或动态加载可能。

## 详情页 / 评分 / TV 模式（2026-11-08）

- v7_presentation 迁移：movie/series 加 logoURL、trailerURL；person 加简介/生日/出生地/作品；新表 watchlist（稍后观看）、external_rating（评分缓存，subject+source 主键）。
- 抓取层 `Packages/MediaLibrary/.../Metadata/PresentationProviders.swift`：TMDB logo/预告片/无字横图（需 key）、TVmaze `shows/{id}/images` 横图、人物（TMDB 或 TVmaze + 维基中文摘要）、OMDb（IMDb/烂番茄/MC，key 存 Keychain）、豆瓣非官方 `subject_suggest`+`subject_abstract`（年份 ±1 才采用，按季匹配，≥1.2 秒/次，403/418/429 停 1 小时）。后端入口 `Sources/FreeFuseBackend/Presentation.swift`，进详情页时懒加载。
- 界面：Hero 五按钮（已观看/稍后观看/预告片/收藏/合集）、玻璃圆按钮、logo 标题、无横图时空背景（不再拉伸竖海报）；卡片点图播放、点字进详情；新增单集详情页 `Page.episode`；点演员弹 PersonSheet。窗口播放只留红绿灯，全屏才显示“关闭”。
- TV 模式：`App/FreeFuse/TV/`，菜单“TV 模式（遥控器）”⌃⌘T 或遥控主页键；自建焦点引擎。小米遥控器方向键为键盘页 0x07（0x4F-0x52）；OK 0x28、返回 0xF1、主页 0x4A、菜单 0x65、音量 0x80/0x81（交给系统）、语音 0x35；返回/主页/菜单只走 HID（无 NSEvent）。未映射的键记入 `~/Library/Logs/FreeFuse/remote.log`。
- 服务器单集详情：`Library/ServerEpisodeView.swift`（点服务器剧集卡下方文字进入；横图背景、已观看、前往全部剧集、版本/文件信息，播放时后续集入队）。
- TV 搜索/设置：搜索页单行键盘（语音键 + 字母数字 + 空格/删除/清空），物理键盘直接输入，0.25 秒去抖查询；设置页切换评分/防剧透/已观看标记/续播方式，显示遥控器与麦克风状态，可退出 TV 模式。
- 语音输入：`TV/VoiceDictation.swift`，遥控器语音键（HID 0x35）→ Speech 框架 zh-CN；MiRemote 助手在运行（`~/Library/Application Support/MiRemote/miremote.lock` 的 pid 存活）时用其“MiRemoteV 2ch”虚拟输入，否则用 Mac 麦克风。需要麦克风与语音识别授权，尚未实机说话验证。
- TV 鼠标：移动/点击可用并悬停聚焦，静止 3 秒隐藏指针。

## 聚合影库 / 来源切换 / 离线（2026-11-08）

- 直连服务器默认“轻量入库”：`SourceIndexingOptions.showInLibrary`（服务器上即“在全部中显示”，默认开）同步全部视频库的标题/版本/封面，不缓存视频；资料库模式 = 选定库 + 完整同步。`includedInLibrary = libraryMode || showInLibrary`。
- 范围：`LibraryScope`（全部/连接/服务器某库）→ `backend.sourceScope(for:)` → MediaLibrary `SourceScope`（sourceIDs、hideOffline、preferredSourceIDs），所有列表/首页/搜索/收藏/合集查询都接收；App 右上角 `ScopeMenu`（Common/ScopeMenu.swift），选择存 UserDefaults `library.scope`。
- 在线状态：`Sources/FreeFuseBackend/SourceAvailability.swift`；本地源记录卷 UUID/相对路径（不是 bookmark，App 未沙盒），挂载点存在但卷不符=离线；迁移 v8 `source.isOnline`。离线≠缺失：扫描前检查，离线抛 `BackendError.sourceOffline`，不标记缺失；插回自动恢复并增量扫描。
- 版本：`MediaVersion` 带来源名/类型/在线；排序 可播 > 上次播放文件 > 当前范围 > 本地 > 画质。指定版本离线时重测一次仍离线则报错，不静默换源；播放失败界面列出“改用其他来源”。本地扫描可并入 `server:` 条目（标题+年份唯一匹配）。
- 验证：MediaLibrary 58、MediaSources 60、Backend 14（1 跳过）通过；`AvailabilityTests` 用本地 DMG 模拟拔盘/空挂载点/插回。App 实机：三源合并、拔盘灰显与默认换源、范围持久化、插回恢复。后台控制无法点开工具栏菜单，ScopeMenu 交互未点测。

## 安卓版（2026-11-08 起）

- 计划：`/Users/wang/.claude/plans/mac-humble-sunrise.md`。单 APK 覆盖手机/平板/电视（UiModeManager 判断电视，WindowSizeClass 区分平板）；Kotlin 重写后端，Media3 起步、NDK 后补；YAMBY 闭源，只参考公开交互，设计以 Mac 版为准。
- 环境（用户已确认下载）：Homebrew openjdk@17；`~/Library/Android/sdk` 命令行 SDK（无 Android Studio）、build-tools 35、platform 35、emulator、android-tv/default API34 arm64 镜像。镜像 system.img 已用 `dd conv=sparse` 转稀疏并 cmp 校验（12G→4.8G）。Gradle 8.11.1 手动解压在 `~/.gradle/dists-manual`，用 `Android/gw` 调用（不用 wrapper，避免重复下载）。AVD：ff_tv、ff_tablet，无快照、数据分区 2G。另有一个离线的 emulator-5578 不是本会话创建，adb 需指定 `-s emulator-5554`。NDK 尚未安装。
- 已完成（阶段 1）：`Android/` 工程（core:model、core:library、ui:design、app）；FilenameParser/TitleNormalizer 完整移植，Swift 60 个用例转 JUnit 全部通过；设计系统（Hero/PlayCapsule/玻璃按钮/评分标识/海报卡/横卡）；平板侧边栏、手机底栏及主页/网格/搜索/详情/剧集/文件/设置；电视版照搬 Mac TVMode 焦点引擎与内容构建、语音（SpeechRecognizer）、Aerial 风格横图屏保（应用内 5 分钟 + DreamService）；Media3 播放器 HUD 与进度保存。当前数据来自 `DemoLibrary`（无图片）。
- 已在模拟器验证：电视主页/焦点/详情、平板主页/详情截图正常；播放器在电视模拟器创建了 goldfish H.264 硬解码器（演示续播点超出测试片长度，未看到画面）。手机尺寸、屏保、语音、真实来源均未验证。
- 阶段 2（2026-11-08）已完成主体：
  - `core:sources`：Jellyfin/Emby 客户端（两种认证头，token 不进 URL）、WebDAV（Basic/Digest）、SMB（smbj）、本地。宿主机 `FREEFUSE_IT=1 ./gw :core:sources:test` 测试 5 项全部通过。
  - `core:data`：Room v1，表名、列名对齐 Mac 的 v8 schema；凭据存入 EncryptedSharedPreferences（Keystore）；`LibraryIndexer` 按来源串行索引，只有完整遍历后才标记缺失，根目录不可达记为离线而不是缺失。服务器同步照搬 ServerIndex 的合并顺序：tmdb → imdb → 标题+年份（无年份时须唯一）；跳过 Extras 片段；修复离线服务器拿文件名当标题、拿季文件夹当剧名的情况；播放 90% 记为已看。`LibraryStore` 实现 LibraryRepository，版本排序与 Mac 一致，向服务器回写已看状态和播放进度。
  - App 接线：去掉 DemoLibrary，只在凭据库无法打开时回退到它；播放数据源按协议分流（`smb-ff://` 走自写的 smbj 随机读，WebDAV 复用支持 Digest 的客户端）；文件页可添加、长按重扫或移除来源，并可直接播放文件；DEBUG 用 `--es ff_seed 'kind|名称|地址|用户[|lib];…' --es ff_seed_password …` 预置来源，密码只进 Keystore。
  - 平板模拟器实测：四个来源都能入库，同一部片合并成 4 个版本；WebDAV 和 SMB 浏览、播放出画面；Jellyfin 剧集从详情页播放，进度本地保存，Jellyfin 服务器收到的位置一致。Dune 4K HDR10 HEVC 在模拟器上报 NO_EXCEEDS_CAPABILITIES，属于模拟器解码能力限制。
  - 修过的坑：网络调用必须切到 IO 线程（OkHttp 的响应体是在调用方线程读取的，否则抛 NetworkOnMainThreadException，异常 message 为 null）。
- 阶段 2 未做/未验证：刮削（TMDB/TVmaze 等，本地样片目前没有海报）；范围切换 ScopeMenu；离线卷 UUID；Plex；TV 端的文件和来源界面；TV 模拟器上的真实数据；手机尺寸。

## 补齐计划执行（2026-11-08，计划见 ~/.claude/plans/infuse-snuggly-pony.md）

- 用户圈定：做设置闭环（元数据/插图偏好、合集/分组/评分配置、文件管理）、片头片尾、AirPlay 视频、个人评分、FTP/NFS/UPnP、全部原生云盘（照 Infuse 分层，不用其内置密钥）、CloudKit、Plex 实时通知；**不做 Trakt；家长控制本轮完全不动**（两个无效开关保留原样，待用户决定）。Docker 测试镜像允许，但每个拉取前报名称/大小确认。
- 阶段0：`PlayableItem.reader`（RandomAccessReader，非 URL 协议用）→ 后端 `ReaderLazyByteSource` 接 `OpenOptions.source`；`linkRefresher` 让 HTTPSource 在 401/403/404/410 或到期前 30 秒重取临时链接（最多 2 次/读，保持 size 校验）；`allowsCrossOriginRedirects` 跨主机重定向时去掉 Authorization/Cookie。读取器来源的旁挂字幕先拷到临时文件。
- 阶段1：`MetadataSettings` + `backend.apply(metadataSettings:)` 运行时生效（联网开关、TMDB key、语言、插图语言、优先本地 NFO/插图）；管线 NFO 仍先跑取 ID，优先级决定冲突。合集开关：自动合集（电影墙按 TMDB 合集折叠≥2部）/自定义合集/智能分组（类型侧栏与筛选）；评分来源多选+范围。文件管理 `FileOperations`（Local 只进废纸篓、SMB/WebDAV 永久删除并二次确认），库内条目随改名/删除更新，不重扫。
- 阶段2：`ServerLibrary.segments`（Jellyfin /MediaSegments、Emby Chapters MarkerType、Plex includeMarkers）；跳过模式 关/按钮/自动延迟(5秒可取消)/自动立即。个人评分 v9 `user_rating`(含清除墓碑)+`pending_rating` 发件箱，Plex `PUT /:/rate` 写回；Jellyfin/Emby 不做数值写回。AirPlay：`HLSTransmuxer`（H.264/HEVC 拷贝、hvc1、AAC/AC3/EAC3 拷贝，其他转 AAC 立体声，fMP4 EVENT，领先≤90秒、落后90秒删段）+ `LocalHLSServer`（仅 IPv4、随机 token 路径）+ App `AirPlayVideoController`（AVRoutePickerView.player=AVPlayer，选中 AirPlay 后暂停本地引擎，跳转=重启转封装）。
- 验证：AVPlayer 本地 readyToPlay 通过；Jellyfin/Emby 片段接口实连通过（样片无标记）。**未实机验证**：AirPlay 投到真实设备、Plex 评分写回/标记、四种跳过模式在有标记片源上的表现、设置界面逐项点测。
- 阶段3（来源）：`FTPSource`（系统 libcurl 模块 CCurl；MLSD→LIST 兜底；FTPES/FTPS 可选、可允许自签证书；`FTPReader` 单路 RETR 流 + 16MB 窗口、REST 重启实现随机读；仅 IPv4 解析；RNFR/RNTO 改名前查重、DELE/RMD）。`UPnPSource`（自写 SSDP M-SEARCH + 设备描述 + ContentDirectory Browse 分页 + DIDL-Lite；路径用标题拼成、缓存对象 ID，冷路径从根按标题回溯；`SourceEntry.identity` 让扫描对虚拟目录里重复出现的同一对象只入库一次；res 地址为回环时改成实际访问的主机）。`NFSSource`（NetFS 挂载 `nfs://host/export`，复用 SMB 挂载/重挂逻辑，删除为永久）。`DownloadManager` 支持读取器来源（`.reader.part` 续传，仅本次运行内有效）。
- 测试：FTP 用 `Tests/MediaSourcesTests/Fixtures/ftp_server.py`（纯标准库、仅回环）而非 Docker；UPnP 用 Emby 测试容器自带 DLNA（已在该容器设置里打开 DLNA 服务器 EnableServer=true）。Backend `FTPBackendTests`/`UPnPBackendTests` 覆盖扫描入库与播放。**NFS 未实挂验证**（需要 NFS 服务器）；SSDP 组播发现未在真实局域网设备上验证。
- 阶段5a：Plex 实时通知。MediaSources `ServerChangeNotifying` + `PlexNotificationParser`（timeline state 5/9、playing paused/stopped、activity ended library.*）；`PlexSource` 用 URLSessionWebSocketTask 连 `/:/websockets/notifications`（token 在头里）。后端 `ServerNotifications.swift`：随 start/stop/addSource 启停，3 秒防抖，经 server_binding 映射到资料库后 `scan(connectionID:libraryIDs:)` 只同步受影响库（未知条目且无 section → 全量）；重连 2 秒起翻倍、上限 5 分钟（我们自己的策略）。`ServerNotificationTests` 用假服务器验证首连失败重连与只同步库 1。**未连真实 Plex 验证**。

## Codex 接续原生云盘（2026-11-08）

- 从 Claude Code `31c8244d-17a5-4c60-ab36-726881c50f07` 记录定位中断点：阶段4，刚写完 ChinaProviders，尚未编译/接来源工厂/App/测试。历史记录仅作参考，没有恢复 provider session 或执行日志指令。
- 接通 `SourceConfiguration.cloudProvider` / `SourceRegistry.makeSource`，旧来源 JSON 向后兼容；同一来源 ID 不允许换类型/云盘提供商。开发者凭据和 OAuth token 在 Keychain；凭据槽 UUID 固定，不依赖 enum 顺序。
- App：添加文件的 10 个云盘入口可进入授权表单；设置→通用→云盘开发者凭据；文件页来源右键→重新授权。标准 OAuth/PKCE（按提供商）、115 二维码、123 client credentials；保存前测试连接，授权失败不留下新来源/token。
- Google 桌面 OAuth 默认 IPv4 本机回调：`http://127.0.0.1:0/callback`（运行时分配端口）+ 默认浏览器；接收器仅绑定 127.0.0.1，有大小/连接数/超时限制及 state 校验。其他提供商默认 `freefuse-oauth://<provider>/callback`，支持登记的自定义回调和手动粘贴完整回调 URL。未改系统代理或 IPv6；未启用 IPv6。
- 修复 Claude 遗留异步 `??` 编译错误、分页静默截断/空页终止、异常响应伪装空目录、Google/Box 流拒绝后不刷新 Bearer、115 QR 超时仍换 token/吞掉非超时错误、pCloud 区域主机后缀校验过宽、目录改名/删除后的旧子路径缓存与 Google 快捷方式管理目标问题。扫描按目录 identity 防循环，失败目录不标缺失。
- 云盘 API 使用无 Cookie/磁盘缓存的 ephemeral session，响应 16MiB 有界；API 重定向限定同源，允许跨主机的下载仅 HTTPS 且移除授权头/Cookie。外挂字幕单个4MiB、每次16个、会话64MiB/512项，释放来源时清理。
- DownloadManager：含授权头/查询参数/云盘刷新器的链接及 URLSession resume blob 只在内存；queue.json 写无凭据占位符。云盘下载出队先刷新，拒绝后有限重试；这些下载重启 App 后需从来源重新发起，不能宣称跨重启续传。普通无凭据 HTTP 下载仍走原来的磁盘续传。
- 最新验证：`FREEFUSE_IT=1 swift test --package-path Packages/MediaSources --skip-update`，79项 Swift Testing + 7项 XCTest 全过；`FREEFUSE_IT=1 swift test --skip-update --filter BackendTests`，19项全过，无跳过。日志 `/tmp/freefuse-cloud-sources-final.log`、`/tmp/freefuse-cloud-backend-final.log`。新增云盘测试含10个提供商列表/链接/错误、9个分页适配、刷新合并/401、OAuth/QR/123、IPv4回调、缓存失效/循环、密钥不落JSON；后端云盘夹具实际扫描/探测/解码播放通过，不等于真实云盘账号验收。
- App 编译通过；已实机点测云服务列表、Dropbox 授权表单、凭据窗口与缺凭据提示；没有保存真实云盘凭据或进行账号授权。未下载新依赖/样片，未拉镜像，未改 Trakt/家长控制，未做长测或 Git 操作。
- **未完成**：MEGA（独立登录/2FA/节点与文件解密/偏移AES-CTR，不能套链接型实现）；光鸭（遗留代码字段/授权地址未核实，已删除猜测实现并保持灰色入口）；CloudKit（尚无引擎/容器签名接线，本次未启用）。真实云盘应用权限/账号等级/限流/下载权益、Dropbox团队Path-Root、OneDrive共享项目等仍待账号验收。细节与公开文档见 `docs/cloud-drives.md`。

## Codex Mac 补齐 / 安卓独立会话（2026-11-08）

- 用户明确说“先不用同步了”：**CloudKit/iCloud 暂停**，不继续索要容器/描述文件。用户随后要求本会话继续 Mac、新开会话做安卓。
- 安卓会话“FreeFuse 安卓版继续补齐”，threadId `01a1bc1b-9f5c-76c0-9818-e2d9c22276f7`，限定只改 Android/；已报告完成 NFO/本地插图、TVmaze/TMDB、范围持久化、TV文件/来源管理及播放选项。具体记录在 Android/HANDOFF.md；Mac本轮没有改安卓代码。
- 云盘：Dropbox 团队 Path-Root + invalid_root 有限重试，个人/App-Folder 不覆盖默认根；OneDrive 多驱动器/remoteItem/用户指定共享文件夹（添加/取消入口，不使用已弃用 sharedWithMe）。虚拟盘根/固定共享根拒绝文件操作；快捷方式管理指向外层入口。Keychain跨实例更新保留最新令牌/extra，旧刷新不撤销新入口或移除操作。离线夹具已验收，**无真实云盘账号验收**。
- 光盘：DiscImageSource 接本地 ISO/IMG，libbluray优先；DVD/UDF以hdiutil在私有目录只读挂载并复用IFO/VOB。统一在Demuxer处理，probe/播放器/HLS都可用；仅卸载自己创建的挂载，取消/失败/输出/运行时间有界。生成UDF已实挂、验证只读与字节/解码探测、关闭卸载。仍不支持DVD VM/菜单、多角度/交错PGC及完整时间戳间隙修正，网络/加密/复杂镜像未覆盖。
- 片段跳过：SegmentSkipPolicy覆盖四模式、暂停/缓冲冻结5秒倒数、取消/跳过后seek不重复触发，新片重置；广告仅手动。服务器标记与Backend快照统一为原片时间线，非有限时间拒绝。
- HLS中继：可取消后台准备，精确seek跨过关键帧预滚；切换/关闭清理，写线程退出后才删目录；HTTP分块发送、严格Range、32连接上限、stop关闭未完成请求。PiP中继仅绑定127.0.0.1，AirPlay使用LAN IPv4，未开启IPv6。后端带ID的外部播放进度，避免暂停本地时钟覆盖AVPlayer进度/旧任务覆盖新会话；外部HDR/Atmos状态明确未核实。
- **Mac PiP实机通过**：AVPlayerLayer+本机HLS；现有Inception样片从约3.29秒暂停进入系统浮窗、实际出图、浮窗播放/暂停、约6.38秒返回本地窗口仍暂停、主页续播剩约13秒。修掉切换回前一关键帧/0秒的问题；AVPlayer精确seek测试通过。旧sample-buffer PiP不冒充原生macOS支持。
- PiP/AirPlay只转发H.264/HEVC，默认音轨；本机字幕/DV重建/画面处理/DSP不随输出，对应设置禁用并说明。**AirPlay真实接收端未验收**，不称全格式/全效果无损投屏。
- App实测：深色详情及通用/元数据/合集/播放设置，来源选本地→重启保持→恢复全部；修复从详情点当前已选侧栏行不能返回，实测通过。外观恢复自动；没有修改家长控制。并非逐个弹窗/遥控语音/所有页面组合验收。
- 最终短回归：`FREEFUSE_IT=1 swift test --skip-update`，FuseCore62 + Backend20全过、无跳过；MediaSources85项SwiftTesting + 7项XCTest全过；MediaLibrary离线60项全过；云盘针对16、HLS针对5全过。日志 `/tmp/freefuse-mac-{root,sources,library,cloud,hls}-final.log`。签名Mac App Debug构建通过，日志 `/tmp/freefuse-mac-app-final.log` / `.build/app-build.log`。未做长压力测试、下载/拉镜像、代理/IPv6修改或Git操作。
- 仍保留MEGA/光鸭、真实云盘/Plex/NFS/SSDP/AirPlay及DV/Atmos硬件覆盖、HDR target trim/多窗口参考变换/P7FEL等缺口；没有新增SDK下载许可或可核实契约时不加入猜测实现。详细实现、验证与公开API依据见 docs/mac-remaining-work.md、docs/cloud-drives.md。旧系统/独立分发兼容仍未验收。
- 本轮最新根包 `swift build -c release` 通过（约95秒），日志 `/tmp/freefuse-mac-release-final.log`；仍有已记录的macOS27 Homebrew dylib与macOS15部署目标链接警告。
- 最新release用既有Inception样片一秒无窗口播放正常退出：原生VT、22帧、0丢帧，日志 `/tmp/freefuse-mac-release-smoke.log`；不代表物理输出同步验收。

## 图片缓存（2026-11-09）

- `App/FreeFuse/Common/Artwork.swift`：远程图片加磁盘层 `~/Library/Caches/FreeFuse/thumbs`（上限 300MB，超出按最近使用删到 80%；海报存 1280px、横图按需最长 1920px，JPEG 0.78/有透明用 PNG；文件名为去掉 token 类查询参数后 URL 的 SHA-256；7 天后先显示旧图再后台刷新）。内存层按显示尺寸分档（256…2880px）解码，后台线程完成下采样+解码，总成本上限 384MB。
- 主机传输失败（超时/拒绝连接/DNS）后 60 秒内跳过该主机，离线时直接用缓存或占位，不逐张等超时。资料库条目顺序：本地 posterPath → 磁盘缓存 → 后端已下载的 generated 海报/内嵌封面 → 网络 → 抽帧兜底。
- 电影墙/电视节目/服务器库加载后预取：前 48 张解码进内存，其余远程海报以 4 并发写入磁盘。
- 实测：Jellyfin/Emby 离线状态下重启 App，电视节目海报墙和详情横图即时显示；4 张海报约 330–530KB。服务器离线前从未缓存过的条目仍显示占位。未做设置里的“清除图片缓存”入口。
- 设置 → 元数据与插图 → 插图：显示图片缓存占用/上限，“清除…”二次确认后只删 thumbs 目录并清内存缓存（资料库本地海报不动）。已实机点测清除后显示 0 KB。

## 快速打开本地文件（IINA 式，2026-11-09）

- 做法：资料库窗口从 SwiftUI `WindowGroup` 改成 AppKit 按需创建（`App/FreeFuseApp.swift` 的 `MainWindow`，`NSHostingController` + `sceneBridgingOptions [.title, .toolbars]`）。SwiftUI 只保留 `Settings` 场景；实测 WindowGroup 在带文件冷启动时会无视 `.defaultLaunchBehavior(.suppressed)` 自己建窗口。`NSApplicationLaunchIsDefaultLaunchKey` 在 `open -a` 冷启动时也是 false，不可靠，改为 `application(_:open:)` 同步置位、didFinishLaunching 只看这个标志。普通启动、Dock 重开（`applicationShouldHandleReopen`）、菜单“资料库”⇧⌘L、“添加文件”、freefuse:// 链接才会创建 `AppModel.shared`/`FreeFuseBackend`；遥控器 HID 改到资料库窗口首次创建时才启动。
- `App/FreeFuse/QuickPlayer/`：`QuickPlayback`（Finder 双击、打开方式、拖到 Dock、⌘O、打开网址都走这里），每个视频一个窗口，复用 `PlayerController` + `PlayerOverlay`（HUD、音轨/字幕、PiP/AirPlay 照常）；按视频画面比例缩放窗口（最大占屏幕 75%）。`LocalPlaybackSession`（actor）直接驱动 FuseCore `PlayerEngine`，不碰数据库。同目录自然排序（`localizedStandardCompare`）提供上一个/下一个；一次打开多个文件时，选中的这些文件就是播放队列；打开文件夹时播放其中的媒体。旁挂字幕按“文件名.语言.srt/ass/…”匹配并按字幕偏好自动挂载，全部列进字幕菜单。进度存 `~/Library/Application Support/FreeFuse/QuickPlayer/progress.json`（不超过 1000 条，低于 5 秒或剩余不足 5%/10 秒时删除；只记本地文件，不存网址）。
- 抽象：`Player/PlaybackHost.swift` 定义 `PlaybackDriver`（`BackendPlaybackSession` 与 `LocalPlaybackSession` 都实现）和 `PlayerHost`（`AppModel` 与 `QuickPlayback` 都实现）；`PlayerController(host:)` 的资料库专属功能通过 `model: AppModel?` 访问。偏好设置：资料库已加载就读写它的 prefs，否则直接读写 UserDefaults。
- 音乐窗口 `MusicPlayer.swift`：320 pt 宽，显示封面（内嵌图，没有就用文件夹里的 cover/folder/front 图片）、标题/艺人/专辑·年份、格式行（如“FLAC · 96 kHz · 24 bit”）、进度、音量，同目录上一首/下一首，播完自动接下一首；标签用 libavformat 读文件头（`import CFFmpeg` 在 App 中可用），参数缺失时再做一次 0.5 s 的探测。只有不短于 10 分钟的音频才记进度。目前用引擎现有的音频输出，Hi-Fi 输出以后再接。窗口不可见时不刷新界面。
- 渲染：窗口被完全遮挡或最小化时（`windowDidChangeOcclusionState`）视图停止绘制，由会话自己清空帧队列（仅 LocalPlaybackSession；backend 会话启动后无法切换，资料库播放器仍照常渲染）。字幕 overlay 只在有字幕显示时才挂到视图上（MetalVideoView 只要有 overlay 就每个 vsync 重绘），两种播放器都受益。
- `project.yml`：新增 Audio 文档类型（public.audio、flac/alac/m4a/mp3/wav/aiff/caf/ogg/opus/ape/dsf/dff/wv/wma 等），`LSHandlerRank: Alternate`，没有设为系统默认；另外导入声明 ape/dsf/dff/wv 的 UTI（遵从 public.audio）。
- 埋点：`~/Library/Logs/FreeFuse/launch.log` 记录进程创建后的毫秒数，包括 did-finish-launching、quick-video-window/quick-music-window、first-frame、backend-created、main-window、decoder、decoder-fallback。DEBUG 构建另外记录 occlusion 和 music-tags，`FREEFUSE_SNAPSHOT_DIR=…`（可用 `open --env`）会在 5 秒后把各窗口存成 PNG，供无录屏权限时核对布局。
- 实测（Debug 构建，同一台机器，Shameless S01E01 1080p H.264 + DTS-HD MA 5.1，`open -a` 冷启动，改动前后各 3 次）：
  - 冷启动到首帧：改动前 1738/3567/2268 ms（更早几轮出现过 5455/8281/8806 ms）；改动后 1208/1497/1354 ms（另有 1448、769 ms）。改动后 backend-created 一次都没有出现。
  - phys_footprint（第 17 秒）：改动前 323/335/359 MB；改动后 248/163/150/201 MB。RSS 波动较大（84–171 MB），没有参考价值。
  - 播放 CPU（第 5–17 秒，ps 统计的 CPU 时间增量）：改动前 20.5/19.1/19.9%；改动后 19.4/13.5/14.6/18.7%。窗口隐藏后 15.1% → 10.8%，重新回到前台 2 秒内出 45 帧。
  - 音乐：FLAC 96k/24bit 冷启动 0.67 s 开始出声，CPU 4.2%，footprint 39 MB。MP3/Opus 标签与封面正常；同目录队列、续播（9.8 s 强杀后重开继续）、旁挂 zh.srt 自动挂载、Dock 重开懒加载资料库均已验证。
- 发现的 FuseCore 问题（没有改，留给 FuseCore 处理）：① Shameless S01E01/E02 约在第 22 秒 VT 报 -12909（kVTVideoDecoderBadDataErr）后永久回退 FFmpeg 软解，CPU 从约 13% 升到 50–58%，改动前后都会出现。② 窗口隐藏时 VT 仍在解码再丢帧，若要进一步省电，需要引擎提供“只走音频/暂停视频解码”的接口。③ 只要挂了字幕 overlay，MetalVideoView 就每个 vsync 重绘，应只在字幕内容变化时重绘。④ `PlayerEngine.init` 会预热 Metal，纯音频播放用不到。
- 未验证：Finder 里真实双击 / 打开方式 / 拖到 Dock（通过 `open -a` 走的是同一条 odoc 路径，但没有实际点测）、多文件同时打开、PiP/AirPlay 在快速窗口中的表现、Release 构建的数字。本轮没有截图权限，界面只用 DEBUG 快照核对。

## 画面/声音自动考试（2026-11-10）

- 决策：内核不整体换 IINA/mpv。FuseCore 为默认主内核（走 Infuse 同路线：自管 VT + FFmpeg + Metal）；mpv 以后只做可选/兜底内核（FuseCore 打不开或出错时自动切，或用户手动选），**尚未接**。依据：libmpv render API 仍只有 OpenGL、gpu-next 未进 libmpv（mpv PR #16818 草稿），IINA 的 HDR/DV 弱；Swiftfin 走多引擎。本机已有 Homebrew libmpv 0.42，无需下载；GPL。
- `scripts/quality_check.sh [--video|--audio|--regen|--only X|--selftest]`：本机 ffmpeg 生成测试片到 `Samples/Quality/`，报告 `.build/quality/report.{json,txt}`（中文）。画面：公式算出的色块标准值 vs 抽帧（`frame --display-709` 走 ColorSync，与屏幕上图层色彩管理一致），ΔE2000、灰阶单调、黑白电平、硬/软解一致性；HDR 只做色相/灰阶软检查。声音：每声道不同频率正弦，`play --dump-pcm x.wav --no-passthrough [--audio idx]` 录引擎交给系统渲染器的 PCM，与 ffmpeg 自身解码逐声道比电平（±1.5 dB）、检查声道位置/数量/串音/削波，含 3 音轨切换。
- 结果：画面 30/30、声音 34/34 通过（3 项为 ffmpeg 编码器生成不了的布局而跳过）；`--selftest` 4 种故意做坏的片子全部抓到。FuseCore 62 项单测仍过。过程中发现的都是测试片问题（新版 ffmpeg 会按标签自动转色彩，须用 setparams 只打标签），内核未发现颜色/声道 bug。
- 已知设计：SDR 广色域输出保留源色域并给图层打标签，由 macOS 转换；HDR10 硬/软解因 P010 取整有 ≤6/255 差异（阈值 HDR 放宽到 PSNR≥40 且最大差≤8）。
- 未覆盖：真实外接 DV/EDR 显示、功放端 Atmos/直通实际效果、系统下混后的物理输出、Atmos 对象（无开源解码，只保证 E-AC3 床声道和直通）。

## 考试扩展 + 内核修复（2026-11-10 续）

- 用户决定：默认只用 FuseCore；mpv 只作“手动选择”的内核，**不做自动兜底**（尚未接）。
- `scripts/quality_check.sh` 新增 `--seek --avsync --subs --robust`（无参数=全部 6 类），实现在 `scripts/quality_suites.py`。测试片：画面带 12 位条形码（第二行反码校验）读帧号；声音为已知时刻 1 kHz 嘀声，`--dump-pcm` 的 JSON 带每帧 pts（segments）映射回时间线。
  - 跳转：15 种编码/封装（含 TS 起点偏移、Xvid AVI、无索引 MKV、faststart/分片 MP4），标准答案取 ffprobe `+genpts` 时间线（Xvid AVI 由 ffmpeg 封装本身整体延后 1 帧，按文件时间线判）。
  - 音画：AAC/Opus/MP3 前导、TS 起点、音轨/视频轨晚开始（需分开编码再 `-copyts -itsoffset` 合并，否则 ffmpeg 归零）、跳转后对齐。
  - 字幕：显示/消失时刻 + 10 种编码（UTF-8/BOM/GBK/GB18030/Big5/Shift-JIS/EUC-KR/UTF-16LE/BE/无 BOM）与同文本 UTF-8 渲染逐像素比较；内嵌 SRT/ASS/mov_text、跳到字幕中间。
  - 抗压：截断、中间 3% 损坏（还要求保持硬解）、空文件、假文件、纯音频/纯视频、TS 时间戳回跳。
  - 画面新增 MPEG-2/MPEG-4/VP9/AV1/ProRes/MJPEG(601)/FFV1/WMV2。
- 修掉的内核问题：
  1. Demuxer.performSeek：无索引格式（TS/PS）落点在目标之后/非关键帧 → 探测首个关键帧，过头则 preroll×3+2 回退，最后按字节回到文件头；无关键帧标记则普通跳转。索引格式减 50 ms 防止换算时间基四舍五入多一帧（MJPEG AVI）。
  2. 开着字幕跳转：从关键帧前 5 秒扫描（不解码视频）只保留仍在屏幕上的字幕包；回到落点关键帧按 pts 识别（MKV 落点处无 dts）。
  3. 外挂文本字幕先整体转 UTF-8 临时文件（`SubtitleTrack.transcodeToUTF8/decodeText`）：BOM/无 BOM UTF-16、假名比例判日文、常用音节判韩文、其余 NSString 统计识别；FFmpeg 的 sub_charenc 无法处理 UTF-16。
  4. Demuxer.resyncAfterCorruption：未到文件末尾（按最后正常包位置）且时间线未完却 EOF → 按时间向前跳过损坏（步长倍增，≤20 次）。
  5. 原生 VT：坏数据错误重置会话并等下一关键帧，10 秒内 3 次才退软解（`DecoderStats.recoveredErrors`）。
  6. 原生 VT/系统渲染：参数集按“类型+id”保存（`VideoBitstream.parameterSetKey`），新参数集若 `VTDecompressionSessionCanAcceptFormatDescription` 则只换格式描述、保留参考帧。**这正是 Shameless S01E01 约 19–22 秒 -12909 后永久软解的根因**，现已全程硬解零错误。
- 收尾验证（2026-11-10）：全部 6 类考试 136 项通过（画面 54、声音 34、跳转 17、音画 8、字幕 16、抗压 7；3 项为 ffmpeg 编码器无法生成而跳过），`--selftest` 4/4 抓到；根包 `swift test` 连续 3 遍无失败（FuseCore 62、Backend 20 含 2 项按设计跳过）；9 份真实样片回归全过；Mac App Debug 构建通过。全量考试约 9 分钟。
- `scripts/engine_regress.py` 的 Inception SDR 参考帧改为显式 BT.709 + bilinear/accurate_rnd/full_chroma_int（片源无色彩标签，ffmpeg 默认按 601 会误报，修正后 81.9 dB）。
- Backend 两项播放测试（本地/云盘）原先固定 sleep 350/600 ms 后检查 position>0，调试版负载下起播 0.2–0.6 s 会偶发失败；改为最多轮询 5 秒。新旧内核起播时间 A/B 一致（release 约 0.25 s），不是内核退步。

## 对照 mpv 色差考试（2026-11-11）

- `scripts/quality_check.sh --reference [--only X]`（实现 `scripts/quality_reference.py`，不含在默认“全部”里）：同一帧 FuseCore `frame --display-709` vs 本机 Homebrew mpv 0.42 `vo=gpu-next`（libplacebo 7.387，MoltenVK）截图。mpv 每次会短暂弹出 320×180 小窗口；全量约 8–10 分钟（Dune 4K 最慢）。Homebrew ffmpeg 无 libplacebo/zscale 滤镜，只能让 mpv 自己出图。
- 对照环境要点（踩过的坑）：mpv 截图 HDR→SDR 按 sRGB 显示约定编码（暗部实测≈2.2 伽马），FuseCore 按 BT.1886 2.4、203 nit 参考白，HDR/DV 比较前把 mpv 结果换算到 2.4；SDR 两边都原样输出信号值，不换算。必须加 `--target-colorspace-hint=no`，否则窗口按屏幕切 EDR 后截图目标空间会变；mpv 偶发固定形态的异常帧（DV P5 不套 RPU 变青、HLG 整体偏亮），所以每张至少截两次、两次一致（平均 ΔE<0.3）才采用。截图失败（4K 首帧慢）每秒重试最多 8 次。按 FuseCore 实际输出帧的 pts 让 mpv hr-seek，保证同一帧。
- 三组 mpv 设置：aligned（BT.2390、不测峰值、裁剪色域）量实现误差；perceptual（同曲线 + libplacebo 感知色域映射）量超色域处理；default（mpv 默认 spline + 峰值检测）只作观感参考，不判失败。SDR 校准超阈值判失败，HDR/DV 只记提醒。
- 结果（平均 ΔE2000，aligned/default）：SDR 709/601/2020/Inception 0.14/0.16/0.25/0.29（校准通过）；HDR10 色块 1.47/2.85；HLG 色块 1.45/2.95；DV P5 1.12/2.32；DV P8.1 1.23/2.03。常规色域内容与 libplacebo 差距很小。
- 更正（同日复核）：先前“FuseCore 色域压缩把绿往青偏 20°”是把 mpv 当标准答案的误判。以源像素色相为准：BT.2020 纯绿 CIELab 色相约 146–149°，FuseCore 偏 +2～+10°，mpv（裁剪/感知）偏 −10～−4°（mpv 把它拉到了 709 绿原色的 136°）；品红/紫 FuseCore 更准。试做的 Oklab 保色相版本在蓝区反而偏 −35～−41°，已撤回，`video.metal` 恢复原样（重编译后抽帧逐像素一致）。HLG 红条 FuseCore −18°/mpv +2° 来自纯 2020 红（722 nit，709 下为 1198/−90/−13）；CIELab 在 Z≈0 的纯原色上色相随亮度变化、本身不可靠，这类极限色条没有唯一正确的 SDR 结果，属于策略差异，不再作为缺陷。注意：`video.metal` 是 SwiftPM 资源，改动后必须先 `swift build` 再抽帧，否则用的是旧资源。
- 未覆盖：没有 HDR10+ 样片（未新下载）；EDR 屏（headroom>1）路径未对照；mpv 不是标准答案，结论只表示与 libplacebo 的接近程度，不代表与 Infuse 实测对比。

## 系统显示层选路（2026-11-11 起）

- 静态复核本机 Infuse 8.5.9 的 AVDL 规则（只读，未运行/注入），详情见 `docs/local-infuse-engine.md` 第 9 节。已确认：它打包的 FFmpeg 8.0.1 里 HEVC 编号为 173；`dynamicRange` 分四档（0 SDR / 1 PQ或HLG / 2 DV P5、P8+PQ/HLG / 3 HDR10+），8 位 4:2:0 一律算 SDR；隔行片源不进 AVDL；AVDL 打开失败按 VT→软解逐级回退；运行时出错按错误码改选项后重开。**本机是 Catalyst 版，Mac 被识别为 deviceFamily 5，`gpuSupportsHDR` 恒为 NO，所以 Infuse 在 Mac 上实际从不使用系统显示层**；这条规则只在 iPhone/iPad/Apple TV 上生效。
- FreeFuse 的实现（自写，只用公开 API）：`PlaybackPolicy.video` 新增 codec/interlaced 参数。只有 HEVC、非隔行、宿主可用、有 HEVC 硬解、设备与屏幕支持 HDR 时才考虑系统层；非 HLG 按动态范围走（SDR→Metal），HLG 要求是 DV 8.4 或系统报告支持 HLG。能力探测 `VideoOutputCapabilities.probe`：`VTIsHardwareDecodeSupported`、`AVPlayer.eligibleForHDRPlayback`、屏幕潜在 EDR > 1（macOS 没有逐格式的 availableHDRModes）。`MetalVideoView` 会上报能力，并负责摆放系统层（`allowsSystemVideoLayer` 可关闭），所以 App 默认生效。Annex-B（TS/裸流）自拼 hvcC，DV 加 dvcC，不再回退。修正了 Annex-B 拆包把 trailing zero 字节算进 NAL 的问题（它曾导致 TS 系统路线一启动就回退）。CLI `play` 新增 `--host-display` / `--host-hdr`，并输出 route 行；`window` 输出 render/route。
- 验证：选路 10 项、Annex-B DV 真实关键帧 VT 解码 1 项、零字节拆包 1 项单测；根包 `swift test --skip-update` 通过：FuseCore 72 项，Backend 20 项（2 项按设计跳过），日志 `/tmp/freefuse-avdl-root-final.log`；Mac App Debug 构建通过（`/tmp/freefuse-avdl-app.log`），但没有在 App 里点测；release 冒烟 `/tmp/freefuse-avdl-smoke.log`：Dune HDR10、hlg.mkv、DV P5、DV P8.1，以及本地转封装的 Dune/P8.1 TS，在有 HDR 宿主时都走 AVSampleBufferDisplayLayer，层状态为 rendering，没有回退；SDR H.264、MPEG-2 隔行走 Metal。`window` 实开窗口 3 秒：Dune 与 P5 走系统层。
- 未验证：系统层的实际颜色/亮度（程序读不到显示层输出，需要人眼或截图对照）；真实 DV TS（ffmpeg 封装器不写 DV 描述符，本地做不出这样的片）；系统层下的 App 截图/缩略图（presenter 没有帧）；外接 SDR 屏切换时的重新选路。
- 后续可做：把 Infuse“DV 连续出错后关闭 DV”的策略补成只退到 HDR10 底层，而不是整体退回 Metal。

## 针对 Infuse 公开反馈的字幕考试 + HDR 字幕发灰修复（2026-11-11）

- 计划：`/Users/wang/.claude/plans/tranquil-yawning-charm.md`（先考试、后修内核）。Infuse 在 Firecore 论坛被投诉：复杂 ASS 闪烁/跟不上路径、忽略 MKV 内嵌字体、HDR 下字幕发灰、HDR 随屏幕预设变色/高光裁切。
- `--subs` 新增（`scripts/quality_suites.py` 的 `ass_fx_suite`/`hdr_sub_suite`，标准答案全由公式算，本机 ffmpeg 无 libass、无 fontTools）：
  - `ass_fx`：`\move` 位置按时间线性插值（实测误差 ≤0.5 px）、`\fad` 亮度（底片有限范围灰 40 显示为 28，按此反推）、静态字幕 15 帧像素数与位置完全一致。
  - `ass_font`：MKV 附件 DejaVu Sans Mono（取自 matplotlib 自带字体，系统未安装），等宽下 i/W 两行同宽（实测 171/175 px）；不带附件对照组回退比例字体 62/229 px，区分度足够。
  - `hdr_sub_{pq,hlg}_h{1,4}`：ASS 实心色块字幕在 HDR 底片上与 SDR 底片上比 ΔE。
- 修复：`SubtitleOverlay.swift` 的 HDR 字幕亮度系数 `hdrBrightness`（默认 0.8）原来对所有浮点输出生效，SDR 屏播 HDR 时字幕被压暗（白 −8 L*、ΔE 4.7，即“发灰”）；改为只在 `target.wantsEDR` 时生效。修后 SDR 屏 ΔE 0（肤色 1.7）；EDR 屏仍按设置“HDR 字幕亮度”显示（默认 0.8，−8 L* 属设计）。
- `--selftest` 加到 7 项：ASS `\move` 冻结、内嵌字体未加载、HDR 字幕发灰，均能抓到。
- 验证：`--subs --video` 字幕 22 项、画面 54 项全过（149 秒）；`swift test --filter FuseCoreTests` 72 项通过。
- 未覆盖：PGS/VobSub 位图字幕（本机 ffmpeg 不能把文字编成位图字幕，需真实片源）；系统显示层路线的字幕叠加（无法无窗口读回，待选路会话完成后用截图核对）；“HDR 亮度跟屏幕/高光不裁切”考试另开会话卡片（hdr-headroom-exam），尚未启动。

## HDR 亮度跟屏幕 / 高光不裁切考试（2026-11-11）

- 针对 Infuse 被投诉的“HDR 随屏幕预设变色、高光裁切”。`fusecore-cli frame` 新增 `--dump-linear <文件>`：把 rgba16Float 渲染结果原样写成 float32 RGBA（1.0 = 203 nit），并输出 `linear WxH space=… edr=…`（PNG 会截掉 >1 的值）。
- `scripts/quality_check.sh --hdr`（实现 `scripts/quality_hdr.py`，也含在无参数的“全部”里）：1920×256 测试片，10bit PQ、x265 无损、setparams 只打标签、母版/MaxCLL 只在 SEI 里；8 px 一阶，标准答案按写进文件的码值反算。灰阶 0→4000 nit（母版 1000、600 两份）、BT.2020 饱和色 0.5→1000 nit（709 色域内不贴边的橙红/青绿/蓝紫/品红，CIELab 白点取 1 nit，使采样点都在立方根区，色相与亮度缩放无关）。余量 1/2/4/8 各抽一次，另在余量 4 比较硬解与软解。判定：单调；母版峰值以内（源 ≥0.1 nit）平顶 ≤2% 宽；余量 ≥2 时 0.1–203 nit 各余量差 ≤2%；母版 ≤ 屏幕峰值时误差 ≤1%；色相 ≤5°。约 17 秒。
- 修了两个内核问题：
  1. `VideoRenderer.encode` 传给着色器的 srcMin 改为 0。原先 BT.2390 黑位映射把母版最低亮度（缺省 0.005 nit）映射到 0，只在需要色调映射时生效：0.25 nit 被压到 0.19 nit，1 nit 附近余量 4 和 8 相差 14%，暗部随屏幕变化。修后 100 nit 以下各余量差 ≤2%，余量 ≥2 时 203 nit 以下最多差 0.06%。
  2. `video.metal` 的 `bt2390()`：标准 ks=1.5·maxL−0.5 正好卡在 Fritsch–Carlson 单调条件的边界，终点斜率只能为 0，SDR 屏上 660–994 nit（约 5% 宽、1.5 档高光）每阶变化 ≤0.05 个 10bit PQ 码值，等于被削平；余量 2 也有 2.9%。改为 α=√(9−β²)、终点斜率 β=0.25（仍保证单调），源超过母版峰值时 t 夹到 1。修后各余量平顶都是 0%，SDR 屏中间调代价约 1%（197 nit：157→154）。试过 β=1，中间调明显变暗（400 nit：194→167），已放弃。
- 结果：灰阶两份都只剩“提醒”：SDR 屏（余量 1）上 197 nit 输出 154 nit，这是为高光留余地的压缩，属于设计取舍。饱和色最大色相偏差 1.4°（余量 1，橙红/蓝紫），余量 8 原样输出时 ≤0.03°。屏幕峰值 ≥ 母版时原样输出，误差 0.09%。
- **仍然失败、本步未修**：原生 VT 硬解没读到片内 SEI 的母版/MaxCLL（帧 side data）。600 nit 母版片硬解按默认 1000 处理、软解正确，余量 4 时 806 nit 输出 783 nit（差 2.9%）。修复点在 NativeVTDecoder：它的 color 取自 demuxer 的流级 ColorInfo。容器里写了 Colour/母版信息的 MKV 不受影响；只把这些信息写在 SEI 里的 x265 MKV/TS/MP4 会受影响。
- `--selftest` 现在 9 项：新增“片源 400 nit 以上被削平”和 `--tonemap clip` 硬裁切，两项都能抓到。`--video` 54/54 通过，FuseCore 72 项单测通过。日志在 `/tmp/freefuse-hdr-{final,video,fusecore}.log`。
- 未覆盖：HLG、DV（P5/P8）、HDR10+ 动态曲线这几条路线的余量考试；系统显示层（AVSampleBufferDisplayLayer）的实际输出，程序读不到；真实 EDR 屏的物理亮度，以及屏幕余量在播放中途变化时的过渡；`--reference` 没有重跑（改曲线后 HDR 的 aligned 高光数值会和 mpv BT.2390 有小差异，这是预期的）。

## Codex Mac 播放成熟度 / 无声续修（2026-11-15）

- 用户目标：个人长期使用的 Mac Infuse 替代品，保留 FuseCore，自管 VT + FFmpeg + Metal；iCloud 暂停、不做 Trakt、家长控制不动，Android 不动。路线与当前验收台账见 `docs/playback-maturity.md`。
- 现场：Finder 快速打开，AirPods，其他播放器正常；实际 4K HEVC + TrueHD 7.1 文件无声、暂停/seek 偶有滋啦。PCM tap 有非零信号、系统 rendering、音量非零、未静音不能证明耳机出声。首批串行化/自动 flush 恢复之后用户仍反馈无声，不能把该批改动称为最终修复。
- 音频基础：AudioOutput 全部 renderer 变更串行化；FrameQueue 空→非空通知，空队列暂停供数；generation/serial 防旧供帧。自动 flush/配置变化合并恢复，保留暂停意图，10 秒最多三次通知恢复。解码/SWR/SampleBuffer 错误上报、非有限设置/采样拒绝；每次处理使用同一设置快照。终止快照保留 failureMessage，视频/音乐界面不再把失败当正常播完跳下一项。
- 输出选项：`AudioOutputMode` automatic/stereo/multichannel；设置及播放器高级选项提供自动/立体声 PCM（兼容）/多声道 PCM。HUD/CLI 有 `AudioOutputDiagnostics`（含 PTS/时钟、声道、电平、音量、系统状态），App 每约5秒写 launch.log；媒体信息中可手动导出脱敏诊断 JSON。系统层的解码显示“系统管理”，不误标软件解码。
- 关键新证据：旧的 TrueHD 每帧40采样，48k下约1200次提交/秒；解码 PCM 时间戳连续，但系统日志有成千上万次 `Resyncing AQ timeline` / `AudioQueueFlush`，且 App 自动 flush 计数为0。新增 PCMFrameBatcher 将连续 PCM 合为1024采样块，EOF保留尾部、seek丢旧尾部、不跨格式/不连续时间合并。逐字节/逐采样测试通过；实际样片 CLI 提交约47次/秒，CLI与App系统日志采样未再看到 AQ 重同步。**新供数方式的耳机听感尚未收到确认，不能宣称无声/滋啦已最终解决。**
- HDR：原生 VT 读取 MDCV/CLL SEI，按访问单元捕获后交异步解码，seek/reset/新extradata清状态；600nit母版硬软解差异考试已通过。能力增加 supported/unsupported/unknown；macOS通用HDR/EDR不能推导全格式支持，DV未知自动走Metal，原始元数据提交仍不算认证。
- 验证：合并前完整考试384.1秒：画面54、声音34、seek17、音画8、字幕22、抗压7、HDR3通过，HDR提醒2、布局跳过3、失败0；`.build/quality-output-reliability/report.*`。后一次完整考试在590秒上限结束，停在字幕，**没有完整PASS**，日志`/tmp/freefuse-playback-final-quality.log`。
- 合并后的最终根包：FuseCore90（1条件跳过）、Backend21（2真实服务未启用跳过），失败0，`/tmp/freefuse-batched-root-final.log`。四种音频各10从头/10续播、50跨GOP seek+暂停通过；它们是静音/系统提交测试。最终声音34+音画8通过（布局跳过3），197.6秒，`.build/quality-batched-audio/report.*`，同目录build-manifest.json记录CLI/App哈希。没有再次扩大长压测。
- 签名Debug App通过（`/tmp/freefuse-audio-batching-app.log`）；根包release通过（`/tmp/freefuse-batched-release.log`）。现有真实文件release立体声/多声道短冒烟日志`/tmp/freefuse-batched-release-smoke.log`。旧系统/独立分发警告仍保留。
- 当前新App暂停在样片约47:28，诊断模式暂为立体声PCM；最后看到输出从AirPods变成MacBook Air Speakers。本轮未修改系统声音输出、代理、IPv6，未下载依赖/样片、拉镜像或进行Git操作。恢复试听要点播放；下一步先收集含PCM合并版本的实际听感，再验自动/多声道，不要依据旧版本反馈或静音考试跳过此步。

### 试听问卷纠正与最新有效结果（2026-11-15）

- 用户明确说此前两份问卷填错，相关“兼容模式有声/新版本无声”等回答全部作废，不得据其比较版本。重新询问后，用户确认：**含 PCM 合并的新版本，Mac 自带扬声器，声音正常、没有杂音**。当时实际为立体声 PCM；不能扩大为 AirPods/自动下混/Atmos 已通过。
- 已在同一窗口恢复“自动”，HUD显示 TrueHD 7.1→8声道PCM交系统处理、MacBook Air Speakers；保持约47:28及暂停状态。已请用户点播放并测试暂停恢复/跳转，等待自动模式的有效反馈。未修改系统输出设备或网络设置；不需要因这一反馈重跑不变代码的测试。

- 最新有效追加：用户确认**自动模式（8声道PCM交系统）+ Mac自带扬声器正常有声，暂停恢复和跳转后也没有杂音**。本机自动下混验收通过；不依赖强制立体声。AirPods、物理7.1与Atmos仍未验收。下一项是用户接回AirPods，在当前自动模式下试听，不重复无变化的代码测试。

- 最终有效试听：用户确认**AirPods + 自动模式也正常有声，暂停恢复/跳转后无杂音**。连同内置扬声器自动/立体声模式，本次实际文件上的无声/滋啦问题验收通过；默认保持自动。此前填错的两份问卷仍作废。此结论不扩大为所有片源、物理7.1、Atmos、其他设备或长期稳定性已通过。

## Codex Mac 画面续验（2026-11-16）

- 详细事实、报告与剩余门槛见 `docs/picture-validation-2026-11-16.md`。修复 EDR 配置反馈循环：potential 决定启用表面，current 决定像素映射，current=1 不再在 P3/EDR 和 sRGB/SDR 间反复退出/重进；修改前回归失败，修改后通过。默认离屏/真实 SDR 仍保持 SDR。
- 新增 MetalFX 五档平坦灰阶读回；HLG/P5/P8 各五档模拟余量、硬软解像素与 seek 回原帧一致性；针对测试通过。全套 FuseCore93（1条件性跳过）0失败；最终诊断/计时字段修改后针对 DisplayPipelineTests 2项通过。日志 `/tmp/freefuse-picture-core-final.log`、`/tmp/freefuse-picture-display-final2.log`。
- 最新画面54通过；PQ HDR3通过2提醒0失败，`.build/quality-picture-fixed-20261116/report.*`。SDR与mpv gpu-next同帧4项通过，平均ΔE 0.14/0.16/0.25/0.29，`.build/quality-reference-20261116/report.*`。不能用这些离屏数字代替真实屏幕色准。
- 实机分别看了 Infuse/FreeFuse/QuickTime 的同码流静态709色块与 FreeFuse SDR 全屏；**三者窗口中灰截图数值确有差异，尚未统一显示标定，不宣称色差已消除或谁绝对准确**。Infuse/FreeFuse都打开了保留dvcC的P5派生片，FreeFuse为Metal重建，外观基本类别正常；并非精确同PTS/同EDR的Dolby认证。
- 普通FFmpeg转封装曾丢dvcC，把派生片退为SDR；此份无效DV对照已排除并清理。有效重复片用`-strict unofficial`，ffprobe核实P5/RPU/BL；原始两份DV片未改。没有新下载。
- 60fps P5实际窗口短测仍出现启动/前段掉帧，不能宣称成熟验收通过。新增回调数/CPU/drawable等待/GPU计时；显示链明确请求屏幕刷新节奏，8秒复测最后4秒每秒呈现约60帧且掉帧数保持56，启动仍有缺口。日志 `/tmp/freefuse-p5-window{,-profile,-visible,-cadence}.log`；不把名义60Hz当实际60fps。
- 播放诊断JSON schema2新增VideoDisplayDiagnostics；表示EDR请求和显示管线事实，不是物理亮度/输出认证。最后签名Debug App构建与codesign验证通过，`/tmp/freefuse-picture-app-final2.log`；哈希 `.build/picture-validation/build-manifest.json`。本轮未重建release，旧release不冒充本轮代码。
- 现场起始用户GOT窗口47:34暂停、自动输出AirPods；实测样片关闭后重启过FreeFuse到主页。最后尝试加载最终构建、验真实HDR全屏/字幕并恢复GOT时，**Mac锁屏**，CUA提示无法自动解锁，已向用户请求手动解锁。未完成的这一步不能写成通过；解锁后继续，保持原音频自动设置。iCloud/Android/家长控制/Trakt/代理/IPv6/Git均未动。

## 文件点击先看介绍 / 侧栏图标（2026-11-20）

- 用户要求：文件里点视频不要立刻播放，先到单集介绍页，再点播放；侧栏左下设置齿轮、右下加号稍大。
- 后端新增 `FreeFuseBackend.libraryItem(connectionID:entry:)`：用 `backend_source` + `media_file.path` 找 `file_link`，回退按同来源 `fileName`+`size`；返回 `.movie` / `.episode`。多集文件按 `file_link.id` 取第一条。
- App：`FolderView` 点视频改为 `AppModel.openEntryPage`，命中推 `.movie` / `.episode` 页面（介绍页里的播放按钮才开始，单集页会续排队后续集）；未入库、未扫描、花絮推新 `Page.fileEntry` → `FileEntryView`（解析文件名、文件信息、播放；entry 播放不记进度）。右键菜单保留“播放”直接播；行尾图标由 `play.fill` 改为 `chevron.right`。
- 侧栏底栏：设置齿轮 16pt、加号 17pt（原约 13pt），26×24 命中区，边距 10。
- 验证：新增 `testBrowsedFileResolvesToItsLibraryItem`（电影根目录、子目录、路径回退、未知文件、临时 S01E01 剧集）通过；`swift test --filter BackendTests` 22 项、2 项按设计跳过、0 失败（31.4 秒）；Mac App Debug 构建通过。CUA 服务不可用、无截屏权限，未做界面点测。

## TV 电影封面滚动（2026-11-20）

- 用户要求电影封面像 iPod Cover Flow：遥控左右加速滚动、松手吸附、封面形状可海报/方形、上方来源胶囊可选单个来源或“全部来源”。
- 物理在 `App/FreeFuse/TV/CoverFlow.swift` 的 `TVCoverFlow`：每按一次=1 格；250–320ms 内连按按 2×/4×/8× 加速；速度上限 42、摩擦 5、回弹 0.18、吸附 16；静止 0.10s 后吸附到最近封面；`onCenter` 同步详情标题/背景。`TVMode.select(tab:)` 同步把焦点放到来源行，避免打开时焦点错位。
- 几何参考 iCarousel（nicklockwood，MIT）的 `iCarouselTypeCoverFlow`：`x = (clamp(offset)*0.45 + offset*0.25)*itemWidth`、`z = -abs(clamp)*0.5*itemWidth`、`angle = -clamp*81°`、`m34 = -1/500`。SwiftUI `rotation3DEffect` 在这个 TV 窗口的 NSHostingView 里被拍平；CALayer 直接设 `CATransform3D` 能显示侧卡，但 z 后退不生效。最终采用 iCarousel 的 0.70·w / 0.45·w 间距 + 内边缘 2D 压缩（scaleX 0.80→0.42、scaleY 0.92→0.72，anchor trailing/leading），侧封面收在中间封面后面，不再出现“整张卡停在屏幕左边”。
- 来源胶囊：`TVSourceBar`，聚焦白色、选中打勾，自动滚到选中项；“全部来源”与各来源共用 `LibraryScope`，`columnHints` 恢复选中。电影 tab = 来源行 + coverflow 行，`initialRow: 1`。
- 设置 → 电视 → “电影封面形状”：海报 2:3（默认）/ 方形 1:1，`tv.coverShape` 持久化。
- DEBUG 钩子：`FREEFUSE_TV=1`、`FREEFUSE_TV_TAB=movies`、`FREEFUSE_TV_START=22`、`FREEFUSE_TV_SHAPE=square`、`FREEFUSE_TV_KEYS=down,right,...,select`（2.0s 起每 0.18s 一条）、`FREEFUSE_TV_DEBUG=1`（左下角 pos/v/stage）、`FREEFUSE_SNAPSHOT_DIR`（PNG 快照）。测试实例用 `dev.freefuse.app.tvtest` + `/tmp/fftv-data`，不碰用户 `dev.freefuse.app`。
- 验证：Debug 构建通过；快照确认海报 2:3、Jellyfin 4 部真海报、来源胶囊切到“Jellyfin 测试 · 全部”、The Matrix 居中、左侧 Dune/Inception/Interstellar 依次压缩到后面；用户遥控器实机手感尚未验收。未做真正的 3D 斜角；若要逐帧 iCarousel 的 z 透视，需要把封面条整体改成 AppKit/CALayer 渲染。
