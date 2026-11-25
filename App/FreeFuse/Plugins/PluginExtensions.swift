import CryptoKit
import Foundation
import FreeFuseBackend
import MediaLibrary
import MediaSources

struct PluginExtensionHandle: Sendable, Hashable, Identifiable {
    let runtime: PluginRuntime
    let descriptor: PluginExtensionDescriptor
    var instanceID: UUID { runtime.instanceID }
    var id: String { "\(instanceID.uuidString).\(descriptor.kind.rawValue).\(descriptor.id)" }
    var title: String { descriptor.title }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    func call(_ operation: String, _ params: [String: PluginIPCValue]) async -> PluginIPCValue? {
        guard descriptor.operations.contains(operation) else { return nil }
        return await runtime.call(descriptor.method(operation), params: params)
    }

    func decode<T: Decodable>(_ type: T.Type, operation: String, params: [String: PluginIPCValue]) async throws -> T {
        guard let value = await call(operation, params) else { throw PluginExtensionFailure.unavailable }
        guard let result = try? JSONDecoder().decode(type, from: JSONEncoder().encode(value)) else {
            throw PluginExtensionFailure.invalidResult
        }
        return result
    }

    struct Entry: Codable, Hashable, Sendable, Identifiable {
        let id: String
        let name: String
        let isDirectory: Bool
    }

    func list(parent: String?) async throws -> [Entry] {
        let items = try await decode([Entry].self, operation: "list", params: ["parent": parent.map(PluginIPCValue.string) ?? .null])
        var seen = Set<String>()
        return items.prefix(500).filter { seen.insert($0.id).inserted && !$0.id.isEmpty && $0.id.utf8.count <= 256
            && !$0.name.isEmpty && $0.name.count <= 160 && !$0.name.contains("/") && $0.id != parent }
    }

    func playable(_ entry: Entry) async throws -> PlayableItem {
        struct Resolved: Decodable { let size: Int64 }
        guard !entry.isDirectory, descriptor.operations.contains("read") else { throw PluginExtensionFailure.unavailable }
        let result = try await decode(Resolved.self, operation: "resolve", params: ["id": .string(entry.id)])
        guard result.size > 0, let url = URL(string: "freefuse-plugin://media")?.appendingPathComponent(entry.name) else {
            throw PluginExtensionFailure.invalidResult
        }
        return PlayableItem(url: url, title: entry.name, reader: ReaderProvider {
            PluginStreamReader(provider: self, entryID: entry.id, length: result.size)
        })
    }

    func subtitleQuery(_ query: SubtitleSearchQuery) -> [String: PluginIPCValue] {
        var result: [String: PluginIPCValue] = ["title": .string(query.title), "languages": .array(query.languages.map(PluginIPCValue.string))]
        if let year = query.year { result["year"] = .int(year) }
        if let season = query.season { result["season"] = .int(season) }
        if let episode = query.episode { result["episode"] = .int(episode) }
        if let imdb = query.imdbID { result["imdbID"] = .string(imdb) }
        return result
    }
}

enum PluginExtensionFailure: LocalizedError {
    case unavailable, invalidResult
    var errorDescription: String? {
        switch self {
        case .unavailable: "插件未响应或已经停用"
        case .invalidResult: "插件返回的数据无效"
        }
    }
}

private final class PluginStreamReader: RandomAccessReader, @unchecked Sendable {
    private final class Reply: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        let ready = DispatchSemaphore(value: 0)
        func finish(_ value: Data?) { lock.withLock { data = value }; ready.signal() }
        var value: Data? { lock.withLock { data } }
    }

    private let provider: PluginExtensionHandle
    private let entryID: String
    private let length: Int64
    private let lock = NSLock()
    private var cancelled = false
    private var outstanding: [UUID: (Task<Void, Never>, Reply)] = [:]
    var size: Int64? { length }

    init(provider: PluginExtensionHandle, entryID: String, length: Int64) {
        self.provider = provider
        self.entryID = entryID
        self.length = length
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0 else { throw PluginExtensionFailure.invalidResult }
        guard offset < length, count > 0 else { return Data() }
        guard !Thread.isMainThread else { throw PluginExtensionFailure.unavailable }
        let amount = Int(min(Int64(min(count, 40 * 1024)), length - offset))
        let id = UUID()
        let reply = Reply()
        let running = lock.withLock {
            guard !cancelled else { return false }
            let task = Task.detached { [provider, entryID] in
                let value = await provider.call("read", ["id": .string(entryID), "offset": .string(String(offset)), "length": .int(amount)])
                guard case .string(let encoded) = value else { reply.finish(nil); return }
                reply.finish(Data(base64Encoded: encoded))
            }
            outstanding[id] = (task, reply)
            return true
        }
        guard running else { throw CancellationError() }
        let status = reply.ready.wait(timeout: .now() + PluginRPCRequest.deadline + 0.5)
        let wasCancelled = lock.withLock {
            let task = outstanding.removeValue(forKey: id)?.0
            if status != .success { task?.cancel() }
            return cancelled
        }
        guard !wasCancelled else { throw CancellationError() }
        guard status == .success, let bytes = reply.value, bytes.count == amount else { throw PluginExtensionFailure.invalidResult }
        return bytes
    }

    func cancel() {
        let work = lock.withLock {
            cancelled = true
            let work = Array(outstanding.values)
            outstanding.removeAll()
            return work
        }
        for (task, reply) in work { task.cancel(); reply.ready.signal() }
    }
}

struct PluginMetadataProvider: MetadataProvider {
    let handle: PluginExtensionHandle
    var id: String { "plugin.\(handle.runtime.manifest.id).\(handle.descriptor.id)" }

    private struct Match: Decodable {
        let id: String
        let title: String
        let year: Int?
        let overview: String?
    }

    func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate] {
        let rows = try await matches(text, kind: kind, year: year)
        return rows.map { MetadataCandidate(provider: id, kind: kind, providerID: $0.id, title: $0.title,
                                            year: $0.year, overview: $0.overview.map { String($0.prefix(4_096)) }) }
    }

    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {
        guard let value = try await matched(query) else { return nil }
        return MovieMetadata(title: value.title, year: value.year, overview: value.overview, sources: [id])
    }

    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        guard let value = try await matched(query) else { return nil }
        return SeriesMetadata(title: value.title, year: value.year, overview: value.overview, sources: [id])
    }

    private func matched(_ query: MetadataQuery) async throws -> Match? {
        let rows = try await matches(query.title, kind: query.kind, year: query.year, id: query.providerItemID)
        if let identifier = query.providerItemID { return rows.first { $0.id == identifier } }
        let exact = rows.filter { $0.title.caseInsensitiveCompare(query.title) == .orderedSame && (query.year == nil || $0.year == query.year) }
        return exact.count == 1 ? exact[0] : nil
    }

    private func matches(_ title: String, kind: MetadataKind, year: Int?, id: String? = nil) async throws -> [Match] {
        let params: [String: PluginIPCValue] = ["title": .string(title), "kind": .string(kind.rawValue),
            "year": year.map(PluginIPCValue.int) ?? .null, "id": id.map(PluginIPCValue.string) ?? .null]
        let results = try await handle.decode([Match].self, operation: "search", params: params)
        var seen = Set<String>()
        return results.prefix(50).filter { !$0.title.isEmpty && $0.title.count <= 200 && !$0.id.isEmpty
            && $0.id.count <= 160 && ($0.overview?.count ?? 0) <= 4_096 && seen.insert($0.id).inserted }
    }
}
