import CryptoKit
import CoreGraphics
import Foundation
import FuseCore
import GRDB
import ImageIO
import MediaLibrary
import MediaSources
import UniformTypeIdentifiers

public struct PreparedArtwork: Sendable, Codable {
    public let url: URL
    public let width: Int
    public let height: Int
    public let origin: String
}

/// Source-qualified references keep credentials and signed CDN URLs out of indexed artwork records.
public enum ServerArtworkReference {
    public enum Asset: String, Sendable { case poster, backdrop, collection }
    public static let scheme = "freefuse-artwork"

    public static func item(_ id: String, asset: Asset, connectionID: UUID) -> URL? {
        make(connectionID, path: "/" + asset.rawValue, field: "id", value: id)
    }

    public static func direct(_ target: URL, connectionID: UUID) -> URL? {
        make(connectionID, path: "/direct", field: "url", value: target.absoluteString)
    }

    private static func make(_ connectionID: UUID, path: String, field: String, value: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = connectionID.uuidString
        components.path = path
        components.queryItems = [URLQueryItem(name: field, value: value)]
        return components.url
    }
}

extension FreeFuseBackend {
    /// Reads source-bound artwork and older same-origin proxied artwork. Nil identifies an unrelated URL.
    public func readRoutedArtwork(_ requested: URL) async throws -> Data? {
        if requested.scheme == ServerArtworkReference.scheme {
            guard let reference = URLComponents(url: requested, resolvingAgainstBaseURL: false),
                  let host = reference.host, let id = UUID(uuidString: host),
                  let config = await registry.configuration(id: id),
                  !changingSourceProxies.contains(id) else { throw BackendError.invalidResource }
            let source = try await server(connectionID: id)
            let target: URL?
            switch reference.path {
            case "/direct":
                target = reference.queryItems?.first(where: { $0.name == "url" })?.value.flatMap(URL.init(string:))
            case "/poster", "/backdrop":
                guard let itemID = reference.queryItems?.first(where: { $0.name == "id" })?.value else { throw BackendError.invalidResource }
                let item = try await source.item(id: itemID)
                target = reference.path == "/poster" ? item.posterURL : item.backdropURL
            case "/collection":
                guard let groupID = reference.queryItems?.first(where: { $0.name == "id" })?.value else { throw BackendError.invalidResource }
                target = try await source.groups(kind: .collection).first(where: { $0.id == groupID })?.posterURL
            default:
                throw BackendError.invalidResource
            }
            guard let target, ["http", "https"].contains(target.scheme?.lowercased() ?? ""),
                  target.user == nil, target.password == nil else { throw BackendError.invalidResource }
            let proxy = try await registry.proxyRoute(for: id)
            var headers: [String: String] = [:]
            if let origin = config.url, HTTPHeaderSanitizer.sameOrigin(origin, target) {
                if let jellyfin = source as? JellyfinSource { headers = await jellyfin.authHeaders() }
                else if let plex = source as? PlexSource { headers = await plex.client.headers(token: plex.token) }
                else if let fnos = source as? FnOSClient { headers = await fnos.authHeaders() }
                else if let zspace = source as? ZSpaceClient { headers = await zspace.authHeaders() }
            }
            headers["Accept"] = "image/*"
            return try await readSourceArtwork(
                PlayableItem(url: target, headers: headers, allowsCrossOriginRedirects: true, proxyRoute: proxy),
                configuration: config
            )
        }
        guard let config = try await legacyArtworkConfiguration(for: requested) else { return nil }
        let proxy = try await registry.proxyRoute(for: config.id)
        return try await readSourceArtwork(PlayableItem(url: requested, allowsCrossOriginRedirects: true, proxyRoute: proxy),
                                           configuration: config)
    }

