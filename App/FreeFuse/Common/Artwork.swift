import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import FreeFuseBackend
import MediaLibrary
import SwiftUI

/// Where a piece of artwork comes from: library item (lazy backend preparation) or a direct URL (server items).
enum ArtworkSource: Hashable {
    case library(MediaItemRef, url: String?, path: String?)
    case remote(URL?)
    case backdrop(url: String?, path: String?)

    var key: String {
        switch self {
        case .library(let ref, let url, let path): "lib-\(ref)-\(url ?? "")-\(path ?? "")"
        case .remote(let url): "url-\(url?.absoluteString ?? "nil")"
        case .backdrop(let url, let path): "bd-\(url ?? "")-\(path ?? "")"
        }
    }
}

/// Disk tier for remote artwork: downsampled copies under `~/Library/Caches/FreeFuse/thumbs`,
/// LRU by modification date and capped, so server posters survive restarts and offline servers.
final class ArtworkDiskCache: @unchecked Sendable {
    static let shared = ArtworkDiskCache()
    let directory: URL
    /// Total budget; trimmed to 80% when exceeded.
    let maximumBytes: Int64 = 300 << 20
    /// Longest edge kept on disk: posters/stills at 1280 (~300 KB), hero backdrops up to 1920.
    let maximumPixel = 1920
    static let standardPixel = 1280
    /// Older entries are still shown, then refreshed in the background when the host is reachable.
    let staleAfter: TimeInterval = 7 * 86_400
    private let lock = NSLock()
    private var writtenSinceTrim: Int64 = 0
    private var refreshing: Set<String> = []
    private let trimQueue = DispatchQueue(label: "freefuse.artwork.trim", qos: .utility)
    /// Set when the stored copy already has the original resolution (nothing larger to fetch).
    private static let fullSizeAttribute = "dev.freefuse.fullsize"
    private static let sensitiveQuery: Set<String> = ["x-plex-token", "api_key", "apikey", "token", "access_token", "x-emby-token"]

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/thumbs", isDirectory: true)) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        trimQueue.async { [weak self] in self?.trim() }
    }

    /// Credentials in the query never reach the file name, and rotating them keeps the cache valid.
    static func key(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let items = components?.queryItems {
            let kept = items.filter { !sensitiveQuery.contains($0.name.lowercased()) }
            components?.queryItems = kept.isEmpty ? nil : kept
        }
        let normalized = components?.string ?? url.absoluteString
        return SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func file(for url: URL) -> URL { directory.appendingPathComponent(Self.key(url)) }

    /// Cached file and whether it should be refreshed. Touches the LRU stamp at most once a day.
    func lookup(_ url: URL) -> (file: URL, stale: Bool, fullSize: Bool)? {
        let file = file(for: url)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
        let now = Date()
        if let modified = attributes[.modificationDate] as? Date, now.timeIntervalSince(modified) > 86_400 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        let created = attributes[.creationDate] as? Date ?? now
        let fullSize = getxattr(file.path, Self.fullSizeAttribute, nil, 0, 0, 0) >= 0
        return (file, now.timeIntervalSince(created) > staleAfter, fullSize)
    }

    func remove(_ url: URL) { try? FileManager.default.removeItem(at: file(for: url)) }

    /// Stores a downsampled copy (originals already small enough are kept byte-for-byte).
    @discardableResult
    func store(_ data: Data, for url: URL, pixel: Int = ArtworkDiskCache.standardPixel) -> URL? {
        let limit = min(maximumPixel, max(Self.standardPixel, pixel))
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        var payload = data
        if max(width, height) > limit || data.count > 600 << 10 {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceThumbnailMaxPixelSize: limit,
                                            kCGImageSourceCreateThumbnailWithTransform: true]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
            let output = NSMutableData()
            let type = (opaque ? UTType.jpeg : UTType.png).identifier as CFString
            guard let destination = CGImageDestinationCreateWithData(output, type, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, (opaque ? [kCGImageDestinationLossyCompressionQuality: 0.78] : [:]) as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return nil }
            payload = output as Data
        }
        let file = file(for: url)
        do { try payload.write(to: file, options: .atomic) } catch { return nil }
        if max(width, height) <= limit { _ = setxattr(file.path, Self.fullSizeAttribute, "1", 1, 0, 0) }
        lock.lock()
        writtenSinceTrim += Int64(payload.count)
        let needsTrim = writtenSinceTrim > 24 << 20
        if needsTrim { writtenSinceTrim = 0 }
        lock.unlock()
        if needsTrim { trimQueue.async { [weak self] in self?.trim() } }
        return file
    }

    /// One background refresh per URL at a time.
    func beginRefresh(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return refreshing.insert(Self.key(url)).inserted
    }
    func endRefresh(_ url: URL) { lock.lock(); refreshing.remove(Self.key(url)); lock.unlock() }

    var currentBytes: Int64 { entries().reduce(0) { $0 + $1.size } }

    func removeAll() {
        for entry in entries() { try? FileManager.default.removeItem(at: entry.url) }
    }

    private func entries() -> [(url: URL, size: Int64, date: Date)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return [] }
        return files.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
        }
    }

    private func trim() {
        var all = entries()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > maximumBytes else { return }
        all.sort { $0.date < $1.date }
        let target = maximumBytes * 8 / 10
        for entry in all where total > target {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.size }
        }
    }
}

