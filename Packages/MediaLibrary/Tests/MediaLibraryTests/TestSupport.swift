import Foundation
@testable import MediaLibrary

enum Fixtures {
    static func url(_ name: String) -> URL {
        Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures")!
    }

    static func data(_ name: String) throws -> Data { try Data(contentsOf: url(name)) }

    /// `…/freefuse/Samples`, found relative to this source file.
    static var samplesURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // MediaLibraryTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // MediaLibrary
            .deletingLastPathComponent()   // Packages
            .deletingLastPathComponent()   // freefuse
            .appendingPathComponent("Samples")
    }
}

/// Serves fixture files by URL path and records requests.
final class StubHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var routes: [String: (Int, Data)] = [:]
    private(set) var requests: [URLRequest] = []

    func route(_ path: String, fixture: String, status: Int = 200) throws {
        lock.withLock { routes[path] = (status, (try? Fixtures.data(fixture)) ?? Data()) }
    }

    func route(_ path: String, data: Data, status: Int = 200) {
        lock.withLock { routes[path] = (status, data) }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let (status, data) = lock.withLock { () -> (Int, Data) in
            requests.append(request)
            return routes[url.path] ?? (404, Data("{}".utf8))
        }
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    var requestedPaths: [String] { lock.withLock { requests.compactMap { $0.url?.path } } }
}

/// Fake prober: 1080p SDR h264 for everything, counts calls.
final class CountingProber: MediaProber, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [URL] = []
    var result: ProbeResult

    init(result: ProbeResult = ProbeResult(duration: 3600, width: 1920, height: 1080, videoCodec: "h264",
                                           audioCodec: "aac", container: "matroska", hdrType: .sdr)) {
        self.result = result
    }

    var calls: [URL] { lock.withLock { _calls } }

    func probe(url: URL) async throws -> ProbeResult {
        lock.withLock { _calls.append(url) }
        return result
    }
}

/// Creates an empty temporary directory, removed by `cleanup()`.
struct TempDir {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("MediaLibraryTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    @discardableResult
    func file(_ relative: String, contents: String = "x") throws -> URL {
        let file = url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: file)
        return file
    }

    func cleanup() { try? FileManager.default.removeItem(at: url) }
}

/// Scans `Samples/Movies` and `Samples/TV Shows` (two sources, like a real
/// library; `Samples/Engine` holds player test clips and is not media) with
/// the real ffprobe when available. The summary is the sum of both scans.
func scanSamples(metadata: MetadataManager? = nil) async throws -> (LibraryDatabase, LibraryStore, ScanSummary) {
    let db = try LibraryDatabase.inMemory()
    let ffprobeAvailable = FFProbeMediaProber.defaultExecutablePaths.contains {
        FileManager.default.isExecutableFile(atPath: $0)
    }
    let prober: any MediaProber = ffprobeAvailable ? FFProbeMediaProber() : CountingProber()
    let scanner = LibraryScanner(database: db, prober: prober, metadata: metadata)
    await scanner.setPreCacheDetailsForProtectedDisks(true)
    var summary = ScanSummary()
    for folder in ["Movies", "TV Shows"] {
        let source = try await scanner.addLocalSource(name: folder,
                                                      path: Fixtures.samplesURL.appendingPathComponent(folder).path)
        let s = try await scanner.scanAndWait(sourceID: source.id!)
        summary.filesFound += s.filesFound
        summary.added += s.added
        summary.newMovieIDs += s.newMovieIDs
        summary.newSeriesIDs += s.newSeriesIDs
        summary.errors += s.errors
    }
    return (db, LibraryStore(database: db), summary)
}
