import AppKit
import CoreImage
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

    static func server(_ url: URL?, connectionID: UUID) -> Self {
        .remote(url.flatMap { ServerArtworkReference.direct($0, connectionID: connectionID) })
    }

    var key: String {
        switch self {
        case .library(let ref, let url, let path): "lib-\(ref)-\(url ?? "")-\(path ?? "")"
        case .remote(let url): "url-\(url?.absoluteString ?? "nil")"
        case .backdrop(let url, let path): "bd-\(url ?? "")-\(path ?? "")"
        }
    }
}

/// Disk tier for remote artwork: downsampled copies under CacheGovernance L1 (`PersistentCache/thumbs`),
/// LRU by modification date and capped dynamically, so server posters survive restarts and offline servers.
final class ArtworkDiskCache: @unchecked Sendable {
    static let shared = ArtworkDiskCache()
    private var storedDirectory: URL
    /// Total budget; trimmed to 80% when exceeded.
    private var storedMaximumBytes: Int64
    var directory: URL { lock.lock(); defer { lock.unlock() }; return storedDirectory }
    var maximumBytes: Int64 { lock.lock(); defer { lock.unlock() }; return storedMaximumBytes }
    /// Longest edge kept on disk: posters/stills at 1280 (~300 KB), hero backdrops up to 1920.
    let maximumPixel = 1920
    static let standardPixel = 1280
    /// Older entries are still shown, then refreshed silently in the background after 30 days when reachable.
    let staleAfter: TimeInterval = 30 * 86_400
    private let lock = NSLock()
    private var storedOnWrite: (@Sendable () -> Void)?
    private var writtenSinceTrim: Int64 = 0
    private var refreshing: Set<String> = []
    private let trimQueue = DispatchQueue(label: "freefuse.artwork.trim", qos: .utility)
    /// Set when the stored copy already has the original resolution (nothing larger to fetch).
    private static let fullSizeAttribute = "dev.freefuse.fullsize"
    private static let sensitiveQuery: Set<String> = ["x-plex-token", "api_key", "apikey", "token", "access_token", "x-emby-token"]

    init(directory: URL = CacheGovernance.defaultL1ThumbsDirectory,
         maximumBytes: Int64 = CachePolicySettings.l1DefaultBytes) {
        self.storedDirectory = directory
        self.storedMaximumBytes = max(32 << 20, maximumBytes)
        Self.prepareDirectory(directory)
        trimQueue.async { [weak self] in self?.trim() }
    }

    func configure(directory: URL, maximumBytes: Int64, onWrite: (@Sendable () -> Void)? = nil) {
        let clamped = max(32 << 20, maximumBytes)
        Self.prepareDirectory(directory)
        lock.lock()
        storedDirectory = directory
        storedMaximumBytes = clamped
        storedOnWrite = onWrite
        lock.unlock()
        trimQueue.async { [weak self] in self?.trim() }
    }

    func setMaximumBytes(_ maximumBytes: Int64) {
        let clamped = max(32 << 20, maximumBytes)
        lock.lock()
        storedMaximumBytes = clamped
        lock.unlock()
        trimQueue.async { [weak self] in self?.trim() }
    }

    private static func prepareDirectory(_ dir: URL) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var url = dir
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        try? url.setResourceValues(rv)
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
        let notifyWrite = storedOnWrite
        lock.unlock()
        notifyWrite?()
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
        let budget = maximumBytes
        var all = entries()
        var total = all.reduce(0) { $0 + $1.size }
        guard total > budget else { return }
        all.sort { $0.date < $1.date }
        let target = budget * 8 / 10
        for entry in all where total > target {
            if (try? FileManager.default.removeItem(at: entry.url)) != nil { total -= entry.size }
        }
    }
}

/// Hosts that just failed at the transport level — or URL prefixes whose configured sources are all offline —
/// are skipped immediately instead of waiting out a timeout per poster (0 ms, 0 traffic).
final class ArtworkHostHealth: @unchecked Sendable {
    static let shared = ArtworkHostHealth()
    private let lock = NSLock()
    private var downUntil: [String: Date] = [:]
    private var offlinePrefixes: [(origin: String, path: String)] = []

