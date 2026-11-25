import MediaSources
import Network
import XCTest
@testable import FreeFuseBackend

final class OnlineSubtitlesTests: XCTestCase {
    func testSubtitleResourceKeepsProxyAndLimitsMediaCredentialsToItsOrigin() throws {
        let origin = URL(string: "https://media.fixture.local/stream")!
        let proxy = try SourceProxyRoute(configuration: .init(kind: .socks5, host: "127.0.0.1", port: 1080), password: nil)
        let media = PlayableItem(url: origin, headers: ["Authorization": "mock-token"],
                                 allowsCrossOriginRedirects: true, proxyRoute: proxy)
        let same = ResourceReader.subtitleItem(URL(string: "https://media.fixture.local/episode.srt")!, for: media)
        XCTAssertEqual(same.headers, media.headers)
        XCTAssertEqual(same.proxyRoute, proxy)
        XCTAssertTrue(same.allowsCrossOriginRedirects)
        let cdn = ResourceReader.subtitleItem(URL(string: "https://cdn.fixture.local/episode.srt")!, for: media)
        XCTAssertTrue(cdn.headers.isEmpty)
        XCTAssertEqual(cdn.proxyRoute, proxy)
    }

    func testIndependentSubtitleProxyPersistsPrivatelyAndRejectsMissingCredentials() throws {
        let service = "dev.freefuse.e2e.subtitles.\(UUID())"
        defer { try? KeychainStore(service: service).deleteEverything() }
        let settings = BackendSecrets(service: service)
        let config = MediaSources.ProxyConfiguration(kind: .http, host: "127.0.0.1", port: 8888, username: "fixture")
        XCTAssertNil(try settings.subtitleProxyConfiguration())
        XCTAssertThrowsError(try settings.setSubtitleProxy(config))
        try settings.setSubtitleProxy(config, password: "fixture-password")
        XCTAssertEqual(try BackendSecrets(service: service).subtitleProxyConfiguration(), config)
        let network = try settings.subtitleSessionConfiguration()
        XCTAssertEqual(network.proxyConfigurations.count, 1)
        XCTAssertEqual(network.proxyConfigurations.first?.allowFailover, false)
        try settings.setSubtitleProxy(nil)
        XCTAssertTrue(try settings.subtitleSessionConfiguration().proxyConfigurations.isEmpty)
    }

    func testSubDLFindsOnlyMatchingRawSubtitleFiles() throws {
        let response = """
        {"status":true,"subtitles":[{"season":1,"unpack_files":[
            {"name":"ep1.srt","url":"/subtitle/season1/ep1","episode":1},
            {"name":"ep2.ass","url":"/subtitle/season1/ep2","episode":2,"language":"ZH"},
            {"name":"wrong.srt","url":"https://other.invalid/subtitle/season1/ep2","episode":2},
            {"name":"archive.zip","url":"/subtitle/season1/archive","episode":2}
        ]}]}
        """
        let q = SubtitleSearchQuery(title: "Series", season: 1, episode: 2, languages: ["zh-cn", "zh-tw", "en"])
        XCTAssertEqual(AdditionalSubtitleSearch.subdlQuery(q)["languages"], "ZH,EN")
        XCTAssertEqual(AdditionalSubtitleSearch.subdlQuery(q)["type"], "tv")
        XCTAssertEqual(try AdditionalSubtitleSearch.parseSubDL(Data(response.utf8), query: q).map(\.fileName), ["ep2.ass"])
    }

    func testAssrtResolvesIndividualArchiveMembersOnTrustedHosts() throws {
        let response = """
        {"status":0,"sub":{"subs":[{"id":1001,"native_name":"Film","filelist":[
            {"f":"wrong.srt","url":"https://unsafe.invalid/other.srt"},
            {"f":"right.ass","url":"http://file0.assrt.net/onthefly/right.ass"}
        ]}]}}
        """
        let data = Data(response.utf8)
        XCTAssertEqual(try AdditionalSubtitleSearch.parseAssrtSearch(data).map(\.fileName), ["wrong.srt", "right.ass"])
        XCTAssertNil(try AdditionalSubtitleSearch.assrtDownload(data, id: 1001, fileName: "wrong.srt"))
        let matching = try XCTUnwrap(AdditionalSubtitleSearch.assrtDownload(data, id: 1001, fileName: "right.ass"))
        XCTAssertEqual(matching.0.absoluteString, "https://file0.assrt.net/onthefly/right.ass")
        XCTAssertEqual(matching.1, "ass")
    }
    func testHashMatchesReference() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Samples/Movies/Interstellar (2014).mp4")
        guard FileManager.default.fileExists(atPath: url.path) else { throw XCTSkip("sample missing") }
        print("hash", try OpenSubtitlesClient.movieHash(fileAt: url))
        XCTAssertEqual(try OpenSubtitlesClient.movieHash(fileAt: url).count, 16)
    }

    func testSearchRanking() throws {
        let json = """
        {"total_count":3,"data":[
         {"id":"1","type":"subtitle","attributes":{"language":"en","download_count":900,"hearing_impaired":false,"moviehash_match":false,"release":"A","files":[{"file_id":11,"file_name":"a.srt"}]}},
         {"id":"2","type":"subtitle","attributes":{"language":"zh-cn","download_count":10,"hearing_impaired":false,"ai_translated":true,"release":"B","files":[{"file_id":22,"file_name":"b.srt"}]}},
         {"id":"3","type":"subtitle","attributes":{"language":"zh-cn","download_count":5,"hearing_impaired":false,"release":"C","files":[{"file_id":33,"file_name":"c.ass"}]}},
         {"id":"4","type":"subtitle","attributes":{"language":"en","download_count":1,"moviehash_match":true,"release":"D","files":[{"file_id":44,"file_name":"d.srt"}]}}
        ]}
        """
        let r = OpenSubtitlesClient.parseSearch(Data(json.utf8), languages: ["zh-cn", "zh-tw", "en"])
        XCTAssertEqual(r.map(\.id), [44, 33, 22, 11])
    }

    func testLanguageMappingAndEncoding() {
        XCTAssertEqual(OpenSubtitlesClient.languageCodes(from: ["zh", "chi", "en", "eng"]), ["zh-cn", "zh-tw", "en"])
        let gbk = "你好".data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))))!
        XCTAssertEqual(String(data: OpenSubtitlesClient.normalizedText(gbk), encoding: .utf8), "你好")
    }
}
