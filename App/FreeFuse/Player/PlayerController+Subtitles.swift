import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources
import SwiftUI

/// Online subtitles (OpenSubtitles) and audio-based subtitle sync — Infuse "Search for subtitles" + "Sync subtitles".
extension PlayerController {

    // MARK: Online search

    /// Builds the search from what the library / server already knows, falling back to the file name.
    func subtitleQuery() async -> SubtitleSearchQuery? {
        let languages = OpenSubtitlesClient.languageCodes(from: prefs.preferredSubtitleLanguages)
        var q: SubtitleSearchQuery?
        switch current {
        case .library(.movie(let id), _, _)?:
            if let d = try? await model?.store.movieDetail(id: id) {
                q = SubtitleSearchQuery(title: d.movie.title, year: d.movie.year, imdbID: d.movie.imdbID, tmdbID: d.movie.tmdbID, languages: languages)
            }
        case .library(.episode(let id), _, _)?:
            let pair = try? await model?.store.database.reader.read { db -> (Episode, Series)? in
                guard let e = try Episode.fetchOne(db, key: id), let s = try Series.fetchOne(db, key: e.seriesID) else { return nil }
                return (e, s)
            }
            if let (e, s) = pair {
                q = SubtitleSearchQuery(title: s.title, season: e.seasonNumber, episode: e.episodeNumber, imdbID: s.imdbID, tmdbID: s.tmdbID, languages: languages)
            }
        case .server(_, let si)?:
            if si.kind == .episode {
                q = SubtitleSearchQuery(title: si.seriesTitle ?? si.title, season: si.seasonNumber, episode: si.episodeNumber, languages: languages)
            } else {
                q = SubtitleSearchQuery(title: si.title, year: si.year, imdbID: si.imdbID, tmdbID: si.tmdbID, languages: languages)
            }
        case .entry(_, let e)?: q = Self.query(fromPath: e.path, languages: languages)
        case .url(let u, _)?: q = Self.query(fromPath: u.path, languages: languages)
        case .download(let item)?:
            switch item.libraryRef {
            case .movie(let id):
                if let d = try? await model?.store.movieDetail(id: id) {
                    q = SubtitleSearchQuery(title: d.movie.title, year: d.movie.year, imdbID: d.movie.imdbID, tmdbID: d.movie.tmdbID, languages: languages)
                }
            case .episode(let id):
                let pair = try? await model?.store.database.reader.read { db -> (Episode, Series)? in
                    guard let e = try Episode.fetchOne(db, key: id), let s = try Series.fetchOne(db, key: e.seriesID) else { return nil }
                    return (e, s)
                }
                if let (e, s) = pair {
                    q = SubtitleSearchQuery(title: s.title, season: e.seasonNumber, episode: e.episodeNumber, imdbID: s.imdbID, tmdbID: s.tmdbID, languages: languages)
                }
            case nil:
                q = Self.query(fromPath: item.fileName, languages: languages)
            }
        default: break
        }
        if q == nil, let s = session { q = Self.query(fromPath: await s.currentPlayable.url.path, languages: languages) }
        // Exact-file hash when the bytes are local (local folders, mounted SMB).
        if let s = session, q != nil {
            let url = await s.currentPlayable.url
            if url.isFileURL { q!.movieHash = await Task.detached { try? OpenSubtitlesClient.movieHash(fileAt: url) }.value }
        }
        return q
    }

    static func query(fromPath path: String, languages: [String]) -> SubtitleSearchQuery {
        let p = FilenameParser.parse(path: path)
        return SubtitleSearchQuery(title: p.title, year: p.year, season: p.season, episode: p.episode,
                                   imdbID: p.imdbID, tmdbID: p.tmdbID, languages: languages)
    }

