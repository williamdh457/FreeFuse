# MediaSources

FreeFuse 的网络来源层：本地文件夹、SMB、WebDAV，以及 Jellyfin / Emby / Plex 的 Direct Mode。
这里只负责浏览、认证、生成可播放的 URL 和请求头、上报播放进度、下载。界面和播放不在这个包里：FuseCore 拿到 `PlayableItem` 后，用里面的 `url` 和 `headers` 打开流。

- swift-tools 6.0，macOS 15+，Swift 6 严格并发；
- 不依赖任何第三方库，只链接 Foundation、Security、Network、NetFS 和 CryptoKit；
- 不开沙盒（SMB 挂载走 NetFS）。

```swift
.package(path: "Packages/MediaSources")   // product: "MediaSources"
```

## 核心类型

```swift
public enum SourceKind { case local, smb, webdav, jellyfin, emby, plex }

public protocol MediaSource: AnyObject, Sendable {
    var id: UUID { get }
    var kind: SourceKind { get }
    var displayName: String { get }
    var supportsLibraryMode: Bool { get }          // Jellyfin/Emby/Plex 为 true
    func list(path: String) async throws -> [SourceEntry]   // "/" 是根目录
    func playable(for entry: SourceEntry) async throws -> PlayableItem
    func testConnection() async throws
}

public struct SourceEntry {         // name, isDirectory, size, modified, path（来源内的相对路径，以 "/" 开头，不做百分号编码）
    var isVideo: Bool; var isSubtitle: Bool
}

public struct PlayableItem {
    var url: URL                    // file:// 或 http(s)://
    var headers: [String: String]   // 每次 Range 请求都要带上
    var externalSubtitles: [URL]    // 同目录的外挂字幕（Movie.srt、Movie.en.srt…），或服务器提供的外挂字幕
    var authentication: PlaybackAuthentication?  // .basic / .digest(user:password:)，用于播放器自己应答 401 质询
    var title: String?
    var itemID: String?; var mediaSourceID: String?; var resumePosition: Double?   // 媒体服务器才有
}
```

`playable(for:)` 定义成 `async throws`，因为 WebDAV 和 SMB 要先列一次同目录才能找到外挂字幕，SMB 还可能需要先挂载。

错误统一用 `MediaSourceError` 表示：`.authenticationFailed`、`.notFound`、`.httpStatus(code, body)`、`.mountFailed(errno)`、`.decoding`、`.keychain(OSStatus)` 等。

## 各来源

| 类型 | 说明 |
|---|---|
| `LocalSource(rootURL:)` | 普通文件夹；跳过隐藏文件、`@eaDir`、`#recycle` |
| `SMBSource(host:port:share:username:password:mountPoint:)` (actor) | 用 `NetFSMountURLSync` 挂载 `smb://user@host:port/share`，挂到 `/Volumes/<share>`，或者挂到 `mountPoint` 指定的位置（`kNetFSMountAtMountDirKey`，挂载点会先解析符号链接，否则 NetFS 会返回 ELOOP）。如果已经有同一个共享的 smbfs 挂载，就直接复用。遇到断线（ENOTCONN/EIO/ESTALE…）或挂载点消失时，会自动重新挂载一次。也提供 `mount()` 和 `unmount(force:)`。`playable` 返回 `file://` URL |
| `WebDAVSource(baseURL:username:password:authScheme:)` | 发 `PROPFIND Depth: 1`，XML 用自己写的 SAX 解析器 `WebDAVXMLParser` 解析（命名空间前缀随意、propstat 可以拆开、非 200 的 propstat 会被忽略；已经测过 Apache、nginx、IIS、Nextcloud、wsgidav）。`authScheme` 可以是 `.automatic`（按 401 质询选择，优先 Digest）、`.basic`、`.digest`、`.none`。`playable` 返回直链，`headers["Authorization"]` 里已经算好了（Digest 用的是当前 nonce，nc 会递增），同时 `authentication` 字段让播放器在 nonce 过期时能自己重新应答 |
| `JellyfinSource(serverURL:username:password:flavor: .jellyfin/.emby, keychain:)` (actor) | 用 `/Users/AuthenticateByName` 登录，token 和 userId 存进 Keychain。会同时发 `Authorization: MediaBrowser …` 和 `X-Emby-Authorization`/`X-Emby-Token`，因为 Jellyfin 12 只认前者，Emby 认后者。播放地址是 `/Videos/{id}/stream?static=true&MediaSourceId=…&ApiKey=…&api_key=…`，URL 本身就能播，也可以用请求头认证。收到 401 时会用密码重新登录一次 |
| `PlexSource(serverURL:token:keychain:)` (actor) | 手动填 token，或者走 `PlexAccount` 的 PIN 流程。直连地址是 `{server}{Part.key}?X-Plex-Token=…`。JSON 和 XML 两种响应都能解码（`PlexXML.decode`） |