    private func readSourceArtwork(_ item: PlayableItem, configuration: SourceConfiguration) async throws -> Data {
        let id = configuration.id
        guard let latest = await registry.configuration(id: id), latest.configRevision == configuration.configRevision,
              !changingSourceProxies.contains(id) else { throw BackendError.cancelled }
        let requestID = UUID()
        let task = Task { try await ResourceReader.read(item, limit: 16 << 20) }
        routedArtworkReads[id, default: [:]][requestID] = task
        defer {
            routedArtworkReads[id]?[requestID] = nil
            if routedArtworkReads[id]?.isEmpty == true { routedArtworkReads[id] = nil }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func legacyArtworkConfiguration(for url: URL) async throws -> SourceConfiguration? {
        let configured = await registry.configurations.filter { $0.kind.isMediaServer && $0.kind.supportsExplicitHTTPProxy }
        let sameOrigin = configured.filter { config in config.url.map { HTTPHeaderSanitizer.sameOrigin($0, url) } == true }
        if sameOrigin.count == 1 { return sameOrigin.first }
        if sameOrigin.count > 1, sameOrigin.contains(where: { $0.proxy != nil || changingSourceProxies.contains($0.id) }) {
            throw MediaSourceError.invalidConfiguration("无法判定远程图片属于哪个来源")
        }
        // Older indexes sometimes contain an artwork URL from a CDN. After a source changes proxy,
        // its existing artwork records must use the same policy even before the next server scan.
        let protected = configured.filter { $0.proxy != nil || changingSourceProxies.contains($0.id) }
        guard !protected.isEmpty else { return nil }
        let target = url.absoluteString
        let candidates = protected.map(\.id.uuidString)
        let marks = Array(repeating: "?", count: candidates.count).joined(separator: ",")
        let bindings = try await database.reader.read { db -> Set<String> in
            let rows = try String.fetchAll(db, sql: """
                SELECT DISTINCT b.connectionID FROM server_binding b
                LEFT JOIN movie m ON m.id = b.movieID
                LEFT JOIN series s ON s.id = b.seriesID
                LEFT JOIN episode e ON e.id = b.episodeID
                WHERE b.connectionID IN (\(marks))
                  AND ? IN (m.posterURL, m.backdropURL, m.logoURL, s.posterURL, s.backdropURL, s.logoURL, e.stillURL)
                UNION
                SELECT DISTINCT g.connectionID FROM server_group g
                JOIN collection c ON c.id = g.collectionID
                WHERE g.connectionID IN (\(marks)) AND c.posterURL = ?
                LIMIT 2
                """, arguments: StatementArguments(candidates + [target] + candidates + [target]))
            return Set(rows)
        }
        guard bindings.count <= 1 else { throw MediaSourceError.invalidConfiguration("无法判定远程图片属于哪个来源") }
        return protected.first { bindings.contains($0.id.uuidString) }
    }

    private func releaseEpisodeMetadataWaiter(seriesID: Int64, task: Task<Bool, Error>, waiterID: UUID) {
        guard episodeMetadataTasks[seriesID] == task else { return }
        guard var waiters = episodeMetadataTaskWaiters[seriesID], waiters.remove(waiterID) != nil else { return }
        if waiters.isEmpty {
            episodeMetadataTasks[seriesID] = nil
            episodeMetadataTaskWaiters[seriesID] = nil
            task.cancel()
        } else {
            episodeMetadataTaskWaiters[seriesID] = waiters
        }
    }

    private func finishEpisodeMetadataTask(seriesID: Int64, task: Task<Bool, Error>) {
        if episodeMetadataTasks[seriesID] == task {
            episodeMetadataTasks[seriesID] = nil
            episodeMetadataTaskWaiters[seriesID] = nil
        }
    }

    /// Backfills online episode metadata / stills when opening a series that has newly added
    /// episodes or evicted local still paths. Coalesces concurrent requests per `seriesID` and
    /// uses a cooldown (5m on clean run, 30s on provider error, none on cancellation) so transient
    /// offline failures recover automatically later.
    public func ensureSeriesEpisodeMetadataIfNeeded(seriesID: Int64) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard configuration.onlineMetadata, metadataSettings.onlineMetadata else { return false }
        let now = Date()
        if let until = episodeMetadataCooldownUntil[seriesID], until > now { return false }

        let task: Task<Bool, Error>
        if let existing = episodeMetadataTasks[seriesID], !existing.isCancelled {
            task = existing
        } else {
            let created = Task<Bool, Error> {
                try Task.checkCancellation()
                let outcome = try await self.metadata.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
                try Task.checkCancellation()
                if outcome.refreshed {
                    let ttl: TimeInterval = outcome.errors.isEmpty ? 300 : 30
                    self.episodeMetadataCooldownUntil[seriesID] = Date().addingTimeInterval(ttl)
                    return outcome.updated
                }
                return false
            }
            episodeMetadataTasks[seriesID] = created
            episodeMetadataTaskWaiters[seriesID] = []
            task = created
            Task { [weak self] in
                _ = try? await created.value
                await self?.finishEpisodeMetadataTask(seriesID: seriesID, task: created)
            }
        }
        let waiterID = UUID()
        episodeMetadataTaskWaiters[seriesID, default: []].insert(waiterID)
        do {
            return try await withTaskCancellationHandler {
                defer { releaseEpisodeMetadataWaiter(seriesID: seriesID, task: task, waiterID: waiterID) }
                return try await task.value
            } onCancel: {
                Task { await self.releaseEpisodeMetadataWaiter(seriesID: seriesID, task: task, waiterID: waiterID) }
            }
        } catch is CancellationError {
            return false
        } catch let urlError as URLError where urlError.code == .cancelled {
            return false
        } catch {
            if !Task.isCancelled {
                episodeMetadataCooldownUntil[seriesID] = Date().addingTimeInterval(30)
            }
            return false
        }
    }

    private func cancelFrameExtractionWaiter(bucket: String, id: UUID) {
        if var list = frameExtractionWaiters[bucket], let idx = list.firstIndex(where: { $0.id == id }) {
            let removed = list.remove(at: idx)
            if list.isEmpty { frameExtractionWaiters[bucket] = nil } else { frameExtractionWaiters[bucket] = list }
            removed.cont.resume(throwing: CancellationError())
        } else {
            pendingFrameExtractionWaiters.remove(id)
        }
    }

    private func enqueueFrameExtractionWaiter(bucket: String, id: UUID, cont: CheckedContinuation<Void, any Error>) {
        guard pendingFrameExtractionWaiters.remove(id) != nil, !Task.isCancelled else {
            cont.resume(throwing: CancellationError())
            return
        }
        frameExtractionWaiters[bucket, default: []].append((id: id, cont: cont))
    }

    private func releaseFrameExtractionSlot(bucket: String) {
        if var waiters = frameExtractionWaiters[bucket], !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            if waiters.isEmpty { frameExtractionWaiters[bucket] = nil } else { frameExtractionWaiters[bucket] = waiters }
            // Direct slot ownership handoff: keep inFlight unchanged so the woken waiter always owns
            // a slot and forwards it to the next waiter in its `defer` even if cancelled upon wakeup.
            waiter.cont.resume(returning: ())
            return
        }
        let nextCount = max(0, (frameExtractionInFlight[bucket] ?? 1) - 1)
        if nextCount == 0 { frameExtractionInFlight[bucket] = nil } else { frameExtractionInFlight[bucket] = nextCount }
    }

