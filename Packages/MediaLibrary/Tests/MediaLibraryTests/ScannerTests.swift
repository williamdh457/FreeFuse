import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("LibraryScanner")
struct ScannerTests {
    @Test func scansSamplesIntoExpectedLibrary() async throws {
        let (db, store, summary) = try await scanSamples()
        let counts = try await store.counts()
        #expect(summary.filesFound == 17)   // + Shameless S01E01-04, Game of Thrones S04E06-07 test clips
        #expect(summary.added == 17)
        #expect(counts.movies == 4)
        #expect(counts.series == 4)
        #expect(counts.episodes == 11)
        #expect(counts.extras == 1)
        #expect(counts.missingFiles == 0)

        let movies = try await store.movies(sort: .title)
        #expect(movies.map(\.movie.title) == ["Dune Part Two", "Inception", "Interstellar", "The Matrix"])

        // The Matrix: two versions merged into one movie.
        let matrix = try #require(movies.first { $0.movie.title == "The Matrix" })
        #expect(matrix.versionCount == 2)
        #expect(matrix.movie.year == 1999)
        let versions = try await store.versions(of: .movie(matrix.id))
        #expect(Set(versions.map(\.label)) == ["2160p", "1080p"])
        #expect(versions.first?.label == "2160p")   // best first
        #expect(versions.filter(\.link.isPrimary).count == 1)

        // Extras belong to Inception.
        let inception = try #require(movies.first { $0.movie.title == "Inception" })
        let detail = try #require(try await store.movieDetail(id: inception.id))
        #expect(detail.extras.map(\.title) == ["Making Of"])
        #expect(detail.extras.first?.kind == .featurette)

        // Series
        let series = try await store.allSeries()
        #expect(Set(series.map(\.series.title)) == ["Breaking Bad", "黑镜", "Game of Thrones", "Shameless (US)"])
        let bb = try #require(series.first { $0.series.title == "Breaking Bad" })
        let seasons = try await store.seasons(seriesID: bb.id)
        #expect(seasons.map(\.season.seasonNumber) == [1])
        let episodes = try await store.episodes(seriesID: bb.id, season: 1)
        #expect(episodes.map(\.episode.episodeNumber) == [1, 2, 3])
        let heijing = try #require(series.first { $0.series.title == "黑镜" })
        #expect(try await store.episodes(seriesID: heijing.id, season: 1).map(\.episode.episodeNumber) == [1, 2])

        // Technical info (needs ffprobe).
        if FFProbeMediaProber.defaultExecutablePaths.contains(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            let dune = try #require(movies.first { $0.movie.title == "Dune Part Two" })
            #expect(dune.hdrType == .hdr10)
            #expect(dune.resolution == .uhd4K)
            let interstellar = try #require(movies.first { $0.movie.title == "Interstellar" })
            #expect(interstellar.resolution == .hd)
            let file = try await db.reader.read { db in
                try MediaFile.filter(Column("fileName") == "Dune.Part.Two.2024.2160p.HDR10.mkv").fetchOne(db)
            }
            #expect(file?.videoCodec == "hevc")
            #expect((file?.duration ?? 0) > 19)
            #expect(file?.width == 3840)
        }
    }