    static func origin(_ url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        return "\(scheme)://\(host):\(port)"
    }

    static func normalizedPath(_ url: URL) -> String {
        var p = url.path
        while p.hasSuffix("/") { p.removeLast() }
        return p
    }

    func isDown(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let org = Self.origin(url)
        let path = Self.normalizedPath(url)
        if offlinePrefixes.contains(where: { prefix in
            guard prefix.origin == org else { return false }
            if prefix.path.isEmpty { return true }
            return path == prefix.path || path.hasPrefix(prefix.path + "/")
        }) {
            return true
        }
        guard let until = downUntil[org] else { return false }
        if until < Date() { downUntil[org] = nil; return false }
        return true
    }

    func markDown(_ url: URL) { lock.lock(); downUntil[Self.origin(url)] = Date().addingTimeInterval(60); lock.unlock() }
    func markUp(_ url: URL) { lock.lock(); downUntil[Self.origin(url)] = nil; lock.unlock() }

    /// Syncs offline URL prefixes (only prefixes where EVERY configured source under that prefix is offline
    /// and no other online/unknown source shares a subpath, so reverse-proxied or multi-account sources are never blocked).
    func syncOfflinePrefixes(_ prefixes: [(origin: String, path: String)]) {
        lock.lock()
        offlinePrefixes = prefixes
        lock.unlock()
    }
}