### Direct Mode（`ServerLibrary`，Jellyfin/Emby/Plex 都实现了）

```swift
func authenticate() async throws
func libraries() async throws -> [ServerLibraryInfo]                 // id, name, kind(.movies/.shows/…), imageURL
func items(in: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem]  // 电影库返回电影，剧集库返回剧
func seasons(ofShow:) / episodes(ofShow:season:) / item(id:)         // item(id:) 带全部版本
func continueWatching(limit:) / search(_:limit:)
func playable(for: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem
func report(_ event: PlaybackEvent /* .start/.progress/.stop */, _ report: PlaybackReport) async throws
func setPlayed(_ played: Bool, itemID: String) async throws
```

- `ServerItem` 包含：`kind`（movie/show/season/episode）、`title`、`overview`、`year`、`rating`（0–10）、`posterURL`、`backdropURL`、`duration`（秒）、series/season 的 id 和编号、`genres`、`isPlayed`、`playbackPosition`（秒）、`unplayedCount`，以及 `versions: [ServerMediaVersion]`。
- 多版本支持：`ServerMediaVersion` 有 `id`、`label`（比如 “2160p HEVC MKV”）、`height`、`size`、编解码器、`partKey`（Plex 专用）、`subtitleStreams`；`ServerMediaVersion.preferred(_:preferredHeight:)` 用来挑一个版本。
- 进度上报：Jellyfin 依次调 `/Sessions/Playing`、`/Sessions/Playing/Progress`、`/Sessions/Playing/Stopped`（位置换算成 ticks，1 秒 = 10⁷ ticks）；Plex 调 `/:/timeline`，参数有 `state=playing|paused|stopped`、`time` 和 `duration`（毫秒），请求头里带 `X-Plex-Session-Identifier`。标记已看/未看：Jellyfin 是 `POST`/`DELETE /Users/{uid}/PlayedItems/{id}`（不行再试 `/UserPlayedItems`），Plex 是 `/:/scrobble` 和 `/:/unscrobble`。
- Jellyfin 另外还有 `nextUp(limit:)`、`logout()`、`publicInfo()`。
- 媒体服务器也实现了 `list(path:)`，可以按文件夹浏览：`/` 列出媒体库，`/<lib>` 列出子项，`/<lib>/<show>` 列出季……路径的最后一段就是 item id。

### Plex 登录

```swift
let account = PlexAccount(client: PlexClientInfo(clientIdentifier: installID))
let pin = try await account.createPin()
NSWorkspace.shared.open(account.authURL(for: pin))      // 用户在 app.plex.tv 上批准
let token = try await account.waitForToken(pin: pin)    // 轮询 /api/v2/pins/{id}
let servers = try await account.servers(token: token)   // /api/v2/resources，本地连接排在前面
await plexSource.setToken(servers[0].accessToken ?? token)
```

## 持久化与凭据