    func searchOnlineSubtitles() {
        guard !onlineBusy else { return }
        let client = host.openSubtitlesClient()
        let others = SubtitleSearchProvider.allCases.compactMap { AdditionalSubtitleSearch(provider: $0) }
        guard client != nil || !others.isEmpty else { onlineStatus = "请先在设置 › 通用配置在线字幕源"; return }
        let epoch = playbackEpoch
        onlineSubtitles = []; providerSubtitles = []
        onlineBusy = true; onlineStatus = "正在搜索在线字幕…"
        Task {
            defer { if epoch == playbackEpoch { onlineBusy = false } }
            let query = await subtitleQuery()
            guard epoch == playbackEpoch else { return }
            guard let query else { onlineStatus = "无法确定影片信息"; return }
            async let openResult: ([OnlineSubtitle], String?) = Self.searchOpenSubtitles(client, query: query)
            let otherResults = await withTaskGroup(of: (SubtitleSearchProvider, [ProviderSubtitle], String?).self) { group in
                for provider in others {
                    group.addTask {
                        do { return (provider.provider, try await provider.search(query), nil) }
                        catch { return (provider.provider, [], error.localizedDescription) }
                    }
                }
                var collected: [(SubtitleSearchProvider, [ProviderSubtitle], String?)] = []
                for await result in group { collected.append(result) }
                return collected.sorted { $0.0.rawValue < $1.0.rawValue }
            }
            let (open, openError) = await openResult
            guard epoch == playbackEpoch else { return }
            onlineSubtitles = open
            providerSubtitles = otherResults.flatMap { $0.1 }
            let count = open.count + providerSubtitles.count
            let summary = count == 0 ? "没有找到「\(query.title)」的字幕" : "找到 \(count) 个字幕"
            let errors = ([openError] + otherResults.map { $0.2 }).compactMap { $0 }
            onlineStatus = ([summary] + errors).joined(separator: " · ")
        }
    }

    private nonisolated static func searchOpenSubtitles(_ client: OpenSubtitlesClient?, query: SubtitleSearchQuery) async -> ([OnlineSubtitle], String?) {
        guard let client else { return ([], nil) }
        do { return (try await client.search(query), nil) }
        catch { return ([], error.localizedDescription) }
    }

    func downloadProviderSubtitle(_ sub: ProviderSubtitle) {
        guard !onlineBusy, let client = AdditionalSubtitleSearch(provider: sub.provider) else { return }
        let epoch = playbackEpoch
        onlineBusy = true; onlineStatus = "正在从 \(sub.provider.title) 下载…"
        Task {
            defer { if epoch == playbackEpoch { onlineBusy = false } }
            do {
                let file = try await client.download(sub)
                guard epoch == playbackEpoch else { return }
                markDownloadedSubtitle(path: file.path)
                subtitleOptions.removeAll { $0.source == .external(file.path) }
                subtitleOptions.insert(TrackOption(id: "x\(file.path)", title: sub.fileName ?? sub.title,
                                                  detail: sub.provider.title, source: .external(file.path), audioIndex: nil,
                                                  origin: .autoDownloaded), at: 0)
                let displayName = sub.fileName ?? sub.title
                let providerID = sub.id
                selectSubtitle(.external(file.path)) { [weak self] ok, err in
                    guard let self, epoch == self.playbackEpoch else { return }
                    if ok {
                        self.selectedProviderSubtitleID = providerID
                        self.setSubtitleDelay(0)
                        self.onlineStatus = "已加载：\(displayName)"
                    } else {
                        self.onlineStatus = "无法加载下载的字幕" + (err.map { "：\($0)" } ?? "")
                    }
                }
            } catch {
                if epoch == playbackEpoch { onlineStatus = error.localizedDescription }
            }
        }
    }

    func downloadOnlineSubtitle(_ sub: OnlineSubtitle, autoSync: Bool = false) {
        guard !onlineBusy, let client = host.openSubtitlesClient() else { return }
        let epoch = playbackEpoch
        onlineBusy = true; onlineStatus = "正在下载 \(sub.fileName)…"
        Task {
            defer { if epoch == playbackEpoch { onlineBusy = false } }
            do {
                let file = try await client.download(sub)
                guard epoch == playbackEpoch else { return }
                markDownloadedSubtitle(path: file.path)
                let title = "\(Self.languageName(sub.language)) · \(sub.release.isEmpty ? sub.fileName : sub.release)"
                subtitleOptions.removeAll { $0.source == .external(file.path) }
                subtitleOptions.insert(TrackOption(id: "x\(file.path)", title: title, detail: "OpenSubtitles\(sub.hashMatch ? " · 文件匹配" : "")",
                                                   source: .external(file.path), audioIndex: nil,
                                                   origin: .autoDownloaded), at: 0)
                let langLabel = Self.languageName(sub.language)
                let hashMatch = sub.hashMatch
                selectSubtitle(.external(file.path)) { [weak self] ok, err in
                    guard let self, epoch == self.playbackEpoch else { return }
                    if ok {
                        self.setSubtitleDelay(0)
                        self.onlineStatus = "已加载：\(title)"
                        self.showToast("已加载在线字幕：\(langLabel)")
                        if autoSync && !hashMatch { self.autoSyncSubtitles(window: 600) }
                    } else {
                        let msg = "无法加载下载的字幕" + (err.map { "：\($0)" } ?? "")
                        self.onlineStatus = msg
                        self.showToast(msg)
                    }
                }
            } catch { if epoch == playbackEpoch { onlineStatus = AppModel.describe(error); showToast(AppModel.describe(error)) } }
        }
    }

