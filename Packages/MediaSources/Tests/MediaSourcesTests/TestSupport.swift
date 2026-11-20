import Foundation
@testable import MediaSources

enum Fixture {
    static func data(_ name: String) throws -> Data {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        guard let url = Bundle.module.url(forResource: base, withExtension: ext, subdirectory: "Fixtures") else {
            throw MediaSourceError.notFound("fixture \(name)")
        }
        return try Data(contentsOf: url)
    }

    static func json<T: Decodable>(_ type: T.Type, _ name: String) throws -> T {
        try JSONDecoder().decode(T.self, from: data(name))
    }
}

enum Env {
    /// Integration tests run only with FREEFUSE_IT=1 (and the servers from scripts/run_test_servers.sh up).
    static var integration: Bool { ProcessInfo.processInfo.environment["FREEFUSE_IT"] == "1" }

    /// Repo root (…/freefuse), derived from this file's location.
    static var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent() // MediaSourcesTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // MediaSources
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // freefuse
    }

    static var samples: URL { repoRoot.appendingPathComponent("Samples", isDirectory: true) }

    static let user = ProcessInfo.processInfo.environment["FREEFUSE_IT_USER"] ?? "ffuser"
    static let password = ProcessInfo.processInfo.environment["FREEFUSE_IT_PASS"] ?? "ffpass"
    static let host = ProcessInfo.processInfo.environment["FREEFUSE_IT_HOST"] ?? "127.0.0.1"
}

/// Fetch the first `length` bytes of a playable HTTP item with a Range request.
func readPrefix(_ item: PlayableItem, length: Int = 1 << 20) async throws -> (status: Int, data: Data, headers: [AnyHashable: Any]) {
    if item.url.isFileURL {
        let h = try FileHandle(forReadingFrom: item.url)
        defer { try? h.close() }
        return (200, try h.read(upToCount: length) ?? Data(), [:])
    }
    var req = URLRequest(url: item.url)
    for (k, v) in item.headers { req.setValue(v, forHTTPHeaderField: k) }
    req.setValue("bytes=0-\(length - 1)", forHTTPHeaderField: "Range")
    let cfg = URLSessionConfiguration.ephemeral
    cfg.urlCredentialStorage = nil
    let (data, resp) = try await URLSession(configuration: cfg).data(for: req)
    let http = resp as! HTTPURLResponse
    return (http.statusCode, data, http.allHeaderFields)
}