    @Test func incrementalRescanSkipsUnchangedFiles() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Alien (1979).mkv")
        let db = try LibraryDatabase.inMemory()
        let prober = CountingProber()
        let scanner = LibraryScanner(database: db, prober: prober)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let first = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(first.added == 2)
        #expect(prober.calls.count == 2)

        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.added == 0)
        #expect(second.unchanged == 2)
        #expect(prober.calls.count == 2)

        // Changing the size re-probes only that file.
        try tmp.file("Movies/Heat (1995).mkv", contents: "longer content")
        let third = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(third.updated == 1)
        #expect(third.unchanged == 1)
        #expect(prober.calls.count == 3)
        #expect(try await LibraryStore(database: db).counts().movies == 2)
    }

    @Test func deletedFilesAreMarkedMissingAndRestored() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let heat = try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Alien (1979).mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let store = LibraryStore(database: db)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        try await scanner.scanAndWait(sourceID: source.id!)

        let moved = tmp.url.appendingPathComponent("heat.bak")
        try FileManager.default.moveItem(at: heat, to: moved)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.missing == 1)
        #expect(try await store.counts().missingFiles == 1)
        // Unavailable movies are hidden from lists by default but kept.
        #expect(try await store.movies().map(\.movie.title) == ["Alien"])
        #expect(try await store.movies(filter: MovieFilter(includeUnavailable: true)).count == 2)

        try FileManager.default.moveItem(at: moved, to: heat)
        let back = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(back.restored == 1)
        #expect(try await store.counts().missingFiles == 0)
        #expect(try await store.movies().count == 2)

        // Purge removes missing files and orphaned works.
        try FileManager.default.removeItem(at: heat)
        try await scanner.scanAndWait(sourceID: source.id!)
        #expect(try await store.purgeMissingFiles() == 1)
        #expect(try await store.counts().movies == 1)
    }

    @Test func ignoreFileSkipsWholeFolder() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Private/Secret (2000).mkv")
        try tmp.file("Movies/Private/Nested/Other (2001).mkv")
        try tmp.file("Movies/Private/.ignore", contents: "")
        try tmp.file("Movies/Heat (1995).srt")
        try tmp.file("Movies/@eaDir/Heat (1995).mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.filesFound == 1)
        #expect(try await LibraryStore(database: db).counts().movies == 1)
    }

    @Test func progressStreamEndsWithSummary() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        for i in 1...5 { try tmp.file("Show/Season 1/Show S01E0\(i).mkv") }
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber(), probeConcurrency: 2)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        var events: [ScanProgress] = []
        for await event in scanner.scan(sourceID: source.id!) { events.append(event) }
        #expect(events.first?.phase == .enumerating)
        #expect(events.contains { $0.phase == .probing && $0.processed == 5 && $0.total == 5 })
        let last = try #require(events.last)
        #expect(last.phase == .finished)
        #expect(last.summary?.added == 5)
        #expect(last.fractionCompleted == 1)
        #expect(try await LibraryStore(database: db).counts().episodes == 5)
    }

    @Test func failedScanReportsError() async throws {
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        var events: [ScanProgress] = []
        for await event in scanner.scan(sourceID: 999) { events.append(event) }
        #expect(events.last?.phase == .failed)
    }

    @Test func multiEpisodeFileLinksToEveryEpisode() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Friends/Season 2/Friends S02E01-E03.mkv")
        try tmp.file("Friends/Season 2/Friends S02E04.mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        try await scanner.scanAndWait(sourceID: source.id!)
        let store = LibraryStore(database: db)
        let series = try #require(try await store.allSeries().first)
        let episodes = try await store.episodes(seriesID: series.id, season: 2)
        #expect(episodes.map(\.episode.episodeNumber) == [1, 2, 3, 4])
        #expect(episodes[0].versions.first?.file.id == episodes[2].versions.first?.file.id)
    }

    @Test func ffprobeOutputParsing() throws {
        let result = try FFProbeMediaProber.parse(json: try Fixtures.data("ffprobe_dune_hdr10.json"))
        #expect(result.width == 3840)
        #expect(result.height == 2160)
        #expect(result.videoCodec == "hevc")
        #expect(result.colorTransfer == "smpte2084")
        #expect(result.hdrType == .hdr10)
        #expect((result.duration ?? 0) > 19)
    }

    @Test func hdrDetection() throws {
        func probe(_ stream: String) throws -> HDRType {
            try FFProbeMediaProber.parse(json: Data(#"{"streams":[{"codec_type":"video",\#(stream)}],"format":{}}"#.utf8)).hdrType
        }
        #expect(try probe(#""color_transfer":"arib-std-b67""#) == .hlg)
        #expect(try probe(#""color_transfer":"smpte2084""#) == .hdr10)
        #expect(try probe(#""color_transfer":"smpte2084","side_data_list":[{"side_data_type":"DOVI configuration record"}]"#) == .dolbyVision)
        #expect(try probe(#""codec_tag_string":"dvh1""#) == .dolbyVision)
        #expect(try probe(#""color_transfer":"bt709""#) == .sdr)
        #expect(throws: MediaProberError.self) { try FFProbeMediaProber.parse(json: Data("nope".utf8)) }
    }
}