    /// Infuse "automatically download subtitles": only when nothing in a preferred language is available.
    func autoFetchSubtitlesIfNeeded() {
        let prefs = prefs
        guard prefs.downloadSubtitles, prefs.subtitleAuto != .off, host.openSubtitlesClient() != nil,
              let info = engine?.info, externalSubtitlePath == nil else { return }
        let wanted = prefs.preferredSubtitleLanguages
        let hasPreferred = info.subtitleStreams.contains { s in
            guard let l = s.language?.lowercased(), !Self.isForcedTrack(s) else { return false }
            return wanted.contains { l.hasPrefix($0) || $0.hasPrefix(l) }
        }
        guard !hasPreferred else { return }
        let epoch = playbackEpoch
        Task {
            guard let client = host.openSubtitlesClient(), let q = await subtitleQuery() else { return }
            guard let best = try? await client.search(q).first, epoch == playbackEpoch else { return }
            downloadOnlineSubtitle(best, autoSync: true)
        }
    }

    static func languageName(_ code: String) -> String {
        switch code.lowercased() {
        case "zh-cn": "简体中文"; case "zh-tw": "繁體中文"; case "en": "英语"; case "ja": "日语"; case "ko": "韩语"
        default: Languages.name(for: code)
        }
    }

    // MARK: Sync

    /// Aligns the current external subtitle file with detected speech and applies the delay.
    /// `window` limits how much audio is analysed (seconds from the start).
    func autoSyncSubtitles(window: Double = 900) {
        guard let path = externalSubtitlePath, case .external? = selectedSubtitle else {
            syncStatus = "自动同步需要外挂或在线字幕（内嵌字幕通常已与视频同步）"; return
        }
        guard let s = session else { return }
        syncToken?.cancel(); syncTask?.cancel()
        let token = CancellationToken(); syncToken = token
        let audio = engine?.tracks.audio
        syncBusy = true; syncStatus = "正在分析音轨…"
        syncTask = Task {
            let req = await s.currentPlayable.openRequest()
            let result: Result<SubtitleAligner.Result?, Error> = await Task.detached(priority: .utility) {
                do {
                    let cues = try SubtitleFileParser.cues(fromFile: path)
                    var opts = req.options; opts.cacheMB = 16
                    let speech = try SpeechActivity.extract(url: req.url, options: opts, audioStream: audio, maxSeconds: window,
                                                            cancellation: token) { p in
                        Task { @MainActor [weak self] in if self?.syncBusy == true { self?.syncStatus = "正在分析音轨… \(Int(p * 100))%" } }
                    }
                    return .success(SubtitleAligner.align(speech: speech, cues: cues))
                } catch { return .failure(error) }
            }.value
            guard !token.isCancelled else { return }
            syncBusy = false
            switch result {
            case .success(let r?):
                if r.confidence > r.baseline + 0.02 && abs(r.delay) >= 0.05 {
                    setSubtitleDelay(r.delay)
                    syncStatus = String(format: "已同步：字幕%@ %.2f 秒（匹配度 %.0f%% → %.0f%%）", r.delay > 0 ? "推迟" : "提前", abs(r.delay), r.baseline * 100, r.confidence * 100)
                } else {
                    syncStatus = String(format: "字幕已与音轨对齐（匹配度 %.0f%%）", r.baseline * 100)
                }
                showToast(syncStatus!)
            case .success(nil): syncStatus = "字幕或音轨内容不足，无法自动同步"
            case .failure(let e): syncStatus = "自动同步失败：\(AppModel.describe(e))"
            }
        }
    }

    func cancelSync() { syncToken?.cancel(); syncTask?.cancel(); syncBusy = false; syncStatus = nil }

    func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
            guard self?.toast == text else { return }
            withAnimation { self?.toast = nil }
        }
    }
}
