import Foundation
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

/// Two-library server that pushes changes; the first connection attempt fails (reconnect path).
private actor PushServer: ServerLibrary, ServerChangeNotifying {
    nonisolated let id: UUID
    nonisolated let kind: MediaSources.SourceKind = .plex
    nonisolated let displayName = "Push server"
    private(set) var fetchedLibraries: [String] = []
    private(set) var connections = 0
    private var movieTitle = "Old title"
    private var continuation: AsyncThrowingStream<ServerChange, Error>.Continuation?
    init(id: UUID) { self.id = id }

    func changeNotifications() async throws -> AsyncThrowingStream<ServerChange, Error> {
        connections += 1
        if connections == 1 { throw URLError(.cannotConnectToHost) }
        let (stream, c) = AsyncThrowingStream.makeStream(of: ServerChange.self)
        continuation = c
        return stream
    }
    var isConnected: Bool { continuation != nil }
    func push(_ change: ServerChange) { continuation?.yield(change) }
    func rename(_ title: String) { movieTitle = title }
    func resetFetches() { fetchedLibraries = [] }

    func authenticate() async throws {}
    func testConnection() async throws {}
    func list(path: String) async throws -> [SourceEntry] { [] }
    func playable(for entry: SourceEntry) async throws -> PlayableItem { throw BackendError.unsupported }
    func libraries() async throws -> [ServerLibraryInfo] {
        [ServerLibraryInfo(id: "1", name: "Movies", kind: .movies), ServerLibraryInfo(id: "2", name: "Other", kind: .movies)]
    }
    func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] {
        fetchedLibraries.append(library.id)
        guard offset == 0 else { return [] }
        let title = library.id == "1" ? movieTitle : "Other movie"
        return [ServerItem(id: "m\(library.id)", kind: .movie, title: title, versions: [ServerMediaVersion(id: "v")], tmdbID: Int(library.id)! + 500)]
    }
    func seasons(ofShow showID: String) async throws -> [ServerItem] { [] }
    func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] { [] }
    func item(id: String) async throws -> ServerItem { ServerItem(id: id, kind: .movie, title: id) }
    func continueWatching(limit: Int) async throws -> [ServerItem] { [] }
    func search(_ query: String, limit: Int) async throws -> [ServerItem] { [] }
    func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem { throw BackendError.unsupported }
    func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {}
    func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] { [] }
    func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] { [] }
    func extras(of itemID: String) async throws -> [ServerItem] { [] }
    func setPlayed(_ played: Bool, itemID: String) async throws {}
}

final class ServerNotificationTests: XCTestCase {
    func testPlexStyleTimelineParsing() {
        let timeline = #"{"NotificationContainer":{"type":"timeline","size":3,"TimelineEntry":[{"identifier":"com.plexapp.plugins.library","sectionID":"1","itemID":"42","type":1,"title":"Heat","state":5,"metadataState":"created"},{"sectionID":"1","itemID":"43","type":1,"state":3},{"sectionID":"-1","itemID":"44","type":4,"state":9},{"sectionID":"8","itemID":"45","type":8,"state":5}]}}"#
        let t = PlexNotificationParser.parse(Data(timeline.utf8))
        XCTAssertEqual(t.itemIDs, ["42", "44"]); XCTAssertEqual(t.libraryIDs, ["1"])
        let playing = #"{"NotificationContainer":{"type":"playing","size":2,"PlaySessionStateNotification":[{"sessionKey":"1","ratingKey":"77","viewOffset":120000,"state":"stopped"},{"ratingKey":"78","state":"playing"}]}}"#
        XCTAssertEqual(PlexNotificationParser.parse(Data(playing.utf8)).itemIDs, ["77"])
        let activity = #"{"NotificationContainer":{"type":"activity","size":1,"ActivityNotification":[{"event":"ended","uuid":"x","Activity":{"type":"library.update.section","Context":{"librarySectionID":"2"}}}]}}"#
        XCTAssertEqual(PlexNotificationParser.parse(Data(activity.utf8)).libraryIDs, ["2"])
        XCTAssertTrue(PlexNotificationParser.parse(Data(#"{"NotificationContainer":{"type":"status"}}"#.utf8)).isEmpty)
        XCTAssertTrue(PlexNotificationParser.parse(Data("not json".utf8)).isEmpty)
    }

    func testPushedChangeReconnectsAndSyncsOnlyTheAffectedLibrary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-push-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID(); let fake = PushServer(id: id)
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), factory: { _, _ in fake })
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var source = SourceConfiguration(id: id, kind: .plex, displayName: "Push", url: URL(string: "https://fixture.invalid"))
        source.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await backend.addSource(source)
        _ = try await backend.scan(connectionID: id)
        try await backend.start(); defer { Task { await backend.stop() } }
        // First attempt fails, the listener retries after its 2 s backoff.
        for _ in 0..<80 where !(await fake.isConnected) { try await Task.sleep(for: .milliseconds(100)) }
        let connected = await fake.isConnected; XCTAssertTrue(connected)
        let attempts = await fake.connections; XCTAssertEqual(attempts, 2)
        // Let the scheduler's startup scan finish before measuring.
        try await Task.sleep(for: .milliseconds(500))
        await fake.resetFetches()
        await fake.rename("New title")
        await fake.push(ServerChange(itemIDs: ["m1"]))      // known item → its library only
        for _ in 0..<80 {
            if try await backend.store.movies().contains(where: { $0.movie.title == "New title" }) { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let titles = try await backend.store.movies().map(\.movie.title).sorted()
        XCTAssertEqual(titles, ["New title", "Other movie"])
        let fetched = await fake.fetchedLibraries
        XCTAssertEqual(Set(fetched), ["1"])
    }
}
