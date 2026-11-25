import Foundation
import FuseCore
import MediaLibrary

struct RememberedAudio: Codable, Equatable {
    var language: String?
    var title: String?
    var channels: Int
    var relativeIndex: Int
}

enum RememberedSubtitle: Codable, Equatable {
    case off
    case embedded(language: String?, title: String?, forced: Bool, sdh: Bool, relativeIndex: Int)
    case external(path: String)
}

struct TrackMemory: Codable, Equatable {
    var audio: RememberedAudio?
    var subtitle: RememberedSubtitle?
    var updatedAt: Date
}

struct ViewMemory: Codable, Equatable {
    var aspect: String?
    var gravity: String?
    var zoom: Double?
    var verticalShift: Double?
    var horizontalShift: Double?
    var subtitleDelay: Double?
    var audioDelay: Double?
    var userRotation: Int?
    var flipHorizontal: Bool?
    var flipVertical: Bool?
    var cropInsets: VideoCropInsets?
    var stereo3DMode: String?
    var updatedAt: Date
}

struct PlaybackBookmark: Codable, Equatable, Identifiable {
    var id: UUID
    var time: Double
    var note: String
    var createdAt: Date

    init(id: UUID = UUID(), time: Double, note: String, createdAt: Date = Date()) {
        self.id = id
        self.time = time
        self.note = note
        self.createdAt = createdAt
    }
}

private struct PlaybackMemoryStore: Codable {
    var tracks: [String: TrackMemory] = [:]
    var views: [String: ViewMemory] = [:]
    var bookmarks: [String: [PlaybackBookmark]] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try c.decodeIfPresent([String: TrackMemory].self, forKey: .tracks) ?? [:]
        views = try c.decodeIfPresent([String: ViewMemory].self, forKey: .views) ?? [:]
        bookmarks = try c.decodeIfPresent([String: [PlaybackBookmark]].self, forKey: .bookmarks) ?? [:]
    }
}

/// Remembers per-series / per-item audio & subtitle track choices as well as per-item aspect/zoom/shift/delays.
@MainActor
final class PlaybackMemory {
    static let shared = PlaybackMemory()
    private static let defaultsKey = "FreeFusePlaybackMemory.v1"
    private static let maxEntries = 500

