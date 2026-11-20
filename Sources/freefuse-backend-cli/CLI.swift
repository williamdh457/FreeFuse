import Foundation
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources

@main struct BackendCLI {
    static func main() async {
        do { try await run() }
        catch {
            // Error categories deliberately omit request URLs and credential-bearing response text.
            emit(["error": String(describing: type(of: error)), "message": "Command failed"])
            exit(1)
        }
    }
    static func emit(_ value: Any) {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .prettyPrinted]), let text = String(data: data, encoding: .utf8) { print(text) }
    }
    static func encoded<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .prettyPrinted]; encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try encoder.encode(value), as: UTF8.self))
    }
    static func run() async throws {
        var args = Array(CommandLine.arguments.dropFirst())
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), args.indices.contains(i + 1) else { return nil }
            let value = args[i + 1]; args.removeSubrange(i...i + 1); return value
        }
        let dataDirectory = option("--data-dir").map { URL(fileURLWithPath: $0) }
        let offline = args.contains("--offline"); args.removeAll { $0 == "--offline" }
        let keyVariable = option("--key-env")
        let name = option("--name"), username = option("--user"), passwordVariable = option("--password-env"), tokenVariable = option("--token-env")
        let duration = Double(option("--duration") ?? "5") ?? 5
        let libraryMode = option("--library-mode").map { $0 == "true" }
        let version = option("--version"), file = option("--file").flatMap(Int64.init)
        let quality = option("--quality")
        let bitrate = option("--max-bitrate").flatMap(Int.init), height = option("--max-height").flatMap(Int.init)
        let start = option("--start").flatMap(Double.init) ?? 0
        let cacheMode = option("--cache")
        let muted = args.contains("--mute"); args.removeAll { $0 == "--mute" }
        let command = args.first ?? "help"
        if command == "help" {
            emit(["usage": [
                "[--data-dir PATH] [--offline] sources|movies|series|jobs",
                "add-local PATH [--name NAME]",
                "add-smb smb://HOST:PORT/SHARE --user USER --password-env ENV",
                "add-webdav URL --user USER --password-env ENV",
                "set-tmdb-key --key-env ENV | clear-tmdb-key",
                "add-jellyfin URL --user USER --password-env ENV [--library-mode true]",
                "add-emby URL --user USER --password-env ENV [--library-mode true]",
                "add-plex URL --token-env ENV [--library-mode true]",
                "scan UUID | libraries UUID | items UUID LIBRARY_ID",
                "mode UUID --library-mode true|false",
                "search TEXT | detail movie|series ID | artwork movie|series|episode ID",
                "play movie|episode ID [--file FILE_ID] [--duration SECONDS] [--mute]",
                "play-server UUID ITEM_ID [--version VERSION_ID] [--quality original|automatic|transcode] [--max-bitrate BPS] [--max-height HEIGHT] [--start SECONDS] [--cache automatic|limited|memoryOnly|legacy] [--duration SECONDS] [--mute]",
                "flush-reports"
            ]]); return
        }
        if command == "set-tmdb-key" {
            guard let keyVariable, let secret = ProcessInfo.processInfo.environment[keyVariable], !secret.isEmpty else { throw BackendError.invalidResource }
            try BackendSecrets().setTMDBCredential(secret); emit(["stored": true]); return
        }
        if command == "clear-tmdb-key" { try BackendSecrets().setTMDBCredential(nil); emit(["removed": true]); return }
        if let passwordVariable, ProcessInfo.processInfo.environment[passwordVariable] == nil { throw BackendError.invalidResource }
        if let tokenVariable, ProcessInfo.processInfo.environment[tokenVariable] == nil { throw BackendError.invalidResource }
        var configuration = BackendConfiguration(onlineMetadata: !offline)
        if let dataDirectory { configuration.dataDirectory = dataDirectory; configuration.cacheDirectory = dataDirectory.appendingPathComponent("cache") }
        if let cacheMode {
            guard let mode = StreamingCacheConfiguration.Mode(rawValue: cacheMode) else { throw BackendError.invalidResource }
            configuration.streamingCache.mode = mode
        }
        configuration.streamingCache.directory = configuration.cacheDirectory.appendingPathComponent("streaming")
        let backend = try FreeFuseBackend(configuration: configuration)
        func argument(_ index: Int) throws -> String { guard args.indices.contains(index) else { throw BackendError.invalidResource }; return args[index] }
        func uuid(_ index: Int) throws -> UUID { guard let id = UUID(uuidString: try argument(index)) else { throw BackendError.invalidResource }; return id }
        func ref(_ typeIndex: Int = 1, _ idIndex: Int = 2) throws -> MediaItemRef {
            guard let id = Int64(try argument(idIndex)) else { throw BackendError.invalidResource }
            switch try argument(typeIndex) { case "movie": return .movie(id); case "series": return .series(id); case "episode": return .episode(id); default: throw BackendError.invalidResource }
        }
        if command.hasPrefix("add-") {
            let location = try argument(1)
            var config: SourceConfiguration
            switch command {
            case "add-local": config = .local(URL(fileURLWithPath: location), name: name)
            case "add-smb":
                guard let url = URL(string: location), let host = url.host, url.scheme == "smb", url.pathComponents.count == 2 else { throw BackendError.invalidResource }
                config = .smb(host: host, port: url.port, share: url.lastPathComponent, username: username, name: name)
            case "add-webdav": guard let url = URL(string: location) else { throw BackendError.invalidResource }; config = .webdav(url, username: username, name: name)
            case "add-jellyfin", "add-emby": guard let url = URL(string: location) else { throw BackendError.invalidResource }; config = .jellyfin(url, username: username ?? "", emby: command == "add-emby", name: name)
            case "add-plex": guard let url = URL(string: location) else { throw BackendError.invalidResource }; config = .plex(url, name: name)
            default: throw BackendError.unsupported
            }
            config.indexing = SourceIndexingOptions(libraryMode: libraryMode ?? false)
            let id = try await backend.addSource(config, password: passwordVariable.flatMap { ProcessInfo.processInfo.environment[$0] },
                token: tokenVariable.flatMap { ProcessInfo.processInfo.environment[$0] })
            emit(["id": id.uuidString]); return
        }
        switch command {
        case "sources":
            let list = await backend.registry.configurations.map { ["id": $0.id.uuidString, "name": $0.displayName, "kind": $0.kind.rawValue, "mode": $0.indexing?.libraryMode == true ? "library" : "direct"] }
            emit(list)
        case "mode":
            let id = try uuid(1)
            guard var source = await backend.registry.configuration(id: id), let libraryMode else { throw BackendError.invalidResource }
            var options = source.indexing ?? SourceIndexingOptions(); options.libraryMode = libraryMode; source.indexing = options
            try await backend.setIndexing(connectionID: id, options: options); emit(["updated": true])
        case "remove": try await backend.removeSource(connectionID: uuid(1)); emit(["removed": true])
        case "scan": try await encoded(backend.scan(connectionID: uuid(1)))
        case "jobs": try await encoded(backend.jobs())
        case "movies": emit(try await backend.store.movies().map { ["id": $0.id, "title": $0.movie.title, "versions": $0.versionCount] as [String: Any] })
        case "series": emit(try await backend.store.allSeries().map { ["id": $0.id, "title": $0.series.title, "episodes": $0.episodeCount] as [String: Any] })
        case "search": emit(try await backend.store.search(argument(1)).map { ["id": $0.ref.id, "title": $0.title] as [String: Any] })
        case "detail":
            let item = try ref()
            let versions = try await backend.store.versions(of: item)
            emit(["versions": versions.map { ["fileID": $0.file.id ?? -1, "label": $0.label, "missing": $0.file.isMissing] as [String: Any] }])
        case "artwork": try await encoded(backend.prepareArtwork(for: ref()))
        case "libraries": try await encoded(backend.server(connectionID: uuid(1)).libraries())
        case "items":
            let server = try await backend.server(connectionID: uuid(1)); let id = try argument(2)
            guard let library = try await server.libraries().first(where: { $0.id == id }) else { throw BackendError.notFound }
            let list = try await server.items(in: library, offset: 0, limit: 200)
            emit(list.map { ["id": $0.id, "title": $0.title, "kind": $0.kind.rawValue] })
        case "play", "play-server":
            guard let mode = ServerPlaybackOptions.Mode(rawValue: quality ?? "original") else { throw BackendError.invalidResource }
            let policy = ServerPlaybackOptions(mode: mode, maxBitrate: bitrate, maxHeight: height, startTime: start)
            let session: BackendPlaybackSession
            if command == "play" { session = try await backend.playback(for: ref(), fileID: file, options: policy) }
            else { session = try await backend.playbackServer(connectionID: uuid(1), itemID: argument(2), versionID: version, options: policy) }
            try await session.start(muted: muted)
            try await Task.sleep(for: .seconds(max(0.1, duration)))
            let snapshot = await session.snapshot()
            try await session.close(); try encoded(snapshot)
            if snapshot.state.hasPrefix("failed") { throw BackendError.invalidResource }
        case "flush-reports": try await backend.flushPlaybackReports(); emit(["finished": true])
        default: throw BackendError.unsupported
        }
    }
}
