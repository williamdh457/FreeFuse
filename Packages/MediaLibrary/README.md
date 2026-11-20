# MediaLibrary

FreeFuse 的媒体库层（独立 Swift Package，`swift-tools 6.0`，macOS 15+，Swift 6 严格并发）。
负责：扫描本地目录 → 识别电影/剧集/附加内容 → 合并多版本 → 抓取元数据和海报 → 给 SwiftUI 提供可观察的查询与操作。
界面和播放器不在本包范围内。

唯一依赖：[GRDB.swift](https://github.com/groue/GRDB.swift) 7.x。

```bash
swift build
swift test                      # 全部离线可跑；TVmaze 联网冒烟测试没网时自动跳过
FREEFUSE_OFFLINE=1 swift test   # 彻底不发网络请求
```

## 快速上手

```swift
import MediaLibrary

let db = try LibraryDatabase(url: LibraryDatabase.defaultURL())   // ~/Library/Application Support/FreeFuse/Library.sqlite
let store = LibraryStore(database: db)

// 元数据：没有 TMDB Key 时 = NFO → TVmaze(剧集) → 文件名
let tmdbKey: String? = loadFromKeychain()                            // 由调用方提供，包内不硬编码
let pipeline = MetadataPipeline.standard(tmdb: tmdbKey.map(TMDBCredential.init), language: "zh-CN")
let metadata = MetadataManager(database: db, pipeline: pipeline, artworkCache: ArtworkCache())

let scanner = LibraryScanner(database: db, metadata: metadata)       // 默认用 /opt/homebrew/bin/ffprobe
let movies = try await scanner.addLocalSource(name: "电影", path: "/Volumes/NAS/Movies")
for await p in scanner.scan(sourceID: movies.id!) {
    print(p.phase, p.processed, "/", p.total)                       // .enumerating → .probing → .linking → .metadata → .finished
}

// SwiftUI：ValueObservation 或 AsyncStream
for await rows in store.stream(store.observeContinueWatching()) { … }
```

## 模块与公开 API

### 数据库 `LibraryDatabase`

| API | 说明 |
| --- | --- |
| `init(url:)` / `init(writer:)` / `.inMemory()` | 打开并自动迁移（文件用 `DatabasePool`，内存用 `DatabaseQueue`） |
| `writer` / `reader` | 底层 GRDB 连接，可直接写 GRDB 查询 |
| `defaultURL()` | `~/Library/Application Support/FreeFuse/Library.sqlite` |

表（迁移 `v1`）：`source`、`media_file`（相对路径/URL、size、mtime、时长、宽高、`hdrType`、编码、`isMissing`）、`movie`、`series`、`season`、`episode`、
`file_link`（作品↔文件多对多，`versionLabel`、`isPrimary`，表示多版本 / 一文件多集）、`extra`、`person`、`credit`、`genre` + `movie_genre` / `series_genre`、
`playback_state`（position、duration、isWatched、playCount、lastPlayedAt）、`favorite`、`collection` / `collection_item`、`playlist` / `playlist_item`，
以及 FTS5 虚表 `search_index`（片名、原名、演职员；中日韩文字按单字建索引，支持子串搜索）。

所有模型都是 `struct`，实现 `Codable, FetchableRecord, PersistableRecord, Sendable, Hashable`，列名与属性同名（camelCase）。
新插入记录用 `insertAndFetch(db)` 拿回带 `id` 的副本。多态引用统一用 `MediaItemRef`（`.movie(id)` / `.series(id)` / `.episode(id)`）。

### 文件名解析 `FilenameParser`

```swift
let p = FilenameParser.parse(path: "TV Shows/黑镜/第1季/黑镜 第1季 第2集.mp4")
// p.kind == .episode, p.title == "黑镜", p.season == 1, p.episode == 2
```

`ParsedMedia`：`kind`（movie/episode/extra）、`title`、`year`、`season`、`episode`、`episodeEnd`（`episodes` 给出完整集数组）、`episodeTitle`、
`versionLabel`、`edition`、`resolution`、`tmdbID`、`imdbID`、`extraKind`、`ownerTitle` / `ownerYear` / `ownerIsSeries`（附加内容所属作品）、`alternateTitle`（中英双名的英文部分）。

支持：`Title (Year)`、`Title [Year]`、场景命名 `Title.Year.1080p.BluRay.x264-GRP`、`S01E02` / `s1e2` / `1x02`、`S01E01-E03` / `S01E01E02`、
`第1季 第2集`、`第1季/第02集`、`第十二集`、`第3-4集`、`EP02`、季目录内的 `02.mkv` / `[组] 剧名 - 07 [1080p]`、`{tmdb-123}` / `[tmdbid-123]` / `[imdbid-tt0133093]`（文件名或任一上级目录）、
` - 2160p` / ` - Director's Cut` 版本后缀、`{edition-…}`、Director's Cut / Extended / Theatrical / Remastered / 导演剪辑版 / 加长版 等版本、
目录结构推断（`剧名/Season 01/`、`剧名/第1季/`、`剧名 第二季/`、`Breaking.Bad.S01.1080p/`、`Specials`）、
附加内容目录（`Extras`、`Featurettes`、`Trailers`、`Behind The Scenes`、`Deleted Scenes`、`Interviews`、`花絮`、`预告片`、`幕后`…，以及 `Inception (2010) Extras/` 这种后缀目录和 Plex 的 `-trailer` 文件后缀），
去掉 `[阳光电影…]`、`【高清】` 之类前缀以及 `中英双字`、`国粤双语` 等标签。

另有 `FilenameParser.isVideoFile(_:)`、`videoExtensions`，以及 `TitleNormalizer.matchKey(title:year:)`（合并版本用的归一化键）/ `sortTitle(_:)`。

### 扫描 `LibraryScanner`（actor）

| API | 说明 |
| --- | --- |
| `init(database:prober:metadata:probeConcurrency:)` | `prober` 默认 `FFProbeMediaProber()`；传入 `MetadataManager` 则扫描后自动给新作品抓元数据 |
| `addLocalSource(name:path:)` | 注册本地目录（同路径重复调用返回已有 source） |
| `scan(sourceID:) -> AsyncStream<ScanProgress>` | 推进度；最后一条是 `.finished`（带 `ScanSummary`）或 `.failed`；取消消费任务即取消扫描 |
| `scanAndWait(sourceID:progress:) -> ScanSummary` | 同上的 async 版本 |

行为：递归扫描；size+mtime 不变就不再 probe；文件消失 → `isMissing = true`（播放记录保留，列表默认隐藏，文件回来自动恢复）；
目录里有 `.ignore`（或 `.nomedia` / `.plexignore`）就跳过整个目录；跳过隐藏文件、`@eaDir`、`#recycle` 等 NAS 目录和 `sample` 文件。
同一部电影的多个文件（同 TMDB/IMDb ID 或同「归一化片名+年份」）挂到同一个 `movie` 下的多个 `file_link`，版本标签取文件名后缀，没有时按分辨率/HDR 生成（如 `2160p HDR10`）。

`MediaProber` 协议：`probe(url:) async throws -> ProbeResult`（时长、宽高、视频/音频编码、声道、容器、码率、`colorTransfer`、`hdrType`）。
`FFProbeMediaProber` 调用 `ffprobe -of json -show_format -show_streams`，按 `color_transfer`（`smpte2084` → HDR10、`arib-std-b67` → HLG）、
DOVI side data / `dvh1` 标签（→ Dolby Vision）、HDR10+ side data 判断 HDR 类型；`FFProbeMediaProber.parse(json:)` 可单独用。

### 元数据

| 类型 | 说明 |
| --- | --- |
| `MetadataProvider` 协议 | `movieMetadata(for:)`、`seriesMetadata(for:)`、`search(_:kind:year:)`，都有「不支持」的默认实现 |
| `NFOProvider` | Kodi `movie.nfo` / `<同名>.nfo` / `tvshow.nfo` / 分集 nfo（含只有 URL 的 nfo），本地 `poster.jpg`、`folder.jpg`、`fanart.jpg`、`<同名>-poster.jpg`、`season01-poster.jpg`、`<同名>-thumb.jpg`。通用文件名只在「这个目录只有这部片」时才采用 |
| `TMDBProvider` | `TMDBCredential.apiKey`（v3，`api_key` 参数）或 `.bearerToken`（v4，`Authorization: Bearer`），`TMDBCredential("…")` 自动识别；用 `search/movie`、`search/tv`、`movie/{id}?append_to_response=credits,images`、`tv/{id}`、`tv/{id}/season/{n}`、`find/{imdb}`；`language` 可配 |
| `TVmazeProvider` | 免 Key，仅剧集（按名字 / IMDb 查找，带分集和演员） |
| `FilenameMetadataProvider` | 兜底：文件名里的片名和年份 |
| `MetadataPipeline` | 按顺序合并各提供者的结果，前面的 ID 会传给后面；结果完整（标题+简介+海报，剧集还要分集标题）就停。`.standard(tmdb:language:http:)` = NFO → TMDB（有 Key 才加）→ TVmaze → 文件名；`.offline` = NFO → 文件名。提供者报错只记录、不中断 |
| `MetadataManager`（actor） | `refreshMovie(id:)`、`refreshSeries(id:)`、`refreshUnmatched()`；**重新匹配**：`searchCandidates(_:kind:year:) -> [MetadataCandidate]`，选中后 `apply(_:to:)` 写库并锁定 ID。写库时同步类型、演职员、TMDB 合集（自动建 `collection`）、FTS；如果新 ID 已属于另一条目，会把两者合并（版本、附加内容、播放记录一并迁移） |
| `ArtworkCache`（actor） | 下载到 `~/Library/Caches/FreeFuse/artwork/<sha256(url)>.<ext>`，同一 URL 并发只下载一次；`localURL(for:)`、`cachedFileURL(for:)`、`diskUsage()`、`removeAll()` |
| `HTTPClient` 协议 | 默认 `URLSessionHTTPClient`；测试里换成读 fixture 的桩 |

### 查询与操作 `LibraryStore`

每个列表都有 `observeX(…) -> LibraryObservation<T>`（即 `ValueObservation<ValueReducers.Fetch<T>>`）和一次性的 `x(…) async throws -> T`；
`stream(_:)` 把任意 observation 变成 `AsyncStream<T>`。默认只返回至少有一个可用（未缺失）文件的作品。

| 分类 | API |
| --- | --- |
| 首页 | `continueWatching(limit:)`（进行中的电影/分集 + 看完一集后的「下一集」，`isUpNext`）、`recentlyAddedMovies`、`recentlyAddedSeries`、`unwatchedMovies`、`unwatchedSeries`、`dailyPicks(count:date:)`（以日期为随机种子，当天稳定） |
| 电影 | `movies(filter:sort:ascending:)`；`MovieFilter(genre:decade:rating:resolution:watched:includeUnavailable:)`，`Decade` = 1940s…2010s、2020+（1940s 含更早），`RatingBand` = <5、5–6 … 9+，`ResolutionClass` = SD/HD/FHD/4K，`WatchedFilter`；`MovieSort` = `.title` / `.dateAdded` / `.releaseDate`；`movieGenres()`、`movieDetail(id:)`（版本、附加内容、类型、演职员、播放状态、收藏、所属合集） |
| 剧集 | `allSeries()`、`seriesDetail(id:)`、`seasons(seriesID:)`（含已看集数）、`episodes(seriesID:season:)`（含播放状态和版本） |
| 播放 | `versions(of:)`（最佳版本在前）、`playbackState(for:)`、`updatePlaybackProgress(_:position:duration:mediaFileID:at:)`（≥ 90% 自动算看过并清零进度）、`setWatched(_:watched:)`（电影/分集/整部剧）、`setSeasonWatched(seriesID:season:watched:)` |
| 搜索 | `search(_:limit:)` / `observeSearch` — FTS5，前缀匹配，按片名 > 原名 > 演职员加权排序；输入会被安全转义 |
| 收藏 | `setFavorite(_:_:)`、`isFavorite(_:)`、`favorites()` |
| 合集 | `createCollection(name:overview:)`、`updateCollection(id:name:overview:)`、`deleteCollection(id:)`、`addToCollection(_:collectionID:)`、`removeFromCollection(_:collectionID:)`、`collections()`、`collectionItems(collectionID:)` |
| 播放列表 | `createPlaylist(name:)`、`renamePlaylist(id:name:)`、`deletePlaylist(id:)`、`addToPlaylist(_:playlistID:)`（加整部剧会按顺序展开成分集）、`removePlaylistEntry(id:)`、`movePlaylistEntry(playlistID:from:to:)`、`playlists()`、`playlistEntries(playlistID:)` |
| 维护 | `counts()`、`sources()`、`purgeMissingFiles()`、`removeSource(id:)` |

## 测试

- `FilenameParserTests`：57 个路径样例（其中 14 个中文命名）以及边界情况。
- `ScannerTests`：用 `Samples/Movies` 和 `Samples/TV Shows`（两个 source）做集成测试，得到 4 部电影（Matrix 两个版本合并）、2 部剧、5 集、1 个附加内容，Dune 识别为 HDR10/4K；另有增量扫描、缺失/恢复、`.ignore`、进度流、多集文件、ffprobe JSON / HDR 判断。
- `MetadataTests`：TMDB / TVmaze 响应用 `Tests/MediaLibraryTests/Fixtures/*.json` 离线解码；NFO、管道顺序、海报缓存、重新匹配、重复条目合并；TVmaze 真实联网冒烟测试（没网时跳过）。
- `StoreTests`：继续观看/下一集、90% 规则、首页各行、筛选排序、FTS（含中文）、收藏/合集/播放列表、ValueObservation 推送。

注意：`Samples/Engine/` 放的是播放内核用的测试片段，不是媒体，所以测试没有把整个 `Samples/` 当成一个 source 扫描。
