import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Single-episode page for Plex / Emby / Jellyfin items (tap the text under a server episode card).
struct ServerEpisodeView: View {
    let connectionID: UUID
    let item: ServerItem
    @EnvironmentObject var model: AppModel
    @State private var current: ServerItem?
    @State private var show: ServerItem?
    @State private var siblings: [ServerItem] = []
    @State private var version: String?
    @State private var libraryRef: MediaItemRef?
    @State private var isFavorite = false

    var body: some View {
        let e = model.serverItemForProfile(current ?? item)
        let resuming = !e.isPlayed && e.playbackPosition > 5
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PrePlayHero(backdrop: e.backdropURL.map { .server($0, connectionID: connectionID) } ?? show?.backdropURL.map { .server($0, connectionID: connectionID) },
                            wash: .server(show?.posterURL ?? e.posterURL, connectionID: connectionID),
                            title: e.seriesTitle ?? show?.title ?? e.title,
                            heading: heading(e), facts: facts(e), badges: badges(e), overview: e.overview,
                            ratings: (model.prefs.showsRatings(series: true) && model.prefs.allowsRating("tmdb")) ? (e.rating.map { [HeroRating(source: "评分", value: String(format: "%.1f", $0))] } ?? []) : [],
                            playTitle: resuming ? "继续播放" : "播放", playDetail: resuming ? formatTime(e.playbackPosition) : nil,
                            progress: resuming ? e.duration.map { e.playbackPosition / max($0, 1) } : nil,
                            spoiler: model.prefs.hideSpoilers && !e.isPlayed && !resuming,
                            restart: resuming ? { play(e, start: 0) } : nil,
                            play: { play(e, start: nil) }) {
                    if e.isPlayable {
                        CircleButton(symbol: "arrow.down.circle", help: "下载到本机") {
                            model.downloadServer(connectionID, e, versionID: version)
                        }
                    }
                    if model.usesServerWatchState {
                        CircleButton(symbol: "eye", help: e.isPlayed ? "标为未观看" : "标为已观看", active: e.isPlayed) {
                            Task {
                                await model.markServerPlayed(e, connectionID: connectionID)
                                await reload()
                            }
                        }
                    }
                    if let libraryRef {
                        CircleMenu(symbol: "plus", help: "添加到收藏或播放列表") {
                            Text("添加到")
                            AddToMenuContent(ref: libraryRef, isFavorite: isFavorite)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 30) {
                    if let show {
                        Button {
                            if model.path.count >= 2, case .serverItem(let cid, let s) = model.path[model.path.count - 2],
                               cid == connectionID, s.id == show.id {
                                model.path.removeLast()
                            } else {
                                model.path.append(.serverItem(connectionID, show))
                            }
                        } label: {
                            Label("前往「\(show.title)」全部剧集", systemImage: "rectangle.stack")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 14).padding(.vertical, 7).background(Color.primary.opacity(0.07), in: Capsule())
                        }.buttonStyle(.plain)
                    }
                    if e.versions.count > 1 {
                        VStack(alignment: .leading, spacing: 10) {
                            SectionHeader(title: "版本")
                            PillPicker(options: e.versions.map { ($0.id, versionLabel($0)) },
                                       selection: Binding<String?>(get: { version ?? e.versions.first?.id }, set: { version = $0 }))
                        }
                    }
                    if let v = e.versions.first(where: { $0.id == version }) ?? e.versions.first { info(v, e) }
                }
                .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .heroPageChrome()
        .navigationTitle(heading(e) ?? e.title)
        .task(id: "\(item.id)-\(model.refreshToken)") {
            await reload()
            libraryRef = try? await model.backend.libraryItem(connectionID: connectionID, serverItemID: item.id)
            if let ref = libraryRef { isFavorite = (try? await model.store.isFavorite(ref)) ?? false }
        }
    }

    private func reload() async {
        guard let server = try? await model.backend.server(connectionID: connectionID) else { return }
        if let fresh = try? await server.item(id: item.id) { current = fresh }
        if show == nil, let sid = item.seriesID { show = try? await server.item(id: sid) }
        if siblings.isEmpty, let sid = item.seriesID, let season = item.seasonID {
            siblings = (try? await server.episodes(ofShow: sid, season: season)) ?? []
        }
    }

    private func play(_ e: ServerItem, start: Double?) {
        let rest = siblings.drop(while: { $0.id != e.id }).dropFirst().map { QueueItem.server(connectionID, $0) }
        var chosen = e
        if let version, let idx = chosen.versions.firstIndex(where: { $0.id == version }), idx > 0 {
            let v = chosen.versions.remove(at: idx)
            chosen.versions.insert(v, at: 0)
        }
        model.playServer(connectionID, chosen, startOverride: start, queue: Array(rest))
    }

    private func heading(_ e: ServerItem) -> String? {
        let code = [e.seasonNumber.map { "S\($0)" }, e.episodeNumber.map { "E\($0)" }].compactMap { $0 }.joined(separator: " • ")
        return code.isEmpty ? e.title : code + " - " + e.title
    }

    private func facts(_ e: ServerItem) -> [String] {
        var f: [String] = []
        if let d = e.duration, let r = formatRuntime(minutes: max(1, Int(d / 60))) { f.append(r) }
        if let p = e.premiereDate { f.append(p.formatted(date: .abbreviated, time: .omitted)) }
        if let r = e.officialRating { f.append(r) }
        return f
    }

    private func badges(_ e: ServerItem) -> [String] {
        guard let v = e.versions.first(where: { $0.id == version }) ?? e.versions.first else { return [] }
        var b: [String] = []
        if let w = v.width { b.append(w >= 3200 ? "4K" : w >= 1900 ? "1080p" : w >= 1200 ? "720p" : "SD") }
        if let a = v.audioCodec { b.append(a.uppercased()) }
        return b
    }

    private func versionLabel(_ v: ServerMediaVersion) -> String {
        v.name ?? [v.width.map { "\($0)p" }, v.videoCodec?.uppercased()].compactMap { $0 }.joined(separator: " ")
    }

    private func info(_ v: ServerMediaVersion, _ e: ServerItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "文件信息")
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                row("文件", v.path.map { ($0 as NSString).lastPathComponent })
                row("容器", v.container?.uppercased())
                row("视频", [v.videoCodec?.uppercased(), v.width.flatMap { w in v.height.map { "\(w)×\($0)" } }].compactMap { $0 }.joined(separator: " · "))
                row("音频", v.audioCodec?.uppercased())
                row("码率", v.bitrate.map { String(format: "%.1f Mbps", Double($0) / 1_000_000) })
                row("时长", e.duration.map(formatTime))
                row("大小", v.size.map { formatBytes($0) })
                row("字幕", v.subtitleStreams.isEmpty ? nil : "\(v.subtitleStreams.count) 条外挂")
            }
            .font(.system(size: 13))
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder private func row(_ k: String, _ v: String?) -> some View {
        if let v, !v.isEmpty { GridRow { Text(k).foregroundStyle(.secondary); Text(v).textSelection(.enabled) } }
    }
}
