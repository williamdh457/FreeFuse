import Foundation
import GRDB
import MediaLibrary
import XCTest
@testable import FreeFuseBackend

final class FreeFuseLinkTests: XCTestCase {
    func testPlaybackLinkPreservesSignedURLsAndSubtitle() throws {
        let media = try XCTUnwrap(URL(string: "https://media.example.invalid/video.mp4?a=1&b=hello%20world"))
        let subtitle = try XCTUnwrap(URL(string: "https://subs.example.invalid/movie.SRT?signature=abc%2B123"))
        var link = try XCTUnwrap(URLComponents(string: "freefuse://x-callback-url/play"))
        link.queryItems = [URLQueryItem(name: "url", value: media.absoluteString),
                           URLQueryItem(name: "sub", value: subtitle.absoluteString),
                           URLQueryItem(name: "position", value: "10.25")]
        XCTAssertEqual(FreeFuseLink(try XCTUnwrap(link.url)), .play(media, subtitle: subtitle, start: 10.25))
        XCTAssertEqual(parse("freefuse://play?url=file:///tmp/test.mkv&sub=file:///tmp/test.ass&time=4"),
                       .play(URL(fileURLWithPath: "/tmp/test.mkv"), subtitle: URL(fileURLWithPath: "/tmp/test.ass"), start: 4))
    }

    func testLibraryAndSearchLinks() {
        XCTAssertEqual(parse("freefuse://movie?id=12"), .movie(tmdbID: 12, play: false))
        XCTAssertEqual(parse("freefuse://movie/12?play"), .movie(tmdbID: 12, play: true))
        XCTAssertEqual(parse("freefuse://series/42"), .series(tmdbID: 42, season: nil, episode: nil, play: false))
        XCTAssertEqual(parse("freefuse://series/42-2"), .series(tmdbID: 42, season: 2, episode: nil, play: false))
        XCTAssertEqual(parse("freefuse://series/42-0-3?play=1"), .series(tmdbID: 42, season: 0, episode: 3, play: true))
        XCTAssertEqual(parse("freefuse://search?q=%20%E7%BE%8E%E5%89%A7%20"), .search("美剧"))
        XCTAssertEqual(FreeFuseLink.searchQuery(String(repeating: "长", count: 200))?.count, 160)
    }

    func testMalformedLinksDoNotProduceAnyAction() {
        for value in [
            "freefuse://play?time=notanumber", "freefuse://play?url=https://domain.invalid/a&time=NaN",
            "freefuse://play?url=https://domain.invalid/a&time=-1", "freefuse://play?url=video.mkv",
            "freefuse://play?url=freefuse://play", "freefuse://play?url=https://u:p@domain.invalid/a",
            "freefuse://play?url=https://domain.invalid/a&sub=file:///tmp/a.srt",
            "freefuse://play?url=https://domain.invalid/a&sub=https://domain.invalid/a.zip",
            "freefuse://play?url=https://domain.invalid/a&url=https://domain.invalid/b",
            "freefuse://x-callback-url/ignored/play?url=https://domain.invalid/a",
            "freefuse://series/42--3", "freefuse://series/42-2-1-7", "freefuse://movie/0", "freefuse://search?q=%20"
        ] { XCTAssertNil(parse(value), value) }
    }

    func testDirectPlaybackDescriptorCarriesTheExplicitSidecarBeforeOpening() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir, onlineMetadata: false))
        let media = try XCTUnwrap(URL(string: "https://media.example.invalid/movie"))
        let subtitle = try XCTUnwrap(URL(string: "https://subs.example.invalid/movie.vtt"))
        let session = await backend.playback(url: media, startTime: 13, subtitle: subtitle)
        let playable = await session.currentPlayable
        XCTAssertEqual(playable.url, media)
        XCTAssertEqual(playable.externalSubtitles, [subtitle])
        XCTAssertEqual(playable.resumePosition, 13)
        XCTAssertTrue(ResourceReader.subtitleItem(subtitle, for: playable).headers.isEmpty)
    }

    func testTMDBIDsResolveWithinTheCorrectLibraryKind() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let database = try LibraryDatabase(url: dir.appendingPathComponent("Library.sqlite"))
        let store = LibraryStore(database: database)
        let (movie, series) = try await database.writer.write { db in
            _ = try Movie(title: "Unrelated", tmdbID: 1).insertAndFetch(db)
            let movie = try Movie(title: "Movie", tmdbID: 42).insertAndFetch(db)
            let series = try Series(title: "Series", tmdbID: 42).insertAndFetch(db)
            return (movie, series)
        }
        let foundMovie = try await store.movieID(tmdbID: 42)
        let foundSeries = try await store.seriesID(tmdbID: 42)
        let missingSeries = try await store.seriesID(tmdbID: 1)
        XCTAssertEqual(foundMovie, movie.id)
        XCTAssertEqual(foundSeries, series.id)
        XCTAssertNil(missingSeries)
    }

    private func parse(_ value: String) -> FreeFuseLink? { URL(string: value).flatMap(FreeFuseLink.init) }
}