/// Hosts that just failed at the transport level are skipped for a while instead of waiting
/// out a timeout per poster (offline server → cached/placeholder at once).
final class ArtworkHostHealth: @unchecked Sendable {
    static let shared = ArtworkHostHealth()
    private let lock = NSLock()
    private var downUntil: [String: Date] = [:]
    private static func id(_ url: URL) -> String { "\(url.scheme ?? "")://\(url.host ?? ""):\(url.port ?? -1)" }
    func isDown(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = downUntil[Self.id(url)] else { return false }
        if until < Date() { downUntil[Self.id(url)] = nil; return false }
        return true
    }
    func markDown(_ url: URL) { lock.lock(); downUntil[Self.id(url)] = Date().addingTimeInterval(60); lock.unlock() }
    func markUp(_ url: URL) { lock.lock(); downUntil[Self.id(url)] = nil; lock.unlock() }
}

/// Memory-cached image loading shared by every poster / still / backdrop.
/// Memory holds images decoded at the size they are shown; remote bytes go through `ArtworkDiskCache`.
@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    /// Decode sizes (longest edge, pixels); views ask for the smallest bucket that covers them.
    static let buckets = [256, 512, 768, 1024, 1536, 2048, 2880]
    private let cache = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<CGImage?, Never>] = [:]
    private var prefetchTask: Task<Void, Never>?

    init() {
        cache.totalCostLimit = 384 << 20
        cache.countLimit = 2_000
    }

    /// Drops decoded images (used after clearing the disk tier).
    func clearMemory() {
        prefetchTask?.cancel()
        cache.removeAllObjects()
    }

    static func bucket(for size: CGSize) -> Int {
        guard size.width > 0, size.height > 0 else { return 0 }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        // `.fill` may crop a differently shaped image, so leave headroom on the longest edge.
        let needed = Int(max(size.width, size.height) * scale * 1.5)
        return buckets.first { $0 >= needed } ?? buckets.last!
    }

    private func memoryKey(_ source: ArtworkSource, _ maxPixel: Int) -> NSString { "\(source.key)@\(maxPixel)" as NSString }

    func cached(_ source: ArtworkSource, maxPixel: Int = 1024) -> NSImage? { cache.object(forKey: memoryKey(source, maxPixel)) }

    /// Any decoded size already in memory — shown immediately while the right size loads.
    func anyCached(_ source: ArtworkSource) -> NSImage? {
        for bucket in Self.buckets.reversed() { if let image = cache.object(forKey: memoryKey(source, bucket)) { return image } }
        return nil
    }

    func image(for source: ArtworkSource, maxPixel: Int = 1024) async -> NSImage? {
        let key = memoryKey(source, maxPixel)
        if let img = cache.object(forKey: key) { return img }
        let id = key as String
        let task: Task<CGImage?, Never>
        if let existing = inflight[id] { task = existing } else {
            let backend = AppModel.shared.backend
            let preferEmbedded = AppModel.shared.prefs.preferEmbeddedArtwork
            task = Task.detached(priority: .userInitiated) {
                await Self.load(source, maxPixel: maxPixel, backend: backend, preferEmbedded: preferEmbedded)
            }
            inflight[id] = task
        }
        let cg = await task.value
        inflight[id] = nil
        guard let cg else { return nil }
        if let img = cache.object(forKey: key) { return img }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
        return img
    }

    /// Poster wall warm-up: decodes the first screenfuls into memory and pulls every remote
    /// poster into the disk tier in the background (a few at a time), replacing any earlier pass.
    func prefetch(_ sources: [ArtworkSource], decodeFirst: Int = 48, maxPixel: Int = 768) {
        prefetchTask?.cancel()
        var seen = Set<ArtworkSource>()
        let unique = sources.filter { seen.insert($0).inserted }.prefix(1_000)
        guard !unique.isEmpty else { return }
        let head = Array(unique.prefix(decodeFirst))
        let tail = unique.dropFirst(decodeFirst).compactMap(\.remoteURL)
        prefetchTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for (index, source) in head.enumerated() {
                    if index >= 4 { await group.next() }
                    if Task.isCancelled { break }
                    group.addTask { @MainActor in _ = await self?.image(for: source, maxPixel: maxPixel) }
                }
            }
            guard !Task.isCancelled, !tail.isEmpty else { return }
            await Task.detached(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    for (index, url) in tail.enumerated() {
                        if index >= 4 { await group.next() }
                        if Task.isCancelled { break }
                        group.addTask { await Self.warmDisk(url) }
                    }
                }
            }.value
        }
    }

    // MARK: - Loading (off the main thread)

    private nonisolated static func load(_ source: ArtworkSource, maxPixel: Int, backend: FreeFuseBackend, preferEmbedded: Bool) async -> CGImage? {
        switch source {
        case .remote(let url):
            guard let url else { return nil }
            if url.isFileURL { return decode(file: url, maxPixel: maxPixel) }
            return await remote(url, maxPixel: maxPixel)
        case .backdrop(let url, let path):
            if let path, let img = decode(path: path, maxPixel: maxPixel) { return img }
            if let s = url, let u = URL(string: s) {
                return u.isFileURL ? decode(file: u, maxPixel: maxPixel) : await remote(u, maxPixel: maxPixel)
            }
            return nil
        case .library(let ref, let url, let path):
            let generated = path.map { $0.contains("/generated/") } ?? false
            if let path, !generated, let img = decode(path: path, maxPixel: maxPixel) { return img }
            let link = url.flatMap(URL.init(string:))
            if let link, link.isFileURL, let img = decode(file: link, maxPixel: maxPixel) { return img }
            let http = link.flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
            if let http, let img = await remote(http, maxPixel: maxPixel, cacheOnly: true) { return img }
            // Backend copies of the server poster / embedded cover are as good as the URL and need no network.
            if let path, generated, http == nil || !isFrameGrab(path), let img = decode(path: path, maxPixel: maxPixel) { return img }
            if let http, let img = await remote(http, maxPixel: maxPixel) { return img }
            if let path, generated, let img = decode(path: path, maxPixel: maxPixel) { return img }
            // Backend: cached poster → embedded cover → generated frame grab (Infuse 抽帧兜底).
            if let art = try? await backend.prepareArtwork(for: ref, preferEmbedded: preferEmbedded) {
                return decode(file: art.url, maxPixel: maxPixel)
            }
            return nil
        }
    }

    /// Frame grabs are `<hash>.png`; downloaded posters / embedded covers carry a suffix.
    private nonisolated static func isFrameGrab(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        return !name.contains("-poster") && !name.contains("-embedded")
    }

    /// Disk tier first (stale entries are shown and refreshed behind), then the network.
    private nonisolated static func remote(_ url: URL, maxPixel: Int, cacheOnly: Bool = false) async -> CGImage? {
        let disk = ArtworkDiskCache.shared
        if let hit = disk.lookup(url) {
            if let img = decode(file: hit.file, maxPixel: maxPixel) {
                // A copy stored at the poster size is too small for a hero: upgrade it once (online), else keep it.
                let wanted = min(maxPixel, disk.maximumPixel)
                if !hit.fullSize, max(img.width, img.height) == ArtworkDiskCache.standardPixel, wanted > ArtworkDiskCache.standardPixel,
                   let data = await download(url), let file = disk.store(data, for: url, pixel: wanted),
                   let better = decode(file: file, maxPixel: maxPixel) {
                    return better
                }
                if hit.stale, !ArtworkHostHealth.shared.isDown(url), disk.beginRefresh(url) {
                    Task.detached(priority: .background) {
                        defer { disk.endRefresh(url) }
                        if let data = await download(url) { disk.store(data, for: url, pixel: wanted) }
                    }
                }
                return img
            }
            disk.remove(url)
        }
        guard !cacheOnly, let data = await download(url) else { return nil }
        if let file = disk.store(data, for: url, pixel: maxPixel), let img = decode(file: file, maxPixel: maxPixel) { return img }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source, maxPixel: maxPixel)
    }

    private nonisolated static func warmDisk(_ url: URL) async {
        let disk = ArtworkDiskCache.shared
        guard !url.isFileURL, disk.lookup(url) == nil, let data = await download(url) else { return }
        disk.store(data, for: url)
    }

    private nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 30
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    private nonisolated static func download(_ url: URL) async -> Data? {
        let health = ArtworkHostHealth.shared
        guard !health.isDown(url) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("FreeFuse/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            health.markUp(url)
            if let http = resp as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
            guard !data.isEmpty, data.count <= 16 << 20 else { return nil }
            return data
        } catch let error as URLError {
            switch error.code {
            case .timedOut, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .networkConnectionLost:
                health.markDown(url)
            default: break
            }
            return nil
        } catch { return nil }
    }

    private nonisolated static func decode(path: String, maxPixel: Int) -> CGImage? {
        decode(file: URL(fileURLWithPath: path), maxPixel: maxPixel)
    }
    private nonisolated static func decode(file: URL, maxPixel: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return decode(source, maxPixel: maxPixel)
    }
    /// Downsampled and fully decoded here so scrolling never decodes on the main thread.
    private nonisolated static func decode(_ source: CGImageSource, maxPixel: Int) -> CGImage? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

