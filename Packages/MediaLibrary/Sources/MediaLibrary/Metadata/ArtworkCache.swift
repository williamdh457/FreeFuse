import CryptoKit
import Foundation
import ImageIO

/// Downloads artwork into persistent L1 artwork directory (or custom directory),
/// one file per URL, named after the SHA-256 of the URL.
/// Concurrent requests for the same URL share a single download. `file://` URLs are returned unchanged.
public actor ArtworkCache {
    public nonisolated let directory: URL
    let http: any HTTPClient
    public private(set) var maximumBytes: Int64
    private var inFlight: [URL: Task<URL, any Error>] = [:]
    private var onWrite: (@Sendable () async -> Void)?

    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("artwork", isDirectory: true)
    }

    public static func defaultPersistentDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("PersistentCache", isDirectory: true)
            .appendingPathComponent("artwork", isDirectory: true)
    }

    public init(directory: URL = ArtworkCache.defaultDirectory(), http: any HTTPClient = URLSessionHTTPClient(), maximumBytes: Int64 = 512 << 20) {
        self.directory = directory
        self.http = http
        self.maximumBytes = max(1, maximumBytes)
    }

    public func setMaximumBytes(_ bytes: Int64) {
        self.maximumBytes = max(1, bytes)
    }

    public func setOnWrite(_ handler: (@Sendable () async -> Void)?) {
        self.onWrite = handler
    }

    /// Where `url` is (or would be) stored.
    public nonisolated func cacheFileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        var ext = url.pathExtension.lowercased()
        if ext.isEmpty || ext.count > 5 { ext = "jpg" }
        return directory.appendingPathComponent("\(digest).\(ext)")
    }

    /// Cached copy if it exists, without downloading.
    public nonisolated func cachedFileURL(for url: URL) -> URL? {
        if url.isFileURL { return url }
        let file = cacheFileURL(for: url)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Updates modification timestamp at most once per hour so LRU tracks real hits with minimal writes.
    public nonisolated func touch(url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date else { return }
        let now = Date()
        if now.timeIntervalSince(modified) > 3600 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
    }

    /// Local file for `url`, downloading it if needed.
    public func localURL(for url: URL) async throws -> URL {
        if let cached = cachedFileURL(for: url) {
            touch(url: cached)
            return cached
        }
        if let task = inFlight[url] { return try await task.value }
        let destination = cacheFileURL(for: url)
        let directory = directory
        let http = http
        let task = Task<URL, any Error> {
            let (data, response) = try await http.data(for: URLRequest(url: url))
            guard (200..<300).contains(response.statusCode), !data.isEmpty, data.count <= 16 << 20, CGImageSourceCreateWithData(data as CFData, nil).map({ CGImageSourceGetCount($0) > 0 }) == true else {
                throw MetadataError.http(status: response.statusCode, url: url.absoluteString)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            return destination
        }
        inFlight[url] = task
        defer { inFlight[url] = nil }
        let url = try await task.value
        try evict(protecting: url)
        await onWrite?()
        return url
    }

    /// Total size of the cache in bytes.
    public func diskUsage() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public func evict(protecting: URL? = nil) throws {
        var protected = Set<URL>()
        if let protecting { protected.insert(protecting.standardizedFileURL) }
        try evict(protectingURLs: protected, targetBytes: nil)
    }

    public func evict(protectingURLs: Set<URL>, targetBytes: Int64? = nil) throws {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let entries = files.compactMap { file -> (URL, Int64, Date)? in
            guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (file, Int64(info.fileSize ?? 0), info.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        guard total > maximumBytes else { return }
        let goal = min(maximumBytes, max(0, targetBytes ?? maximumBytes))
        let protected = Set(protectingURLs.map(\.standardizedFileURL))
        for (url, size, _) in entries where total > goal && !protected.contains(url.standardizedFileURL) {
            try fm.removeItem(at: url); total -= size
        }
        if total > maximumBytes {
            for (url, size, _) in entries where total > goal && protected.contains(url.standardizedFileURL) {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url); total -= size
                }
            }
        }
    }

    public func removeAll() throws {
        inFlight.values.forEach { $0.cancel() }; inFlight.removeAll()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}