    func withFrameExtractionSlot<T>(bucket: String, maxConcurrent: Int, _ body: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let limit = max(1, maxConcurrent)
        if (frameExtractionInFlight[bucket] ?? 0) < limit {
            frameExtractionInFlight[bucket, default: 0] += 1
        } else {
            let waiterID = UUID()
            pendingFrameExtractionWaiters.insert(waiterID)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
                    enqueueFrameExtractionWaiter(bucket: bucket, id: waiterID, cont: cont)
                }
            } onCancel: {
                Task { await self.cancelFrameExtractionWaiter(bucket: bucket, id: waiterID) }
            }
        }
        defer { releaseFrameExtractionSlot(bucket: bucket) }
        try Task.checkCancellation()
        return try await body()
    }

    private func releaseArtworkWaiter(key: String, task: Task<PreparedArtwork, Error>, waiterID: UUID) {
        guard artworkTasks[key] == task else { return }
        guard var waiters = artworkTaskWaiters[key], waiters.remove(waiterID) != nil else { return }
        if waiters.isEmpty {
            artworkTasks[key] = nil
            artworkTaskWaiters[key] = nil
            task.cancel()
        } else {
            artworkTaskWaiters[key] = waiters
        }
    }

    /// Idempotent lazy preparation also used by pre-cache jobs. A failed poster never removes a library item.
    public func prepareArtwork(for item: MediaItemRef, preferEmbedded: Bool = false, allowFrameExtraction: Bool? = nil) async throws -> PreparedArtwork {
        try Task.checkCancellation()
        let extractionTag = allowFrameExtraction.map(String.init) ?? "auto"
        let key = "\(item)-\(preferEmbedded)-\(extractionTag)"
        let task: Task<PreparedArtwork, Error>
        if let existing = artworkTasks[key], !existing.isCancelled {
            task = existing
        } else {
            let override = artworkBuildOverride
            let created = Task {
                if let override {
                    return try await override(item)
                }
                return try await self.buildArtwork(for: item, preferEmbedded: preferEmbedded, allowFrameExtraction: allowFrameExtraction)
            }
            artworkTasks[key] = created
            artworkTaskWaiters[key] = []
            task = created
            Task { [weak self] in
                _ = try? await created.value
                await self?.finishArtworkTask(key: key, task: created)
            }
        }
        let waiterID = UUID()
        artworkTaskWaiters[key, default: []].insert(waiterID)
        return try await withTaskCancellationHandler {
            defer { releaseArtworkWaiter(key: key, task: task, waiterID: waiterID) }
            return try await task.value
        } onCancel: {
            Task { await self.releaseArtworkWaiter(key: key, task: task, waiterID: waiterID) }
        }
    }

    private func finishArtworkTask(key: String, task: Task<PreparedArtwork, Error>) {
        if artworkTasks[key] == task {
            artworkTasks[key] = nil
            artworkTaskWaiters[key] = nil
        }
    }

    private func buildArtwork(for item: MediaItemRef, preferEmbedded: Bool, allowFrameExtraction: Bool?) async throws -> PreparedArtwork {
        let database = database
        let selection = try await database.reader.read { db -> (poster: String?, path: String?, fileID: Int64?, isOnline: Bool) in
            let row: Row?
            let poster: String?, path: String?
            switch item {
            case .movie(let id):
                let movie = try Movie.fetchOne(db, key: id)
                poster = movie?.posterURL; path = movie?.posterPath
                row = try Row.fetchOne(db, sql: """
                    SELECT l.mediaFileID AS id, src.isOnline AS isOnline
                    FROM file_link l JOIN media_file f ON f.id = l.mediaFileID JOIN source src ON src.id = f.sourceID
                    WHERE l.movieID = ? AND f.isMissing = 0 AND src.isEnabled = 1
                    ORDER BY src.isOnline DESC, l.isPrimary DESC, f.size DESC LIMIT 1
                    """, arguments: [id])
            case .series(let id):
                let series = try Series.fetchOne(db, key: id)
                poster = series?.posterURL; path = series?.posterPath
                row = try Row.fetchOne(db, sql: """
                    SELECT l.mediaFileID AS id, src.isOnline AS isOnline
                    FROM file_link l JOIN episode e ON e.id = l.episodeID JOIN media_file f ON f.id = l.mediaFileID JOIN source src ON src.id = f.sourceID
                    WHERE e.seriesID = ? AND f.isMissing = 0 AND src.isEnabled = 1
                    ORDER BY src.isOnline DESC, e.seasonNumber, e.episodeNumber LIMIT 1
                    """, arguments: [id])
            case .episode(let id):
                poster = try Episode.fetchOne(db, key: id)?.stillURL; path = nil
                row = try Row.fetchOne(db, sql: """
                    SELECT l.mediaFileID AS id, src.isOnline AS isOnline
                    FROM file_link l JOIN media_file f ON f.id = l.mediaFileID JOIN source src ON src.id = f.sourceID
                    WHERE l.episodeID = ? AND f.isMissing = 0 AND src.isEnabled = 1
                    ORDER BY src.isOnline DESC, l.isPrimary DESC LIMIT 1
                    """, arguments: [id])
            }
            return (poster, path, row?["id"], (row?["isOnline"] as Bool?) ?? true)
        }
        guard let fileID = selection.fileID else { throw BackendError.notFound }
        let file = try await database.reader.read { try MediaFile.fetchOne($0, key: fileID)! }
        let key = SHA256.hash(data: Data("v1|\(fileID)|\(file.size)|\(file.modifiedAt.timeIntervalSince1970)".utf8)).map { String(format: "%02x", $0) }.joined()
        let generated = cacheGovernance.l1GeneratedDirectory
        let destination = generated.appendingPathComponent(key + ".png")
        let posterCache = generated.appendingPathComponent(key + "-poster.png")
        let embeddedCache = generated.appendingPathComponent(key + "-embedded.png")
        if let path = selection.path, !path.contains("/generated/"), let result = Self.artwork(URL(fileURLWithPath: path), origin: "cached") {
            cacheGovernance.touchFile(at: result.url)
            return result
        }
        let posterIsDeadLocalFile: Bool = {
            guard let poster = selection.poster, let url = URL(string: poster), url.isFileURL else { return false }
            return !FileManager.default.fileExists(atPath: url.path)
        }()
        if (selection.poster == nil || posterIsDeadLocalFile), let result = Self.artwork(destination, origin: "generated") {
            cacheGovernance.touchFile(at: result.url)
            if posterIsDeadLocalFile, case .episode(let id) = item {
                try? await database.writer.write { db in
                    try db.execute(sql: """
                        UPDATE episode SET stillURL = ?
                        WHERE id = ? AND (stillURL IS NULL OR (stillURL NOT LIKE 'http%' AND stillURL NOT LIKE 'freefuse-artwork:%'))
                        """, arguments: [result.url.absoluteString, id])
                }
            }
            return result
        }

        func existingGeneratedCache() -> PreparedArtwork? {
            if let path = selection.path, let result = Self.artwork(URL(fileURLWithPath: path), origin: "cached") { return result }
            if let result = Self.artwork(posterCache, origin: "cached") { return result }
            if let result = Self.artwork(embeddedCache, origin: "cached") { return result }
            if let result = Self.artwork(destination, origin: "generated") { return result }
            return nil
        }
        // When the item's source is offline, return any previously generated local copy immediately (0 network, 0 probing).
        if !selection.isOnline, let cached = existingGeneratedCache() { return cached }

        // Resolve the media file lazily via the artwork-specific probe-guarded helper so offline sources
        // and `.strm` / `skipRemoteProbe` items never trigger remote probing or frame extraction, while
        // concurrent playback `resolve(fileID:)` calls remain unaffected.
        var cachedPlayable: PlayableItem?
        func resolvePlayable() async throws -> PlayableItem {
            if let cachedPlayable { return cachedPlayable }
            let resolved = try await resolvePlayableForArtwork(fileID: fileID)
            cachedPlayable = resolved
            return resolved
        }

        let extractionSlot: (bucket: String, limit: Int) = await {
            if let connID = try? await connectionID(forFileID: fileID),
               let config = await registry.configuration(id: connID) {
                let protected = isDiskProtected(config) || config.kind != .local
                return (connID.uuidString, protected ? 1 : 2)
            }
            return ("default", 1)
        }()

        func embedded() async throws -> PreparedArtwork? {
            guard selection.isOnline else { return nil }
            let request = try await resolvePlayable().openRequest()
            let data: Data? = try await withFrameExtractionSlot(bucket: extractionSlot.bucket, maxConcurrent: extractionSlot.limit) {
                let token = CancellationToken()
                var opts = request.options
                opts.cancellationToken = token
                return try await withTaskCancellationHandler {
                    try await Task.detached(priority: .utility) {
                        if token.isCancelled { throw CancellationError() }
                        let d = try Demuxer(url: request.url, options: opts); defer { d.stop() }
                        guard let stream = d.info.videoStreams.first(where: \.isAttachedPic) else { return nil }
                        let packet = d.stream(stream.index).pointee.attached_pic
                        guard packet.size > 0, packet.size <= 16 << 20, let bytes = packet.data else { return nil }
                        return Data(bytes: bytes, count: Int(packet.size))
                    }.value
                } onCancel: { token.cancel() }
            }
            guard let data else { return nil }
            let path = generated.appendingPathComponent(key + "-embedded.png")
            guard Self.image(data) != nil else { return nil }
            try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
            try Self.compactData(data).write(to: path, options: .atomic)
            return Self.artwork(path, origin: "embedded")
        }
        let skipVideoFrameExtraction: Bool
        if let allowFrameExtraction {
            skipVideoFrameExtraction = !allowFrameExtraction
        } else {
            skipVideoFrameExtraction = await shouldSkipFrameExtractionForDiskProtection(fileID: fileID)
        }

        var prepared: PreparedArtwork?
        if preferEmbedded, selection.isOnline, !skipVideoFrameExtraction { prepared = try? await embedded() }
        if prepared == nil, let poster = selection.poster, let url = URL(string: poster) {
            if url.isFileURL { prepared = Self.artwork(url, origin: "local") }
            else if url.scheme == ServerArtworkReference.scheme {
                if selection.isOnline, let data = try? await readRoutedArtwork(url), Self.image(data) != nil {
                    try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
                    try Self.compactData(data).write(to: posterCache, options: .atomic)
                    prepared = Self.artwork(posterCache, origin: "metadata")
                }
            }
            else if url.scheme == "http" || url.scheme == "https" {
                let binding = try? await serverBinding(fileID: fileID)
                // If this URL belongs to an offline media server, skip immediately (0 network / 0 timeout).
                if !(binding != nil && !selection.isOnline) {
                    let data: Data?
                    if let binding, let reference = ServerArtworkReference.direct(url, connectionID: binding.connectionID) {
                        let server = try? await server(connectionID: binding.connectionID)
                        let current = try? await server?.item(id: binding.itemID)
                        let fresh = current?.posterURL.flatMap { ServerArtworkReference.direct($0, connectionID: binding.connectionID) }
                        data = try? await readRoutedArtwork(fresh ?? reference)
                    } else if let routed = try await readRoutedArtwork(url) {
                        data = routed
                    } else {
                        data = try? await ResourceReader.read(PlayableItem(url: url), limit: 16 << 20)
                    }
                    if let data, Self.image(data) != nil {
                        let target = generated.appendingPathComponent(key + "-poster.png")
                        try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
                        try Self.compactData(data).write(to: target, options: .atomic)
                        prepared = Self.artwork(target, origin: "metadata")
                    }
                }
            }
        }
        if prepared == nil && !preferEmbedded && selection.isOnline && !skipVideoFrameExtraction { prepared = try? await embedded() }
        if prepared == nil && selection.isOnline && !skipVideoFrameExtraction {
            let request = try await resolvePlayable().openRequest()
            let chosen: CGImage? = try await withFrameExtractionSlot(bucket: extractionSlot.bucket, maxConcurrent: extractionSlot.limit) {
                let generator = PreviewGenerator(url: request.url, options: request.options)
                generator.width = 768
                let knownDuration: Double?
                if let d = file.duration, d > 0 {
                    knownDuration = d
                } else {
                    knownDuration = try await generator.probeDuration()
                }
                let probeTimes: [Double]
                if let d = knownDuration, d > 1 {
                    probeTimes = [d * 0.15, d * 0.30, d * 0.50]
                } else {
                    probeTimes = [15.0, 45.0, 90.0]
                }
                var best: CGImage?
                for t in probeTimes {
                    try Task.checkCancellation()
                    do {
                        let image = try await generator.image(at: max(0, t))
                        best = image
                        if Self.meanLuminance(image) > 0.03 { break }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch let urlError as URLError where urlError.code == .cancelled {
                        throw CancellationError()
                    } catch {
                        // Stop probing immediately if opening/reading the media fails instead of retrying 3x.
                        if best == nil { throw error }
                        break
                    }
                }
                return best
            }
            if let image = chosen {
                try FileManager.default.createDirectory(at: generated, withIntermediateDirectories: true)
                let temporary = generated.appendingPathComponent(UUID().uuidString + ".png")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try OffscreenRenderer.writePNG(image, to: temporary)
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.moveItem(at: temporary, to: destination)
                prepared = Self.artwork(destination, origin: "frame")
            }
        }
        guard let result = prepared else { throw BackendError.imageUnavailable }
        try await database.writer.write { db in
            switch item {
            case .movie(let id): try db.execute(sql: "UPDATE movie SET posterPath = ? WHERE id = ?", arguments: [result.url.path, id])
            case .series(let id): try db.execute(sql: "UPDATE series SET posterPath = ? WHERE id = ?", arguments: [result.url.path, id])
            case .episode(let id):
                // Never overwrite an online/routed episode still URL with a local cache/frame path.
                try db.execute(sql: """
                    UPDATE episode SET stillURL = ?
                    WHERE id = ? AND (stillURL IS NULL OR (stillURL NOT LIKE 'http%' AND stillURL NOT LIKE 'freefuse-artwork:%'))
                    """, arguments: [result.url.absoluteString, id])
            }
        }
        let governance = cacheGovernance
        Task { await governance.recordL1Write() }
        return result
    }

    private func shouldSkipFrameExtractionForDiskProtection(fileID: Int64) async -> Bool {
        guard let connID = try? await connectionID(forFileID: fileID),
              let config = await registry.configuration(id: connID) else { return false }
        return isDiskProtected(config) && config.indexing?.skipFrameExtractionOnProtectedDisk != false
    }

    public func prepareSeasonArtwork(seriesID: Int64, season: Int) async throws -> PreparedArtwork {
        guard let episode = try await store.episodes(seriesID: seriesID, season: season).first else { throw BackendError.notFound }
        let art = try await prepareArtwork(for: .episode(episode.id))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE season SET posterURL = ? WHERE seriesID = ? AND seasonNumber = ?", arguments: [art.url.absoluteString, seriesID, season])
        }
        return art
    }

    private static func image(_ data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    /// Downsamples oversized artwork before saving into `generated/` so disk footprint stays small.
    private static func compactData(_ data: Data, maxPixel: Int = 1280) -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) > maxPixel || data.count > 400 << 10 else { return data }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                        kCGImageSourceCreateThumbnailWithTransform: true]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return data }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(cg.alphaInfo)
        let output = NSMutableData()
        let type = (opaque ? UTType.jpeg : UTType.png).identifier as CFString
        guard let dest = CGImageDestinationCreateWithData(output, type, 1, nil) else { return data }
        CGImageDestinationAddImage(dest, cg, (opaque ? [kCGImageDestinationLossyCompressionQuality: 0.78] : [:]) as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return data }
        return output.length < data.count ? (output as Data) : data
    }
    private static func artwork(_ url: URL, origin: String) -> PreparedArtwork? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return PreparedArtwork(url: url, width: width, height: height, origin: origin)
    }
    private static func meanLuminance(_ image: CGImage) -> Double {
        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
        return pixels.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Double in
            guard let context = CGContext(data: raw.baseAddress, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            let bytes = raw.bindMemory(to: UInt8.self)
            var sum = 0.0
            for i in 0..<256 {
                let r = Double(bytes[i * 4]) * 0.2126
                let g = Double(bytes[i * 4 + 1]) * 0.7152
                let b = Double(bytes[i * 4 + 2]) * 0.0722
                sum += r + g + b
            }
            return sum / (256.0 * 255.0)
        }
    }
}