    private var store: PlaybackMemoryStore
    private var deletedProfilePrefixes = Set<String>()

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode(PlaybackMemoryStore.self, from: data) {
            store = decoded
        } else {
            store = PlaybackMemoryStore()
        }
    }

    private func save() {
        if !deletedProfilePrefixes.isEmpty {
            store.tracks = store.tracks.filter { key, _ in !deletedProfilePrefixes.contains(where: key.hasPrefix) }
            store.views = store.views.filter { key, _ in !deletedProfilePrefixes.contains(where: key.hasPrefix) }
            store.bookmarks = store.bookmarks.filter { key, _ in !deletedProfilePrefixes.contains(where: key.hasPrefix) }
        }
        if store.tracks.count > Self.maxEntries {
            let trimmed = store.tracks.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxEntries)
            store.tracks = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if store.views.count > Self.maxEntries {
            let trimmed = store.views.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(Self.maxEntries)
            store.views = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(store) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    // MARK: - Keys

    func trackScopeKey(for item: QueueItem, seriesID: Int64?, profileID: Int64) -> String {
        Self.profilePrefix(profileID) + rawTrackScopeKey(for: item, seriesID: seriesID)
    }

    private func rawTrackScopeKey(for item: QueueItem, seriesID: Int64?) -> String {
        switch item {
        case .library(.episode, _, _):
            if let seriesID { return "series:\(seriesID)" }
            return rawItemKey(for: item)
        case .library(.movie(let id), _, _):
            return "movie:\(id)"
        case .library(.series(let id), _, _):
            return "series:\(id)"
        case .server(let connID, let si):
            if si.kind == .episode, let st = si.seriesTitle, !st.isEmpty {
                return "server-series:\(connID.uuidString):\(st)"
            }
            return "server:\(connID.uuidString):\(si.id)"
        case .entry(let sourceID, let e):
            return "entry:\(sourceID.uuidString):\(e.path)"
        case .plugin(let source, let entry):
            return "plugin:\(source.runtime.manifest.id):\(source.descriptor.id):\(entry.id)"
        case .url(let u, _):
            return "url:\(u.standardizedFileURL.path)"
        case .download(let item):
            switch item.libraryRef {
            case .episode(let id):
                if let seriesID { return "series:\(seriesID)" }
                return "episode:\(id)"
            case .movie(let id):
                return "movie:\(id)"
            case nil:
                if let serverKey = item.serverItemKey {
                    let parts = serverKey.split(separator: "|")
                    if parts.count >= 2 { return "server:\(parts[0]):\(parts[1])" }
                }
                if let conn = item.connectionID, let hash = item.sourcePathHash {
                    return "entry-dl:\(conn.uuidString):\(hash)"
                }
                return "download:\(item.id.uuidString)"
            }
        }
    }

    func itemKey(for item: QueueItem, profileID: Int64) -> String {
        Self.profilePrefix(profileID) + rawItemKey(for: item)
    }

    private func rawItemKey(for item: QueueItem) -> String {
        switch item {
        case .library(let ref, _, _):
            switch ref {
            case .movie(let id): return "movie:\(id)"
            case .series(let id): return "series:\(id)"
            case .episode(let id): return "episode:\(id)"
            }
        case .server(let connID, let si):
            return "server:\(connID.uuidString):\(si.id)"
        case .entry(let sourceID, let e):
            return "entry:\(sourceID.uuidString):\(e.path)"
        case .plugin(let source, let entry):
            return "plugin:\(source.runtime.manifest.id):\(source.descriptor.id):\(entry.id)"
        case .url(let u, _):
            return "url:\(u.standardizedFileURL.path)"
        case .download(let item):
            switch item.libraryRef {
            case .movie(let id): return "movie:\(id)"
            case .episode(let id): return "episode:\(id)"
            case nil:
                if let serverKey = item.serverItemKey {
                    let parts = serverKey.split(separator: "|")
                    if parts.count >= 2 { return "server:\(parts[0]):\(parts[1])" }
                }
                if let conn = item.connectionID, let hash = item.sourcePathHash {
                    return "entry-dl:\(conn.uuidString):\(hash)"
                }
                return "download:\(item.id.uuidString)"
            }
        }
    }

    private static func profilePrefix(_ id: Int64) -> String { id == LibraryProfile.defaultID ? "" : "profile.\(id):" }

    func removeProfile(_ id: Int64) {
        let prefix = Self.profilePrefix(id)
        guard !prefix.isEmpty else { return }
        deletedProfilePrefixes.insert(prefix)
        save()
    }

    // MARK: - Track Memory

    func trackMemory(forKey key: String) -> TrackMemory? {
        store.tracks[key]
    }

    func recordAudio(_ audio: RememberedAudio, forKey key: String) {
        var entry = store.tracks[key] ?? TrackMemory(updatedAt: Date())
        entry.audio = audio
        entry.updatedAt = Date()
        store.tracks[key] = entry
        save()
    }

    func recordSubtitle(_ subtitle: RememberedSubtitle, forKey key: String) {
        var entry = store.tracks[key] ?? TrackMemory(updatedAt: Date())
        entry.subtitle = subtitle
        entry.updatedAt = Date()
        store.tracks[key] = entry
        save()
    }

    // MARK: - View Memory

    func viewMemory(forKey key: String) -> ViewMemory? {
        store.views[key]
    }

    func updateView(forKey key: String, _ mutate: (inout ViewMemory) -> Void) {
        var entry = store.views[key] ?? ViewMemory(updatedAt: Date())
        mutate(&entry)
        entry.updatedAt = Date()
        store.views[key] = entry
        save()
    }

    // MARK: - Bookmarks

    func bookmarks(forKey key: String) -> [PlaybackBookmark] {
        (store.bookmarks[key] ?? []).sorted { $0.time < $1.time }
    }

    func addBookmark(_ bookmark: PlaybackBookmark, forKey key: String) {
        var list = store.bookmarks[key] ?? []
        list.append(bookmark)
        list.sort { $0.time < $1.time }
        store.bookmarks[key] = list
        save()
    }

    func removeBookmark(id: UUID, forKey key: String) {
        guard var list = store.bookmarks[key] else { return }
        list.removeAll { $0.id == id }
        store.bookmarks[key] = list.isEmpty ? nil : list
        save()
    }

    func updateBookmarkNote(id: UUID, note: String, forKey key: String) {
        guard var list = store.bookmarks[key], let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].note = note
        store.bookmarks[key] = list
        save()
    }

    // MARK: - Matching

    func matchAudio(_ remembered: RememberedAudio, in streams: [StreamInfo]) -> StreamInfo? {
        guard !streams.isEmpty else { return nil }
        let lang = remembered.language?.lowercased()
        let title = remembered.title?.lowercased()
        if let lang, let title, !title.isEmpty,
           let exact = streams.first(where: { $0.language?.lowercased() == lang && $0.title?.lowercased() == title }) {
            return exact
        }
        if let lang,
           let langChan = streams.first(where: { $0.language?.lowercased() == lang && $0.channels == remembered.channels }) {
            return langChan
        }
        if let lang,
           let langOnly = streams.first(where: { $0.language?.lowercased() == lang }) {
            return langOnly
        }
        if streams.indices.contains(remembered.relativeIndex) {
            return streams[remembered.relativeIndex]
        }
        return nil
    }

    /// Returns `.some(nil)` when remembered `.off`, `.some(source)` when matched, or `nil` when no match exists (fall back to auto-selection).
    func matchSubtitle(_ remembered: RememberedSubtitle, in streams: [StreamInfo], sidecars: [URL]) -> SubtitleSource?? {
        switch remembered {
        case .off:
            return .some(nil)
        case .external(let path):
            if sidecars.contains(where: { $0.path == path }) || FileManager.default.fileExists(atPath: path) {
                return .some(.external(path))
            }
            let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
            if let sidecar = sidecars.first(where: { $0.lastPathComponent.lowercased() == name }) {
                return .some(.external(sidecar.path))
            }
            return nil
        case .embedded(let lang, let title, let forced, let sdh, let relIdx):
            guard !streams.isEmpty else { return nil }
            let l = lang?.lowercased()
            let t = title?.lowercased()
            if let l, let t, !t.isEmpty,
               let exact = streams.first(where: { $0.language?.lowercased() == l && $0.title?.lowercased() == t }) {
                return .some(.embedded(exact.index))
            }
            if let l,
               let match = streams.first(where: {
                   $0.language?.lowercased() == l
                       && PlayerController.isForcedTrack($0) == forced
                       && Self.isSDH($0) == sdh
               }) {
                return .some(.embedded(match.index))
            }
            if let l,
               let match = streams.first(where: { $0.language?.lowercased() == l && PlayerController.isForcedTrack($0) == forced }) {
                return .some(.embedded(match.index))
            }
            if streams.indices.contains(relIdx) {
                return .some(.embedded(streams[relIdx].index))
            }
            return nil
        }
    }

    static func isSDH(_ s: StreamInfo) -> Bool {
        let t = (s.title ?? "").lowercased()
        return t.contains("sdh") || t.contains("hearing") || t.hasSuffix(" cc") || t.contains("[cc]") || t.contains("听障")
    }
}