- **`KeychainStore(service:)`**：底层是通用密码条目，`account` 的格式是 `"<source-uuid>/<key>"`，`key` 可以是 `.password`、`.session`（Jellyfin 的 `{token,userID}` JSON）或 `.plexToken`。提供 `setPassword`、`password(for:)`、`setSession`、`session(for:)`、`deleteAll(for:)`、`deleteEverything()`（测试用）。默认用登录钥匙串；签名后的 app 可以传 `useDataProtectionKeychain: true`。
- **`SourceRegistry(fileURL:keychain:)`** (actor)：把 `[SourceConfiguration]` 存在 `~/Library/Application Support/FreeFuse/sources.json`，文件权限 0600，**里面不会出现任何密码或 token**。方法有 `add(_:password:token:)`、`update`、`remove(id:)`（同时删掉对应的 Keychain 条目，SMB 还会卸载）、`move`、`source(id:)`（返回缓存的实例，所以挂载和登录会话可以复用）、`allSources()`、`makeSource(_:keychain:)`。`SourceConfiguration` 有便捷构造方法：`.local`、`.smb`、`.webdav`、`.jellyfin(…, emby:)`、`.plex`。

## 发现

```swift
for await services in Discovery.bonjour() { … }               // NWBrowser 浏览 _smb._tcp、_webdav._tcp、_webdavs._tcp
let list = await Discovery.browseOnce(duration: .seconds(3))
let resolved = try await Discovery.resolve(list[0])           // 得到 host、port；WebDAV 还会给出 url
let jf = await Discovery.jellyfin()                           // UDP 广播到 255.255.255.255:7359，发 "Who is JellyfinServer?"
let one = await Discovery.jellyfin(address: "192.168.1.5")    // 单播探测某一台
```

## 下载

`DownloadManager(directory: ~/Movies/FreeFuse, maxConcurrent: 2)` (actor)：

- `enqueue(_ playable:)` 或 `enqueue(url:headers:fileName:)`；
- `pause(id:)` 用 `cancelByProducingResumeData`，resume data 写到 `<dir>/.freefuse-downloads/<id>.resume`；
- `resume(id:headers:)`、`cancel(id:)`、`remove(id:)`、`items`、`updates()`（`AsyncStream`）、`waitUntilFinished(id:)`。

网络出错时如果有 resume data 也会存下来。队列保存在 `queue.json` 里，**不包含请求头**。所以 app 重启后，未完成的任务会变成 paused：如果有 resume data，可以直接续传（resume data 里自带原始请求）；如果没有，就用 `resume(id:headers:)` 传入新的请求头。文件名重复时自动改名为 `name (1).ext`。

## 测试

```bash
swift test                                  # 离线：PROPFIND 解析（5 种服务器风格）、Digest（RFC 2617/7616 测试向量）、
                                            #       Jellyfin fixture（从 12.4 抓的）、Plex JSON 和 XML、Keychain、Registry
../../scripts/run_test_servers.sh up        # samba :4450、wsgidav :8081(Basic)/:8082(Digest)、jellyfin :8096
FREEFUSE_IT=1 swift test                    # 集成测试：SMB/WebDAV/Jellyfin 列目录、playable、Range 读前 1 MB、
                                            #       进度上报、续播列表、Keychain token、UDP 发现、断点续传下载
```

账号和服务器的细节见 `scripts/test-servers/README.md`。

## 已知限制

- macOS 对同一台 SMB 服务器只开一个会话：已经挂载、或者刚卸载不到 1 秒时，换一套错误的凭据挂载也会成功。
- Digest：只支持 `qop=auth`，不支持 `auth-int`；nonce 过期后（`stale=true`）`WebDAVSource` 会自动重试。对播放器来说，预先算好的头只在当前 nonce 有效期内可用，过期后需要用 `authentication` 字段自己重新应答。
- Emby 的代码路径按 API 文档实现，没有接真实的 Emby 服务器测过；Plex 只有离线 fixture 测试。
- `Discovery.jellyfin()` 发的是受限广播 255.255.255.255，跨网段要用单播地址。

## 服务器播放协商（后端）