/// Memory-cached image loading shared by every poster / still / backdrop.
/// Memory holds images decoded at the size they are shown; remote bytes go through `ArtworkDiskCache`.
@MainActor
final class ArtworkLoader {
    static let shared = ArtworkLoader()
    /// Decode sizes (longest edge, pixels); views ask for the smallest bucket that covers them.
    static let buckets = [256, 512, 768, 1024, 1536, 2048, 2880]
    private let cache = NSCache<NSString, NSImage>()
    private let ambientCache = NSCache<NSString, NSImage>()
    private var inflight: [String: Task<CGImage?, Never>] = [:]
    private var fallbackInflight: [UUID: Task<CGImage?, Never>] = [:]
    private var ambientInflight: [String: (allowBackendFallback: Bool, task: Task<CGImage?, Never>)] = [:]
    private var prefetchTask: Task<Void, Never>?
    private nonisolated static let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false,
    ])

    init() {
        cache.totalCostLimit = 384 << 20
        cache.countLimit = 2_000
        ambientCache.totalCostLimit = 32 << 20
        ambientCache.countLimit = 32
    }

    /// Drops decoded images (used after clearing the disk tier).
    func clearMemory() {
        prefetchTask?.cancel()
        cache.removeAllObjects()
        ambientCache.removeAllObjects()
    }

    func cancelRouteReads() async {
        let tasks = Array(inflight.values)
        inflight.removeAll()
        let fallbackTasks = Array(fallbackInflight.values)
        fallbackInflight.removeAll()
        let ambTasks = ambientInflight.values.map(\.task)
        ambientInflight.removeAll()
        let prefetch = prefetchTask
        prefetchTask = nil
        prefetch?.cancel()
        for task in tasks { task.cancel() }
        for task in fallbackTasks { task.cancel() }
        for task in ambTasks { task.cancel() }
        for task in tasks { _ = await task.value }
        for task in fallbackTasks { _ = await task.value }
        for task in ambTasks { _ = await task.value }
        await prefetch?.value
    }

    static func bucket(for size: CGSize) -> Int {
        guard size.width > 0, size.height > 0 else { return 0 }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        // `.fill` may crop a differently shaped image, so leave headroom on the longest edge.
        let needed = Int(max(size.width, size.height) * scale * 1.5)
        return buckets.first { $0 >= needed } ?? buckets.last!
    }

    private func memoryKey(_ source: ArtworkSource, _ maxPixel: Int) -> NSString { "\(source.key)@\(maxPixel)" as NSString }

    private func ambientKey(_ source: ArtworkSource, maxPixel: Int, blurRadius: CGFloat, saturation: CGFloat) -> NSString {
        "\(source.key)@amb-\(maxPixel)-b\(Int((blurRadius * 10).rounded()))-s\(Int((saturation * 100).rounded()))" as NSString
    }

    func cached(_ source: ArtworkSource, maxPixel: Int = 1024) -> NSImage? { cache.object(forKey: memoryKey(source, maxPixel)) }

    func cachedAmbient(_ source: ArtworkSource, maxPixel: Int = 256, blurRadius: CGFloat = 6, saturation: CGFloat = 1.0) -> NSImage? {
        ambientCache.object(forKey: ambientKey(source, maxPixel: maxPixel, blurRadius: blurRadius, saturation: saturation))
    }

    private func startAmbientTask(for source: ArtworkSource,
                                  maxPixel: Int,
                                  blurRadius: CGFloat,
                                  saturation: CGFloat,
                                  allowBackendFallback: Bool) -> Task<CGImage?, Never> {
        Task<CGImage?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let baseImage: NSImage?
            if let existing = self.smallestCached(source) {
                baseImage = existing
            } else {
                baseImage = await self.image(for: source, maxPixel: maxPixel, allowBackendFallback: allowBackendFallback)
            }
            guard !Task.isCancelled, let baseImage else { return nil }
            var rect = NSRect(origin: .zero, size: baseImage.size)
            guard let baseCG = baseImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
            let renderTask = Task.detached(priority: .utility) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                return Self.renderAmbientCGImage(from: baseCG, maxPixel: maxPixel, blurRadius: blurRadius, saturation: saturation)
            }
            return await withTaskCancellationHandler {
                await renderTask.value
            } onCancel: {
                renderTask.cancel()
            }
        }
    }

    /// Decodes a low-resolution copy (reusing the smallest in-memory decoded image when available) and pre-blurs
    /// it off the main thread once, avoiding per-frame full-screen real-time GPU blur passes.
    func ambientImage(for source: ArtworkSource,
                      maxPixel: Int = 256,
                      blurRadius: CGFloat = 6,
                      saturation: CGFloat = 1.0,
                      allowBackendFallback: Bool = false) async -> NSImage? {
        let key = ambientKey(source, maxPixel: maxPixel, blurRadius: blurRadius, saturation: saturation)
        if let img = ambientCache.object(forKey: key) { return img }
        let id = key as String
        let entry: (allowBackendFallback: Bool, task: Task<CGImage?, Never>)
        if let existing = ambientInflight[id] {
            entry = existing
        } else {
            let created = startAmbientTask(for: source,
                                           maxPixel: maxPixel,
                                           blurRadius: blurRadius,
                                           saturation: saturation,
                                           allowBackendFallback: allowBackendFallback)
            entry = (allowBackendFallback, created)
            ambientInflight[id] = entry
        }
        var cg = await entry.task.value
        if ambientInflight[id]?.task == entry.task { ambientInflight[id] = nil }
        guard !Task.isCancelled else { return nil }
        if cg == nil, allowBackendFallback, !entry.allowBackendFallback {
            let fallbackEntry: (allowBackendFallback: Bool, task: Task<CGImage?, Never>)
            if let existing = ambientInflight[id], existing.allowBackendFallback {
                fallbackEntry = existing
            } else {
                let created = startAmbientTask(for: source,
                                               maxPixel: maxPixel,
                                               blurRadius: blurRadius,
                                               saturation: saturation,
                                               allowBackendFallback: true)
                fallbackEntry = (true, created)
                ambientInflight[id] = fallbackEntry
            }
            cg = await fallbackEntry.task.value
            if ambientInflight[id]?.task == fallbackEntry.task { ambientInflight[id] = nil }
            guard !Task.isCancelled else { return nil }
        }
        guard let cg else { return nil }
        if let img = ambientCache.object(forKey: key) { return img }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        ambientCache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
        return img
    }

    private nonisolated static func renderAmbientCGImage(from cg: CGImage,
                                                         maxPixel: Int,
                                                         blurRadius: CGFloat,
                                                         saturation: CGFloat) -> CGImage {
        var input = CIImage(cgImage: cg)
        let longest = max(input.extent.width, input.extent.height)
        if maxPixel > 0, longest > CGFloat(maxPixel) && longest > 0 {
            let ratio = CGFloat(maxPixel) / longest
            input = input.transformed(by: CGAffineTransform(scaleX: ratio, y: ratio))
        }
        let extent = input.extent.integral
        guard !extent.isEmpty else { return cg }
        guard blurRadius > 0.05 || abs(saturation - 1.0) > 0.01 else {
            return ciContext.createCGImage(input, from: extent) ?? cg
        }
        var current = input.clampedToExtent()
        if blurRadius > 0.05, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(current, forKey: kCIInputImageKey)
            blur.setValue(blurRadius, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage { current = out }
        }
        if abs(saturation - 1.0) > 0.01, let color = CIFilter(name: "CIColorControls") {
            color.setValue(current, forKey: kCIInputImageKey)
            color.setValue(saturation, forKey: kCIInputSaturationKey)
            if let out = color.outputImage { current = out }
        }
        let cropped = current.cropped(to: extent)
        return ciContext.createCGImage(cropped, from: extent) ?? cg
    }

    /// Smallest decoded size already in memory — avoids re-scaling huge hero images for low-res blur/palette passes.
    func smallestCached(_ source: ArtworkSource) -> NSImage? {
        for bucket in Self.buckets { if let image = cache.object(forKey: memoryKey(source, bucket)) { return image } }
        return nil
    }

    /// Any decoded size already in memory — shown immediately while the right size loads.
    func anyCached(_ source: ArtworkSource) -> NSImage? {
        for bucket in Self.buckets.reversed() { if let image = cache.object(forKey: memoryKey(source, bucket)) { return image } }
        return nil
    }

    /// First memory-cached image across a primary + fallback chain (0 network, 0 disk I/O).
    func anyCached(_ sources: [ArtworkSource]) -> NSImage? {
        for source in sources { if let image = anyCached(source) { return image } }
        return nil
    }

    func image(for source: ArtworkSource, maxPixel: Int = 1024, cacheOnly: Bool = false, allowBackendFallback: Bool = true) async -> NSImage? {
        let key = memoryKey(source, maxPixel)
        if let img = cache.object(forKey: key) { return img }
        // Stage 1 (local + disk cache + HTTP): prefetch and foreground share the exact same `inflight` key
        // so overlapping requests for the same poster never duplicate downloads or decodes.
        if cacheOnly {
            let backend = AppModel.shared.backend
            let preferEmbedded = AppModel.shared.prefs.preferEmbeddedArtwork
            let cg = await Task.detached(priority: .userInitiated) {
                await Self.load(source, maxPixel: maxPixel, backend: backend, preferEmbedded: preferEmbedded,
                                cacheOnly: true, allowBackendFallback: false)
            }.value
            guard let cg else { return nil }
            if let img = cache.object(forKey: key) { return img }
            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            cache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
            return img
        }
        let id = key as String
        let task: Task<CGImage?, Never>
        if let existing = inflight[id] { task = existing } else {
            let backend = AppModel.shared.backend
            let preferEmbedded = AppModel.shared.prefs.preferEmbeddedArtwork
            task = Task.detached(priority: .userInitiated) {
                await Self.load(source, maxPixel: maxPixel, backend: backend, preferEmbedded: preferEmbedded,
                                cacheOnly: false, allowBackendFallback: false)
            }
            inflight[id] = task
        }
        var cg = await task.value
        if inflight[id] == task { inflight[id] = nil }
        guard !Task.isCancelled else { return nil }
        // Stage 2 (foreground only): backend fallback (embedded cover / frame grab), coalesced inside `backend.artworkTasks`.
        if cg == nil, allowBackendFallback, case .library(let ref, _, _) = source {
            let backend = AppModel.shared.backend
            let preferEmbedded = AppModel.shared.prefs.preferEmbeddedArtwork
            let fallbackID = UUID()
            let fallbackTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard !Task.isCancelled else { return nil }
                guard let art = try? await backend.prepareArtwork(for: ref, preferEmbedded: preferEmbedded) else { return nil }
                guard !Task.isCancelled else { return nil }
                return Self.decode(file: art.url, maxPixel: maxPixel)
            }
            fallbackInflight[fallbackID] = fallbackTask
            defer { fallbackInflight[fallbackID] = nil }
            cg = await withTaskCancellationHandler {
                await fallbackTask.value
            } onCancel: {
                fallbackTask.cancel()
            }
        }
        guard !Task.isCancelled, let cg else { return nil }
        if let img = cache.object(forKey: key) { return img }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
        return img
    }

    /// Strictly sequential fallback loading with zero redundant traffic:
    /// - Offline items check every local/disk cache across the entire chain first (0 bytes network),
    ///   then fall back sequentially to reachable public URLs (never invoking backend probing/frame grabs).
    /// - Online items try each source in order (local/disk cache → network) and stop at the first hit.
    func image(for sources: [ArtworkSource], maxPixel: Int = 1024, isOffline: Bool = false) async -> NSImage? {
        var seen = Set<ArtworkSource>()
        let chain = sources.filter { $0.hasContent && seen.insert($0).inserted }
        guard !chain.isEmpty else { return nil }
        if isOffline {
            // Pass 1 (0 network): prefer any locally cached copy across the chain.
            for source in chain {
                if Task.isCancelled { return nil }
                if let img = await image(for: source, maxPixel: maxPixel, cacheOnly: true, allowBackendFallback: false) {
                    return img
                }
            }
            // Pass 2 (public fallback only): reachable public URLs (e.g. TMDB); known-offline servers skip in 0 ms.
            for source in chain {
                if Task.isCancelled { return nil }
                if let img = await image(for: source, maxPixel: maxPixel, cacheOnly: false, allowBackendFallback: false) {
                    return img
                }
            }
            return nil
        }
        for source in chain {
            if Task.isCancelled { return nil }
            if let img = await image(for: source, maxPixel: maxPixel, cacheOnly: false, allowBackendFallback: true) {
                return img
            }
        }
        return nil
    }

    /// Poster wall warm-up: decodes the first screenfuls into memory and pulls remote
    /// posters into the disk tier in the background (a few at a time), skipping unreachable hosts.
    func prefetch(_ sources: [ArtworkSource], decodeFirst: Int = 48, maxPixel: Int = 768, maxDiskWarm: Int = 1_000) {
        prefetchTask?.cancel()
        var seen = Set<ArtworkSource>()
        let unique = sources.filter { $0.hasContent && seen.insert($0).inserted }.prefix(max(decodeFirst, maxDiskWarm))
        guard !unique.isEmpty else { return }
        let head = Array(unique.prefix(decodeFirst))
        let tail = maxDiskWarm > decodeFirst
            ? Array(unique.dropFirst(decodeFirst).prefix(maxDiskWarm - decodeFirst).compactMap(\.remoteURL))
            : []
        let backend = AppModel.shared.backend
        prefetchTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                for (index, source) in head.enumerated() {
                    if index >= 4 { await group.next() }
                    if Task.isCancelled { break }
                    if let url = source.remoteURL, ArtworkHostHealth.shared.isDown(url) { continue }
                    group.addTask { @MainActor in _ = await self?.image(for: source, maxPixel: maxPixel, allowBackendFallback: false) }
                }
            }
            guard !Task.isCancelled, !tail.isEmpty else { return }
            let tailTask = Task.detached(priority: .utility) {
                await withTaskGroup(of: Void.self) { group in
                    for (index, url) in tail.enumerated() {
                        if index >= 4 { await group.next() }
                        if Task.isCancelled { break }
                        if ArtworkHostHealth.shared.isDown(url) { continue }
                        group.addTask { await Self.warmDisk(url, backend: backend) }
                    }
                }
            }
            await withTaskCancellationHandler {
                await tailTask.value
            } onCancel: {
                tailTask.cancel()
            }
        }
    }

    // MARK: - Loading (off the main thread)

    private nonisolated static func load(_ source: ArtworkSource, maxPixel: Int, backend: FreeFuseBackend,
                                         preferEmbedded: Bool, cacheOnly: Bool = false, allowBackendFallback: Bool = true) async -> CGImage? {
        switch source {
        case .remote(let url):
            guard let url else { return nil }
            if url.isFileURL { return decode(file: url, maxPixel: maxPixel) }
            return await remote(url, backend: backend, maxPixel: maxPixel, cacheOnly: cacheOnly)
        case .backdrop(let url, let path):
            if let path, let img = decode(path: path, maxPixel: maxPixel) { return img }
            if let s = url, let u = URL(string: s) {
                return u.isFileURL ? decode(file: u, maxPixel: maxPixel) : await remote(u, backend: backend, maxPixel: maxPixel, cacheOnly: cacheOnly)
            }
            return nil
        case .library(let ref, let url, let path):
            let generated = path.map { $0.contains("/generated/") } ?? false
            if let path, !generated, let img = decode(path: path, maxPixel: maxPixel) { return img }
            let link = url.flatMap(URL.init(string:))
            if let link, link.isFileURL, let img = decode(file: link, maxPixel: maxPixel) { return img }
            let http = link.flatMap { $0.scheme?.hasPrefix("http") == true || $0.scheme == ServerArtworkReference.scheme ? $0 : nil }
            if let http, let img = await remote(http, backend: backend, maxPixel: maxPixel, cacheOnly: true) { return img }
            // Backend copies of the server poster / embedded cover are as good as the URL and need no network.
            if let path, generated, http == nil || !isFrameGrab(path), let img = decode(path: path, maxPixel: maxPixel) { return img }
            if !cacheOnly, let http, let img = await remote(http, backend: backend, maxPixel: maxPixel) { return img }
            if let path, generated, let img = decode(path: path, maxPixel: maxPixel) { return img }
            guard !cacheOnly, allowBackendFallback else { return nil }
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

    /// Disk tier first (stale entries are shown and refreshed behind when online), then the network.
    /// When `cacheOnly` is true, strictly read-only: never upgrades resolution or triggers background refresh.
    private nonisolated static func remote(_ url: URL, backend: FreeFuseBackend, maxPixel: Int, cacheOnly: Bool = false) async -> CGImage? {
        let disk = ArtworkDiskCache.shared
        if let hit = disk.lookup(url) {
            if let img = decode(file: hit.file, maxPixel: maxPixel) {
                if cacheOnly { return img }
                // A copy stored at the poster size is too small for a hero: upgrade it once (online), else keep it.
                let wanted = min(maxPixel, disk.maximumPixel)
                if !hit.fullSize, max(img.width, img.height) == ArtworkDiskCache.standardPixel, wanted > ArtworkDiskCache.standardPixel,
                   let data = await download(url, backend: backend), let file = disk.store(data, for: url, pixel: wanted),
                   let better = decode(file: file, maxPixel: maxPixel) {
                    return better
                }
                if hit.stale, !ArtworkHostHealth.shared.isDown(url), disk.beginRefresh(url) {
                    Task.detached(priority: .background) {
                        defer { disk.endRefresh(url) }
                        if let data = await download(url, backend: backend) { disk.store(data, for: url, pixel: wanted) }
                    }
                }
                return img
            }
            if !cacheOnly { disk.remove(url) }
        }
        guard !cacheOnly, let data = await download(url, backend: backend) else { return nil }
        if let file = disk.store(data, for: url, pixel: maxPixel), let img = decode(file: file, maxPixel: maxPixel) { return img }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decode(source, maxPixel: maxPixel)
    }

    private nonisolated static func warmDisk(_ url: URL, backend: FreeFuseBackend) async {
        let disk = ArtworkDiskCache.shared
        guard !url.isFileURL, disk.lookup(url) == nil, let data = await download(url, backend: backend) else { return }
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

    private nonisolated static func download(_ url: URL, backend: FreeFuseBackend) async -> Data? {
        let health = ArtworkHostHealth.shared
        guard !health.isDown(url) else { return nil }
        var req = URLRequest(url: url)
        req.setValue("FreeFuse/1.0", forHTTPHeaderField: "User-Agent")
        do {
            if let data = try await backend.readRoutedArtwork(url) {
                health.markUp(url)
                return data.isEmpty ? nil : data
            }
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
    /// Whether this source points to anything worth loading (avoids dead entries in fallback chains).
    var hasContent: Bool {
        switch self {
        case .remote(let url): url != nil
        case .backdrop(let url, let path): (path != nil && !(path?.isEmpty ?? true)) || (url != nil && !(url?.isEmpty ?? true))
        case .library: true
        }
    }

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

/// Pure SwiftUI vector/gradient placeholder (0 disk, 0 bitmap memory, no offscreen blur).
/// Looks composed and cinematic in both Light and Dark modes instead of a washed-out blank box.
struct ArtworkPlaceholder: View {
    let symbol: String
    var title: String? = nil
    var seed: String = ""

    private static let palettes: [(Color, Color)] = [
        (Color(red: 0.14, green: 0.17, blue: 0.23), Color(red: 0.08, green: 0.10, blue: 0.15)), // Midnight slate
        (Color(red: 0.16, green: 0.19, blue: 0.27), Color(red: 0.10, green: 0.12, blue: 0.18)), // Deep steel
        (Color(red: 0.17, green: 0.16, blue: 0.24), Color(red: 0.10, green: 0.09, blue: 0.15)), // Charcoal indigo
        (Color(red: 0.13, green: 0.20, blue: 0.22), Color(red: 0.08, green: 0.12, blue: 0.14)), // Smoky teal
        (Color(red: 0.20, green: 0.18, blue: 0.17), Color(red: 0.12, green: 0.10, blue: 0.10)), // Warm charcoal
        (Color(red: 0.19, green: 0.16, blue: 0.20), Color(red: 0.11, green: 0.09, blue: 0.12)), // Dark plum slate
    ]

    private var palette: (Color, Color) {
        let hash = seed.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return Self.palettes[Int(hash % UInt64(Self.palettes.count))]
    }

    var body: some View {
        let pair = palette
        ZStack {
            LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [.white.opacity(0.08), .clear], center: .topLeading, startRadius: 8, endRadius: 220)
            VStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 24, weight: .medium))
                    .foregroundStyle(.white.opacity(0.42))
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.62))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 16)
                }
            }
        }
        .overlay(Rectangle().stroke(.white.opacity(0.06), lineWidth: 0.5))
    }
}

