import Foundation
import Testing
@testable import MediaSources

@Suite("WebDAV PROPFIND parsing")
struct WebDAVParsingTests {
    @Test("wsgidav (ns0: prefix, split propstat with 404)")
    func wsgidav() throws {
        let res = try WebDAVXMLParser.parse(Fixture.data("webdav_wsgidav.xml"))
        #expect(res.count == 8)
        let src = WebDAVSource(baseURL: URL(string: "http://127.0.0.1:8081/")!)
        let entries = src.entries(from: res, listing: "/Movies")
        #expect(entries.count == 7) // folder itself dropped
        #expect(entries.prefix(2).allSatisfy { $0.isDirectory }) // folders first
        let inception = try #require(entries.first { $0.name == "Inception (2010).mkv" })
        #expect(inception.size == 13_259_513)
        #expect(inception.path == "/Movies/Inception (2010).mkv")
        #expect(!inception.isDirectory)
        #expect(inception.isVideo)
        #expect(inception.modified != nil)
        let matrix = try #require(entries.first { $0.name == "The Matrix (1999)" })
        #expect(matrix.isDirectory && matrix.size == nil)
        #expect(entries.filter(\.isSubtitle).count == 2)
    }

    @Test("Apache mod_dav (lp1:/g0: prefixes, percent-encoded UTF-8, base path)")
    func apache() throws {
        let res = try WebDAVXMLParser.parse(Fixture.data("webdav_apache.xml"))
        #expect(res.count == 4)
        let root = res[0]
        #expect(root.isCollection)
        #expect(root.etag == "\"1000-5f1e0a3c4b2c0\"")
        let src = WebDAVSource(baseURL: URL(string: "https://nas.local/dav/media/")!)
        let entries = src.entries(from: res, listing: "/TV Shows")
        #expect(entries.map(\.name) == ["Breaking Bad", "黑镜 S01E01.mkv", "黑镜 S01E01.zh.srt"])
        #expect(entries[1].path == "/TV Shows/黑镜 S01E01.mkv")
        #expect(entries[1].size == 734_003_200)
        let date = try #require(entries[1].modified)
        #expect(date == Date(timeIntervalSince1970: 1_793_520_000)) // Sun, 01 Nov 2026 08:00:00 GMT
        let subs = SourcePath.sidecarSubtitles(for: entries[1], in: entries)
        #expect(subs.map(\.name) == ["黑镜 S01E01.zh.srt"])
    }

    @Test("nginx (root listing, displayname with entities, reserved characters)")
    func nginx() throws {
        let res = try WebDAVXMLParser.parse(Fixture.data("webdav_nginx.xml"))
        let src = WebDAVSource(baseURL: URL(string: "http://nginx.lan:8080")!)
        let entries = src.entries(from: res, listing: "/")
        #expect(entries.count == 2)
        #expect(entries[0].name == "Movies" && entries[0].isDirectory)
        #expect(entries[1].name == "Big Buck Bunny [1080p] & more.mp4")
        #expect(entries[1].size == 276_134_947)
        #expect(res[2].displayName == "Big Buck Bunny [1080p] & more.mp4")
    }

    @Test("IIS (default namespace, absolute href URLs, iscollection)")
    func iis() throws {
        let res = try WebDAVXMLParser.parse(Fixture.data("webdav_iis.xml"))
        #expect(res.count == 3)
        #expect(res[1].isCollection) // only <iscollection>1</iscollection>, empty resourcetype
        #expect(!res[2].isCollection)
        #expect(res[2].path == "/share/movie.m2ts")
        let src = WebDAVSource(baseURL: URL(string: "http://files.example.com/share/")!)
        let entries = src.entries(from: res, listing: "/")
        #expect(entries.map(\.name) == ["Concert Films", "movie.m2ts"])
        #expect(entries[1].size == 1_073_741_824)
    }

    @Test("Nextcloud/sabre (d: prefix, lowercase escapes, 403 response skipped)")
    func nextcloud() throws {
        let res = try WebDAVXMLParser.parse(Fixture.data("webdav_nextcloud.xml"))
        #expect(res.count == 2)
        let src = WebDAVSource(baseURL: URL(string: "https://cloud.example.com/remote.php/dav/files/alice/")!)
        let entries = src.entries(from: res, listing: "/Videos")
        #expect(entries.count == 1)
        #expect(entries[0].name == "Café Society (2016).mkv")
        #expect(entries[0].size == 2_147_483_648)
        #expect(entries[0].path == "/Videos/Café Society (2016).mkv")
    }

    @Test("malformed XML throws")
    func malformed() {
        #expect(throws: MediaSourceError.self) {
            try WebDAVXMLParser.parse(Data("<D:multistatus xmlns:D=\"DAV:\"><D:response>".utf8))
        }
    }

    @Test("URL building percent-encodes each component")
    func urlBuilding() {
        let base = URL(string: "http://h:8081/dav/")!
        let u = base.appendingSourcePath("/TV Shows/黑镜/a#b?.mkv")
        #expect(u.absoluteString == "http://h:8081/dav/TV%20Shows/%E9%BB%91%E9%95%9C/a%23b%3F.mkv")
        #expect(u.requestTarget == "/dav/TV%20Shows/%E9%BB%91%E9%95%9C/a%23b%3F.mkv")
        #expect(base.appendingSourcePath("/", directory: true).absoluteString == "http://h:8081/dav/")
    }
}

@Suite("Source paths")
struct SourcePathTests {
    @Test func normalize() {
        #expect(SourcePath.normalize("") == "/")
        #expect(SourcePath.normalize("a//b/./c/../d/") == "/a/b/d")
        #expect(SourcePath.parent("/a/b") == "/a")
        #expect(SourcePath.parent("/a") == "/")
        #expect(SourcePath.join("/a", "b c") == "/a/b c")
    }

    @Test func sidecars() {
        let v = SourceEntry(name: "Interstellar (2014).mp4", isDirectory: false, path: "/Interstellar (2014).mp4")
        let sibs = ["Interstellar (2014).en.srt", "Interstellar (2014).zh.srt", "Interstellar (2014).ass",
                    "Interstellar.2.srt", "Other.srt", "Interstellar (2014).nfo"]
            .map { SourceEntry(name: $0, isDirectory: false, path: "/" + $0) }
        #expect(SourcePath.sidecarSubtitles(for: v, in: sibs).map(\.name) ==
                ["Interstellar (2014).ass", "Interstellar (2014).en.srt", "Interstellar (2014).zh.srt"])
    }

    @Test("LocalSource lists Samples/ and finds sidecar subtitles")
    func local() async throws {
        guard FileManager.default.fileExists(atPath: Env.samples.path) else { return }
        let src = LocalSource(rootURL: Env.samples)
        let root = try await src.list(path: "/")
        #expect(Set(root.map(\.name)).isSuperset(of: ["Movies", "TV Shows"]))
        #expect(root.allSatisfy { $0.isDirectory })
        let movies = try await src.list(path: "/Movies")
        let inter = try #require(movies.first { $0.name == "Interstellar (2014).mp4" })
        let p = try await src.playable(for: inter)
        #expect(p.url.isFileURL)
        #expect(p.externalSubtitles.map(\.lastPathComponent) == ["Interstellar (2014).en.srt", "Interstellar (2014).zh.srt"])
        await #expect(throws: MediaSourceError.notFound("/Nope")) { try await src.list(path: "/Nope") }
    }
}
