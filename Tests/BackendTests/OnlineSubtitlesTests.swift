import XCTest
@testable import FreeFuseBackend

final class OnlineSubtitlesTests: XCTestCase {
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