/// Async image with a refined dark gradient placeholder and sequential fallback chain;
/// `blur` implements Infuse's spoiler protection.
struct ArtworkImage: View {
    let source: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    var contentMode: ContentMode = .fill
    var placeholderSymbol = "film"
    var placeholderTitle: String? = nil
    var blur: Bool = false
    var isOffline: Bool = false
    var alignment: Alignment = .center
    @State private var image: NSImage?
    @State private var shownKey: String?
    @State private var pixel = 0

    private var chain: [ArtworkSource] { fallbacks.isEmpty ? [source] : [source] + fallbacks }
    private var chainKey: String { chain.map(\.key).joined(separator: "|") }

    private struct LoadKey: Hashable { let sources: [ArtworkSource]; let pixel: Int; let isOffline: Bool }

    var body: some View {
        // A previous decode of this exact chain (any size) is shown at once — no placeholder flash on scroll-back.
        let shown = shownKey == chainKey ? image : ArtworkLoader.shared.anyCached(chain)
        // Color.clear takes exactly the proposed size; the image overlays it, so `.fill` can never grow the layout.
        Color.clear
            .overlay(alignment: shown != nil ? alignment : .center) {
                if let shown {
                    Image(nsImage: shown).resizable().aspectRatio(contentMode: contentMode)
                        .blur(radius: blur ? 18 : 0)
                } else {
                    ArtworkPlaceholder(symbol: placeholderSymbol, title: placeholderTitle, seed: placeholderTitle ?? source.key)
                }
            }
            .clipped()
            .onGeometryChange(for: Int.self) { ArtworkLoader.bucket(for: $0.size) } action: { pixel = $0 }
            .task(id: LoadKey(sources: chain, pixel: pixel, isOffline: isOffline)) {
                guard pixel > 0 else { return }
                let targetKey = chainKey
                if shownKey != targetKey { image = nil; shownKey = nil }
                if let img = await ArtworkLoader.shared.image(for: chain, maxPixel: pixel, isOffline: isOffline), !Task.isCancelled {
                    image = img; shownKey = targetKey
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