`playable(for:version:)` 保留原文件直链行为。新播放会话建议通过 `ServerLibrary.negotiatePlayback(for:version:options:)`，结果 `ServerPlaybackSession` 是临时状态，不能把其中 URL 或 headers 持久化。

```swift
let options = ServerPlaybackOptions(mode: .automatic,
    maxBitrate: 8_000_000, maxHeight: 1080, startTime: 120)
let playback = try await server.negotiatePlayback(for: item, version: selectedVersion, options: options)
// .file: 普通随机读取；.hls: 用支持 HLS 子请求的解封装器，不使用固定字节 Range 缓存。
// 播放报告必须沿用 playback.playSessionID 与 playback.playMethod。
// 关闭、打开失败、切换清晰度/转码 seek 后清理原会话：
try await server.stopPlayback(playback)
```

- `.original` 使用所选版本的原文件，不自动选择其他版本；`.automatic` 结合码率、分辨率及设备解码能力与服务器协商；`.transcode` 禁止原视频复制。码率统一以 bit/s 输入，Plex 内部换算为 kbps。
- Jellyfin/Emby 使用 `POST /Items/{id}/PlaybackInfo` 的 DeviceProfile 与服务器返回的 TranscodingUrl；Plex 使用 universal decision 后生成匹配参数的 HLS start 请求。当前转码目标为通用 H.264/AAC MPEG-TS HLS，不宣称转码保留 Dolby Vision 或 Atmos。
- 返回的 `.requestedStartTime` 是原影片目标位置；转码后的时间戳由播放层归一化，再加原影片偏移做续播/报告。HLS 的 seek/清晰度切换须重新协商，成功替换后停止旧会话。每次新协商独立 session ID，禁止旧清理请求误停新会话。
- `audioStreamIndex` / `subtitleStreamIndex` 是文件流索引。Plex 将其映射成 PMS stream ID；两者不可互换。字幕 `-1` 明确禁用；选择字幕可能让服务器烧录到转码视频。原文件模式的轨道切换交给播放器。
- 新协商结果使用请求头认证，移除 URL 中的 token；服务器返回的流 URL 必须在相同 origin 和反向代理 base path 内。元数据 API 拒绝跨 origin 重定向，防止自定义认证头泄露。
- `stopPlayback` 可重复调用；404 视为已清理。清理请求不继承调用者的取消状态，仍受 HTTP 超时限制；其他网络失败上抛，允许调用者重试。
- 本机离线测试覆盖请求参数、版本与轨道映射、XML/JSON decision、拒绝原因、URL 范围及取消清理；Plex/Emby 真实转码兼容仍须实机服务验收。
- 聚合后端关闭、替换及失败清理时先将编码会话写入独立重试队列，再尝试停止服务器编码。队列仅保存 connectionID/sessionID/playMethod，不保存 URL 或认证；重启后通过 `flushEncoderCleanup()` 或 `flushPlaybackReports()` 重试。强杀进程且尚未来得及登记清理的活动会话仍依赖服务端超时，不能承诺立即释放。

参考依据（2026-11-07）：本机 Infuse 8.5.9 只读字符串存在 `TranscodingQualitySelector`、`PlexTranscodingParameters`、`EmbyPlaybackInfoRequest`、`TranscodeSeekInfo`、Plex decision/start.m3u8 路径和 HLS transcode-target profile。这只能确认分层/协议线索，不能据此还原私有函数算法。协议实现依据官方 [Plex PMS API](https://developer.plex.tv/pms/)、[Jellyfin PlaybackInfo SDK](https://typescript-sdk.jellyfin.org/interfaces/generated-client.MediaInfoApiGetPostedPlaybackInfoRequest.html)、[Emby PlaybackInfo](https://dev.emby.media/reference/RestAPI/MediaInfoService/postItemsByIdPlaybackinfo.html) 与 [清理编码接口](https://dev.emby.media/reference/RestAPI/HlsSegmentService/deleteVideosActiveencodings.html)。
