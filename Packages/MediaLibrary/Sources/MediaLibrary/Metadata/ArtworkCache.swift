import CryptoKit
import Foundation
import ImageIO

/// Downloads artwork into `~/Library/Caches/FreeFuse/artwork`, one file per
/// URL, named after the SHA-256 of the URL. Concurrent requests for the same
/// URL share a single download. `file://` URLs are returned unchanged.
public actor ArtworkCache {
    public nonisolated let directory: URL
    let http: any HTTPClient
    public let maximumBytes: Int64
    private var inFlight: [URL: Task<URL, any Error>] = [:]

    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("artwork", isDirectory: true)
    }

    public init(directory: URL = ArtworkCache.defaultDirectory(), http: any HTTPClient = URLSessionHTTPClient(), maximumBytes: Int64 = 512 << 20) {
        self.directory = directory
        self.http = http
        self.maximumBytes = max(1, maximumBytes)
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

    /// Local file for `url`, downloading it if needed.
    public func localURL(for url: URL) async throws -> URL {
        if let cached = cachedFileURL(for: url) { return cached }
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
        return url
    }

    /// Total size of the cache in bytes.
    public func diskUsage() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public func evict(protecting: URL? = nil) throws {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        let entries = files.compactMap { file -> (URL, Int64, Date)? in
            guard let info = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (file, Int64(info.fileSize ?? 0), info.contentModificationDate ?? .distantPast)
        }.sorted { $0.2 < $1.2 }
        var total = entries.reduce(Int64(0)) { $0 + $1.1 }
        for (url, size, _) in entries where total > maximumBytes && url != protecting {
            try fm.removeItem(at: url); total -= size
        }
    }

    public func removeAll() throws {
        inFlight.values.forEach { $0.cancel() }; inFlight.removeAll()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}
