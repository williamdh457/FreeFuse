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
        await scanner.setPreCacheDetailsForProtectedDisks(true)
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
        await scanner.setPreCacheDetailsForProtectedDisks(true)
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
        await scanner.setPreCacheDetailsForProtectedDisks(true)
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
        await scanner.setPreCacheDetailsForProtectedDisks(true)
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
        await scanner.setPreCacheDetailsForProtectedDisks(true)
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

    @Test func strmSkipsProbingAndIncrementalRescan() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Inception (2010)/Inception (2010).strm", contents: "https://cdn.example.com/inception.mkv")
        try tmp.file("Movies/Inception (2010)/movie.nfo", contents: """
            <movie><title>盗梦空间</title><year>2010</year></movie>
            """)
        let db = try LibraryDatabase.inMemory()
        let prober = CountingProber()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [NFOProvider(), FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: prober, metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let first = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(first.added == 1)
        #expect(first.probeFailures == 0)
        #expect(prober.calls.isEmpty)

        let fileRow = try #require(try await db.reader.read { try MediaFile.fetchOne($0) })
        #expect(fileRow.probeState == "deferred")
        let movie = try #require(try await LibraryStore(database: db).movies().first)
        #expect(movie.movie.title == "盗梦空间")

        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.unchanged == 1)
        #expect(second.updated == 0)
        #expect(prober.calls.isEmpty)
    }

    @Test func bdmvAndVideoTSFoldIntoSingleMovies() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Avatar (2009)/BDMV/index.bdmv")
        try tmp.file("Movies/Avatar (2009)/BDMV/MovieObject.bdmv")
        try tmp.file("Movies/Avatar (2009)/BDMV/BACKUP/index.bdmv")
        try tmp.file("Movies/Avatar (2009)/BDMV/CLIPINF/00001.clpi")
        try tmp.file("Movies/Avatar (2009)/BDMV/STREAM/00001.m2ts", contents: "stream1")
        try tmp.file("Movies/Avatar (2009)/BDMV/STREAM/00002.m2ts", contents: "stream2")
        try tmp.file("Movies/Avatar (2009)/Extras/Making Of.mkv")
        try tmp.file("Movies/The.Matrix.1999/VIDEO_TS/VIDEO_TS.IFO")
        try tmp.file("Movies/The.Matrix.1999/VIDEO_TS/VTS_01_0.VOB")
        try tmp.file("Movies/The.Matrix.1999/VIDEO_TS/VTS_01_1.VOB", contents: "vob1")
        try tmp.file("Movies/The.Matrix.1999/VIDEO_TS/VTS_01_2.VOB", contents: "vob2")

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        await scanner.setPreCacheDetailsForProtectedDisks(true)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.filesFound == 3)
        #expect(summary.probeFailures == 0)

        let store = LibraryStore(database: db)
        let movies = try await store.movies(sort: .title)
        #expect(movies.map(\.movie.title) == ["Avatar", "The Matrix"])
        #expect(movies.map(\.movie.year) == [2009, 1999])

        let avatarDetail = try #require(try await store.movieDetail(id: movies[0].id))
        #expect(avatarDetail.versions.count == 1)
        #expect(avatarDetail.versions[0].file.path == "Movies/Avatar (2009)/BDMV")
        #expect(avatarDetail.versions[0].file.fileURL?.lastPathComponent == "BDMV")
        #expect(avatarDetail.extras.map(\.title) == ["Making Of"])

        let matrixDetail = try #require(try await store.movieDetail(id: movies[1].id))
        #expect(matrixDetail.versions.count == 1)
        #expect(matrixDetail.versions[0].file.path == "Movies/The.Matrix.1999/VIDEO_TS")
        #expect(matrixDetail.versions[0].file.fileURL?.lastPathComponent == "VIDEO_TS")

        // Empty BDMV disc fixture probed by FFProbeMediaProber should not throw, and incomplete VIDEO_TS without VOB is rejected.
        let emptyDiscTmp = try TempDir()
        defer { emptyDiscTmp.cleanup() }
        try emptyDiscTmp.file("Film (2020)/BDMV/index.bdmv")
        let bdmvProbe = try await FFProbeMediaProber().probe(url: emptyDiscTmp.url.appendingPathComponent("Film (2020)/BDMV"))
        #expect(bdmvProbe.container == "bdmv")
    }

    @Test func partialDiscFoldersAlignWithDiscDetectorAndSkipCollapse() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        // Partial BDMV without index.bdmv must NOT collapse; its playable .m2ts is scanned normally.
        try tmp.file("NoIndexBDMV (2024)/BDMV/STREAM/00001.m2ts", contents: "stream1")
        try tmp.file("MovieObjectOnly (2024)/BDMV/MovieObject.bdmv")
        // Incomplete VIDEO_TS without contiguous non-empty VTS_xx_1..N.VOB must NOT collapse.
        try tmp.file("IFOOnlyDVD (2024)/VIDEO_TS/VIDEO_TS.IFO", contents: "ifo")
        try tmp.file("MenuOnlyDVD (2024)/VIDEO_TS/VTS_01_0.VOB", contents: "menu")
        try tmp.file("ZeroVOBDVD (2024)/VIDEO_TS/VTS_01_1.VOB", contents: "")
        try tmp.file("MissingPart1DVD (2024)/VIDEO_TS/VTS_01_2.VOB", contents: "part2")
        // Valid DVD with contiguous non-empty VTS_01_1.VOB (even without VIDEO_TS.IFO) DOES collapse.
        try tmp.file("ValidDVD (2024)/VIDEO_TS/VTS_01_1.VOB", contents: "mainvob")

        #expect(!LibraryScanner.isBDMVDirectory(tmp.url.appendingPathComponent("NoIndexBDMV (2024)/BDMV")))
        #expect(!LibraryScanner.isBDMVDirectory(tmp.url.appendingPathComponent("MovieObjectOnly (2024)/BDMV")))
        #expect(!LibraryScanner.isVideoTSDirectory(tmp.url.appendingPathComponent("IFOOnlyDVD (2024)/VIDEO_TS")))
        #expect(!LibraryScanner.isVideoTSDirectory(tmp.url.appendingPathComponent("MenuOnlyDVD (2024)/VIDEO_TS")))
        #expect(!LibraryScanner.isVideoTSDirectory(tmp.url.appendingPathComponent("ZeroVOBDVD (2024)/VIDEO_TS")))
        #expect(!LibraryScanner.isVideoTSDirectory(tmp.url.appendingPathComponent("MissingPart1DVD (2024)/VIDEO_TS")))
        #expect(LibraryScanner.isVideoTSDirectory(tmp.url.appendingPathComponent("ValidDVD (2024)/VIDEO_TS")))

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        await scanner.setPreCacheDetailsForProtectedDisks(true)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        // Scanned files: ValidDVD/VIDEO_TS (collapsed), plus loose VOB/m2ts files from uncollapsed partial folders.
        let paths = try await db.reader.read { try MediaFile.fetchAll($0).map(\.path) }
        #expect(paths.contains("ValidDVD (2024)/VIDEO_TS"))
        #expect(paths.contains("NoIndexBDMV (2024)/BDMV/STREAM/00001.m2ts"))
        #expect(!paths.contains("NoIndexBDMV (2024)/BDMV"))
        #expect(!paths.contains("IFOOnlyDVD (2024)/VIDEO_TS"))
        #expect(summary.probeFailures == 0)
    }

    @Test func emptyBDMVSkipsRepeatProbingOnIncrementalRescan() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("EmptyBDMV (2024)/BDMV/index.bdmv")

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: FFProbeMediaProber())
        await scanner.setPreCacheDetailsForProtectedDisks(true)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let first = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(first.added == 1)
        #expect(first.probeFailures == 0)
        let file = try #require(try await db.reader.read { try MediaFile.fetchOne($0) })
        #expect(file.probeState == "deferred")
        #expect(file.container == "bdmv")

        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.unchanged == 1)
        #expect(second.updated == 0)
    }

    @Test func rootDiscFolderAndMultiDiscCollapseCleanly() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Inception (2010)/BDMV/index.bdmv")
        let rootBDMV = tmp.url.appendingPathComponent("Inception (2010)/BDMV")

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let rootSource = try await scanner.addLocalSource(path: rootBDMV.path)
        let summary = try await scanner.scanAndWait(sourceID: rootSource.id!)
        #expect(summary.filesFound == 1)
        let store = LibraryStore(database: db)
        let movies = try await store.movies()
        #expect(movies.count == 1)
        #expect(movies[0].movie.title == "Inception")
        #expect(movies[0].movie.year == 2010)

        // Multi-disc merges into two versions of one movie.
        let multiTmp = try TempDir()
        defer { multiTmp.cleanup() }
        try multiTmp.file("Avatar (2009)/Disc 1/BDMV/index.bdmv")
        try multiTmp.file("Avatar (2009)/Disc 2/BDMV/index.bdmv")
        let multiDb = try LibraryDatabase.inMemory()
        let multiScanner = LibraryScanner(database: multiDb, prober: CountingProber())
        let multiSrc = try await multiScanner.addLocalSource(path: multiTmp.url.path)
        _ = try await multiScanner.scanAndWait(sourceID: multiSrc.id!)
        let multiStore = LibraryStore(database: multiDb)
        let multiMovies = try await multiStore.movies()
        #expect(multiMovies.count == 1)
        #expect(multiMovies[0].versionCount == 2)
    }

    @Test func airDateEpisodesCreateDistinctRowsWithoutUniqueConflict() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Show.2024-03-15.1080p.mkv")
        try tmp.file("Show.2024-03-16.1080p.mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        await scanner.setPreCacheDetailsForProtectedDisks(true)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let series = try #require(try await store.allSeries().first)
        #expect(series.series.title == "Show")
        let episodes = try await store.episodes(seriesID: series.id, season: 2024)
        #expect(episodes.map(\.episode.episodeNumber) == [315, 316])
        #expect(episodes.map(\.episode.airDate) == ["2024-03-15", "2024-03-16"])
    }
}
