# Android 接续记录（2026-11-08）

本轮仅修改 `Android/`。没有修改 Mac App、Swift 后端、根 AGENTS 或共享测试服务；没有安装新依赖、SDK、镜像、NDK，或下载新样片；没有修改代理、IPv6、CloudKit、Trakt、家长控制或 Git 状态。

## 本轮已实现

- **本地资料与插图**：扫描本地/SMB/WebDAV 时读取同名 NFO、单电影目录的 movie.nfo、可继承到季目录的 tvshow.nfo；支持电影与单集标题/简介/年份/ID/类型/评分/时长等。单集 NFO 的季集编号不符时不覆盖原集；服务器拥有的 `server:` 条目保持原资料。NFO 单个上限 1 MiB，拒绝 DTD/实体声明，禁用外部实体并设置拒绝解析器；兼容安卓 XML 实现不支持部分 SAX 开关的情况。
- NFO 同目录图片引用、`poster.jpg/png`、`folder.jpg`、`fanart.jpg/png`、同名 `-poster.jpg/-fanart.jpg`；图片单个 8 MiB、缓存合计 64 MiB、校验图片尺寸。缓存位于应用 cache 目录，可被系统回收，重扫可恢复。图片引用只允许同目录文件名或无凭据的 HTTP(S) 地址。
- **在线补全**：TVmaze 剧集查询；用户配置自己的 TMDB API key 后支持电影/剧集搜索及详情。精确归一化标题与年份匹配，歧义结果不自动选择；内存 LRU 上限 256 项、响应 4 MiB、请求间隔至少 350 ms、429 冷却、禁止带 API key 跟随重定向。失败保留已扫描条目，并显示更新提示。设置可关闭在线查询、填写 TMDB key 和语言；密钥只存 Keystore 加密凭据。
- 元数据设置入口适配手机/平板与电视；附 TVmaze/TMDB 数据来源说明。NFO 优先，在线仅补空缺。更改语言或 key 后更新仍采用补空缺策略，不会自动覆写已有完整资料。
- **来源范围**：手机/平板页顶“全部来源”菜单，电视设置中的资料库范围；选全部或单一连接，支持隐藏离线内容。沿用已有 Room 范围查询，影响首页、电影、剧集、搜索等；选择存 SharedPreferences。删除当前选中来源后立即回到全部，重启也能恢复选择。
- **电视来源管理**：新增“文件”标签；方向键浏览来源与文件夹、直接播放视频；独立管理行进入重扫/二次确认移除，添加来源使用共享表单；显示扫描中/离线/更新失败状态。保留返回层级，弹窗交还原生焦点，后台资料更新不再把标签栏焦点强行移进内容。
- **播放选项**：手机/平板 HUD 按钮与电视 MENU 键打开音轨、字幕（自动/关闭/指定轨道）、0.5–2 倍速菜单，列表来自 Media3 实际支持的轨道。默认语言优先中文、其次英语。关闭时最后一次进度/STOP 写入转交 ViewModel 生命周期，避免随播放器界面销毁而取消。
- **顺手修复**：本地路径越界检查采用目录边界；不可读目录抛错，避免误判空目录并标缺失；本地小文件读取在流中再次限制大小。新增来源拒绝 URL 内嵌账号、查询参数或片段，以免凭据落进配置 JSON；连接失败恢复此前密码和会话。归一化标题/年份匹配与唯一性判断得到补强，评分不再把未知来源一律标成 IMDb/TMDB。

## 验证

- 最终命令：`FREEFUSE_IT=1 ./gw --offline :core:sources:test :core:library:test :app:assembleDebug`。
- sources：17 项通过，零跳过，包括 12 项新回归和 5 项既有实际服务测试（Jellyfin/Emby/SMB/WebDAV）。library：8 个测试方法通过，包含既有文件名解析输入组。最终日志 `final-validation.log`。
- 新测试覆盖 NFO 字段、UTF-8/UTF-16 外部实体拒绝、超限/错误根节点、图片凭据过滤、精确年份/歧义匹配、TMDB 语言与缓存、TVmaze 无 key、跨主机重定向拒绝、429 冷却、无电影 key 不请求、本地越界/缺目录/限量读取、来源地址凭据拒绝。
- ff_tv 模拟器：真实 Jellyfin/WebDAV 来源入库；遥控进入文件/本地文件夹并播放；NFO 中文标题/简介和橙色测试海报写入 Room 并显示；单一来源范围重启后保留；播放结束后已看/时长落库；Inception 既有样片显示 H.264 画面，选项菜单显示双 AAC 音轨、中文轨道选中和字幕设置。
- ff_tablet 模拟器：原始 2560×1600 平板布局；临时切到 1080×2400、420 dpi 核对手机布局，点选来源后首页只列该来源；移除本轮创建的 NFO 测试连接后自动恢复“全部来源”。只移除连接，没有删除文件。尺寸/密度已恢复。
- 证据：`validation/checks.json`、`validation/` 中的截图；测试视频来自既有 Samples，NFO/橙色 PNG 为本地生成夹具。未做压力测试。
- 自己启动的 ff_tv/ff_tablet 模拟器已关闭，没有操作既有 emulator-5578。若平板换机型启动时 5554 未注册，用显式 `-ports 5556,5557`；不要重启全局 adb 或动其他设备。

## 交付

- Debug APK：`app/build/outputs/apk/debug/app-arm64-v8a-debug.apk`（Media3 起步，arm64，非正式发布签名）。
- 核心改动：`core/sources/.../metadata/Metadata.kt`、`core/data/.../LibraryIndexer.kt`、`MetadataArtworkCache.kt`；范围和设置 `app/.../mobile/LibraryScope.kt`；TV `TvState.kt/TvViews.kt`；播放菜单 `player/PlaybackOptions.kt`。

## 保留的未完成/未验证项

- Plex 仍未移植；服务器 PlaybackInfo/HLS 转码、码率选择、外挂字幕、OpenSubtitles、字幕延迟/高级 ASS、NDK FFmpeg/libass、SAF/USB 授权与卷身份跟踪尚未完成。
- 当前范围粒度为连接，没有实现“某个服务器库”的独立范围选择。
- 在线只做标题级元数据补全，尚无演员/季集在线详情、自动更新已有完整资料、人工纠错匹配或 OMDb/豆瓣。真实 TMDB key 未提供，TMDB 验证使用本地 HTTP 夹具；TVmaze 公网请求未作为可靠实连验收。海报缓存不等于持久离线下载。
- TV 添加/移除共用表单并已接入焦点交接；完整遥控输入用户名密码、重扫及移除全过程未逐项验收。手机/平板已点测移除闭环。
- 音轨/字幕/倍速菜单有真实轨道展示，但每一项切换、实际音频/ASS 效果、后台/旋转退出保存、真机 HDR/DV/Atmos、遥控器语音、屏保仍需专门验证。手机是复用平板镜像临时调整尺寸，并非真实手机。
- 继承的 Room v1 数据库仍未增加后台持久扫描/播放事件发件箱；不要宣称覆盖 Mac 所有重启/失败恢复语义。没有宣称与 Infuse 功能完全等效。

公开 API 依据：[TVmaze](https://www.tvmaze.com/api)、[TMDB Movie Search](https://developer.themoviedb.org/reference/search-movie)。只参考公开资料。