extension ArtworkSource {
    /// Remote URL worth keeping in the disk tier (local files and backend paths are already on disk).
    var remoteURL: URL? {
        switch self {
        case .remote(let url): return url?.isFileURL == false ? url : nil
        case .backdrop(let url, let path):
            if path != nil { return nil }
            return url.flatMap(URL.init(string:)).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
        case .library(_, let url, let path):
            if let path, !path.contains("/generated/") { return nil }
            return url.flatMap(URL.init(string:)).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
        }
    }
}

/// Async image with a neutral placeholder; `blur` implements Infuse's spoiler protection.
struct ArtworkImage: View {
    let source: ArtworkSource
    var contentMode: ContentMode = .fill
    var placeholderSymbol = "film"
    var blur: Bool = false
    @State private var image: NSImage?
    @State private var shownSource: ArtworkSource?
    @State private var pixel = 0

    private struct LoadKey: Hashable { let source: ArtworkSource; let pixel: Int }

    var body: some View {
        // A previous decode of this exact source (any size) is shown at once — no placeholder flash on scroll-back.
        let shown = shownSource == source ? image : ArtworkLoader.shared.anyCached(source)
        // Color.clear takes exactly the proposed size; the image overlays it, so `.fill` can never grow the layout.
        Color.clear
            .overlay {
                if let shown {
                    Image(nsImage: shown).resizable().aspectRatio(contentMode: contentMode)
                        .blur(radius: blur ? 18 : 0)
                } else {
                    Rectangle().fill(Color.secondary.opacity(0.12))
                        .overlay(Image(systemName: placeholderSymbol).font(.system(size: 26)).foregroundStyle(.tertiary))
                }
            }
            .clipped()
            .onGeometryChange(for: Int.self) { ArtworkLoader.bucket(for: $0.size) } action: { pixel = $0 }
            .task(id: LoadKey(source: source, pixel: pixel)) {
                guard pixel > 0 else { return }
                if shownSource != source { image = nil; shownSource = nil }
                if let img = await ArtworkLoader.shared.image(for: source, maxPixel: pixel), !Task.isCancelled {
                    image = img; shownSource = source
                }
            }
    }
}

extension Movie {
    var posterSource: ArtworkSource { .library(.movie(id ?? -1), url: posterURL, path: posterPath) }
    var backdropSource: ArtworkSource { .backdrop(url: backdropURL, path: backdropPath) }
}
extension Series {
    var posterSource: ArtworkSource { .library(.series(id ?? -1), url: posterURL, path: posterPath) }
    var backdropSource: ArtworkSource { .backdrop(url: backdropURL, path: backdropPath) }
}
extension Episode {
    var stillSource: ArtworkSource { .library(.episode(id ?? -1), url: stillURL, path: nil) }
}
