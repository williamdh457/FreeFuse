import AppKit
import Foundation
import GRDB
import MediaLibrary
import MediaSources
import Network

/// Reachability of a connection (unplugged disk, unmounted share, server down).
/// Offline is *not* missing: library files keep `isMissing = 0` and show grayed until the source returns.
public enum SourceAvailability: Sendable, Hashable {
    case unknown
    case online
    case offline(String)
    public var isOnline: Bool { if case .online = self { true } else { false } }
    public var isOffline: Bool { if case .offline = self { true } else { false } }
}

public struct SourceAvailabilityEvent: Sendable, Hashable {
    public let connectionID: UUID
    public let availability: SourceAvailability
}

/// What the top-right switcher can narrow the library to.
public enum LibraryScope: Codable, Hashable, Sendable {
    case all
    case connection(UUID)
    /// One server library ("Emby · 电影") or, for shares, the connection's single row (libraryID "").
    case library(UUID, String)

    public var connectionID: UUID? {
        switch self {
        case .all: nil
        case .connection(let id), .library(let id, _): id
        }
    }
}

/// One library source row, for the switcher menu and for naming versions ("Emby · 电影").
public struct LibraryScopeEntry: Sendable, Hashable, Identifiable {
    public let sourceID: Int64
    public let connectionID: UUID
    public let libraryID: String
    public let name: String
    public var id: Int64 { sourceID }
}

/// NotificationCenter tokens / NWPathMonitor are not Sendable; they are only touched on creation and teardown.
final class AvailabilityObservers: @unchecked Sendable {
    var tokens: [NSObjectProtocol] = []
    var path: NWPathMonitor?
    deinit {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        path?.cancel()
    }
}

extension FreeFuseBackend {
    // MARK: Public API

    public func availability(of connectionID: UUID) -> SourceAvailability { availabilityState[connectionID] ?? .unknown }
    public func availabilitySnapshot() -> [UUID: SourceAvailability] { availabilityState }

    /// Every change (including the first check of each source). The stream starts with the current snapshot.
    public func availabilityEvents() -> AsyncStream<SourceAvailabilityEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<SourceAvailabilityEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
        for (connection, state) in availabilityState { continuation.yield(.init(connectionID: connection, availability: state)) }
        availabilityContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.removeAvailabilityContinuation(id) } }
        return stream
    }

    /// Re-check now (one connection, or all). Used on mount/unmount/network changes and after playback failures.
    @discardableResult
    public func refreshAvailability(connectionID: UUID? = nil) async -> [UUID: SourceAvailability] {
        let configs = await registry.configurations.filter { connectionID == nil || $0.id == connectionID }
        await withTaskGroup(of: Void.self) { group in
            for config in configs {
                group.addTask { await self.check(config, allowMount: true) }
            }
        }
        return availabilityState
    }

    /// A playback/IO failure on this file: re-check its connection so the UI grays it out if it is gone.
    public func reportFailure(fileID: Int64) async {
        guard let connection = try? await connectionID(forFileID: fileID) else { return }
        await refreshAvailability(connectionID: connection)
    }

    /// Library source rows grouped by connection (menu + version labels).
    public func scopeEntries() async throws -> [LibraryScopeEntry] {
        try await database.reader.read { db in
            try Row.fetchAll(db, sql: """
                SELECT b.connectionID, b.libraryID, b.sourceID, s.name FROM backend_source b JOIN source s ON s.id = b.sourceID
                ORDER BY s.name
                """).compactMap { row in
                guard let id = UUID(uuidString: row["connectionID"]) else { return nil }
                return LibraryScopeEntry(sourceID: row["sourceID"], connectionID: id, libraryID: row["libraryID"], name: row["name"])
            }
        }
    }

    /// Resolves the switcher selection to library source rows.
    public func sourceScope(for scope: LibraryScope, hideOffline: Bool = false) async throws -> SourceScope {
        switch scope {
        case .all: return SourceScope(hideOffline: hideOffline)
        case .connection(let id):
            let ids = try await scopeEntries().filter { $0.connectionID == id }.map(\.sourceID)
            return SourceScope(sourceIDs: Set(ids), hideOffline: hideOffline, preferredSourceIDs: Set(ids))
        case .library(let id, let library):
            let ids = try await scopeEntries().filter { $0.connectionID == id && $0.libraryID == library }.map(\.sourceID)
            return SourceScope(sourceIDs: Set(ids), hideOffline: hideOffline, preferredSourceIDs: Set(ids))
        }
    }

    // MARK: Monitor lifecycle

    func startAvailabilityMonitor() {
        guard availabilityTask == nil else { return }
        let observers = AvailabilityObservers()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            observers.tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let eventURL = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.standardizedFileURL
                let oldURL = (note.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL)?.standardizedFileURL
                let urls = [eventURL, oldURL].compactMap { $0 }
                Task { await self?.handleVolumeNotification(urls: urls) }
            })
        }
        let path = NWPathMonitor()
        path.pathUpdateHandler = { [weak self] _ in Task { await self?.refreshKinds { $0 != .local } } }
        path.start(queue: DispatchQueue(label: "FreeFuse.availability.path"))
        observers.path = path
        availabilityObservers = observers
        availabilityTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.probeDueSources()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    func stopAvailabilityMonitor() {
        availabilityTask?.cancel(); availabilityTask = nil
        availabilityObservers = nil
    }

    private func removeAvailabilityContinuation(_ id: UUID) { availabilityContinuations[id] = nil }

    private func handleVolumeNotification(urls: [URL]) async {
        for config in await registry.configurations {
            if config.kind == .local {
                guard Self.localConfigMatchesVolumeEvent(config, eventURLs: urls, availability: availabilityState[config.id]) else {
                    continue
                }
                await check(config, allowMount: false)
            } else if !config.kind.isMediaServer && config.kind != .webdav {
                shareMountRejected.remove(config.id)
                await check(config, allowMount: false)
            }
        }
    }

    private static func localConfigMatchesVolumeEvent(
        _ config: SourceConfiguration,
        eventURLs: [URL],
        availability: SourceAvailability?
    ) -> Bool {
        if eventURLs.isEmpty {
            // Without an explicit volume URL, only probe offline sources so sleeping external HDDs stay idle.
            return availability?.isOffline == true
        }
        guard let root = config.url?.standardizedFileURL else { return false }
        let rootPath = root.path
        for vol in eventURLs {
            let volPath = vol.path
            let volPrefix = volPath == "/" ? "/" : volPath + "/"
            if rootPath == volPath || rootPath.hasPrefix(volPrefix) {
                return true
            }
            if let volName = config.volumeName, !volName.isEmpty, vol.lastPathComponent == volName {
                return true
            }
            if let uuid = config.volumeUUID,
               let eventUUID = (try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString),
               eventUUID == uuid {
                return true
            }
        }
        return false
    }

    private func refreshKinds(_ match: (MediaSources.SourceKind) -> Bool) async {
        for config in await registry.configurations where match(config.kind) {
            shareMountRejected.remove(config.id)
            await check(config, allowMount: false)
        }
    }

    /// Local disks are cheap to stat; network sources back off while offline (30 s → 5 min) and re-check every 2 min online.
    private func probeDueSources() async {
        let now = Date()
        for config in await registry.configurations where (nextProbe[config.id] ?? .distantPast) <= now {
            await check(config, allowMount: false)
        }
    }

    // MARK: Checks

    private func runTimedConnectionCheck(_ source: any MediaSource) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await source.testConnection() }
            group.addTask { try await Task.sleep(for: .seconds(15)); throw MediaSourceError.notMounted }
            try await group.next(); group.cancelAll()
        }
    }

    @discardableResult
    func check(_ config: SourceConfiguration, allowMount: Bool = false) async -> SourceAvailability {
        let state: SourceAvailability
        if config.kind == .local {
            let (result, relocated) = Self.localAvailability(config)
            var nextConfig = relocated ?? config
            if result.isOnline, let liveURL = nextConfig.url {
                let detected = diskProfileDetector.detect(url: liveURL)
                if nextConfig.indexing?.detectedDiskProfileRaw != detected.rawValue {
                    var indexing = nextConfig.indexing ?? SourceIndexingOptions()
                    indexing.detectedDiskProfileRaw = detected.rawValue
                    nextConfig.indexing = indexing
                }
            }
            if nextConfig != config { try? await registry.update(nextConfig) }
            state = result
        } else {
            do {
                let source = try await registry.source(id: config.id)
                if let smb = source as? SMBSource {
                    state = await checkMountableShare(config: config, source: smb,
                                                      existingMountReadable: await smb.probeExistingMount(),
                                                      reachable: { await smb.isServerReachable() },
                                                      allowMount: allowMount)
                } else if let nfs = source as? NFSSource {
                    state = await checkMountableShare(config: config, source: nfs,
                                                      existingMountReadable: await nfs.probeExistingMount(),
                                                      reachable: { await nfs.isServerReachable() },
                                                      allowMount: allowMount)
                } else {
                    try await runTimedConnectionCheck(source)
                    state = .online
                }
            } catch {
                state = .offline(config.kind == .smb || config.kind == .nfs ? "共享未挂载" : "无法连接")
            }
        }
        await record(state, for: config)
        return state
    }

    /// Separates host reachability from share readability for NetFS-backed SMB/NFS shares:
    /// - If already mounted, verifies root readability directly (no `NetFSMountURLSync`).
    /// - During background polling (`allowMount == false`), never hammers `NetFSMountURLSync` on unreachable hosts
    ///   and never lets a bare TCP port check override a prior mount/auth/read rejection.
    /// - On explicit re-checks (`allowMount == true`, e.g. after playback failure or user reconnect) or when an
    ///   previously unreachable host comes back, runs one serialized `testConnection()` to confirm real share access.
    private func checkMountableShare(config: SourceConfiguration, source: any MediaSource,
                                     existingMountReadable: Bool?,
                                     reachable: () async -> Bool,
                                     allowMount: Bool) async -> SourceAvailability {
        if let readable = existingMountReadable {
            if readable {
                shareMountRejected.remove(config.id)
                return .online
            } else {
                shareMountRejected.insert(config.id)
                return .offline("共享无法读取")
            }
        }
        if allowMount {
            do {
                try await runTimedConnectionCheck(source)
                shareMountRejected.remove(config.id)
                return .online
            } catch {
                shareMountRejected.insert(config.id)
                return .offline("共享未挂载")
            }
        }
        // Background poll while unmounted: keep rejected shares offline until explicit reconnect / mount event.
        if shareMountRejected.contains(config.id) {
            return .offline("共享未挂载")
        }
        guard await reachable() else {
            return .offline("共享未挂载")
        }
        // Host is TCP-reachable; if this share was previously offline (recovered from outage) or never checked,
        // verify real share readability once so deleted shares / revoked credentials are never marked online.
        do {
            try await runTimedConnectionCheck(source)
            shareMountRejected.remove(config.id)
            return .online
        } catch {
            shareMountRejected.insert(config.id)
            return .offline("共享未挂载")
        }
    }

    private func record(_ state: SourceAvailability, for config: SourceConfiguration) async {
        let previous = availabilityState[config.id]
        availabilityState[config.id] = state
        let protectedLocal = config.kind == .local && isDiskProtected(config)
        if protectedLocal {
            // Protected external / mechanical local disks never poll on a timer: NSWorkspace mount/unmount/rename drives updates.
            probeBackoff[config.id] = nil
            nextProbe[config.id] = .distantFuture
        } else {
            let interval: Double
            if config.kind == .local { interval = state.isOnline ? 60 : 20 }
            else if state.isOnline { interval = 120 }
            else { interval = min(300, max(30, (probeBackoff[config.id] ?? 15) * 2)) }
            probeBackoff[config.id] = state.isOnline ? nil : interval
            nextProbe[config.id] = Date().addingTimeInterval(interval)
        }
        guard previous != state else { return }
        if let ids = try? await database.reader.read({ db in
            try Int64.fetchAll(db, sql: "SELECT sourceID FROM backend_source WHERE connectionID = ?", arguments: [config.id.uuidString])
        }) { try? await store.setOnline(state.isOnline, sourceIDs: ids) }
        let event = SourceAvailabilityEvent(connectionID: config.id, availability: state)
        for continuation in availabilityContinuations.values { continuation.yield(event) }
        // A disk plugged back in may have new files: rescan shares that auto-scan (never while playing,
        // and skip protected external/mechanical disks unless backgroundScanOnProtectedDisk == true).
        let skipProtectedAutoScan = protectedLocal && config.indexing?.backgroundScanOnProtectedDisk != true
        if previous?.isOffline == true, state.isOnline, !config.kind.isMediaServer, config.includedInLibrary,
           config.indexing?.autoScan != false, !skipProtectedAutoScan, activePlayback == 0 {
            Task { _ = try? await self.scan(connectionID: config.id) }
        }
    }

    /// A local root is online only when it exists **and** lives on the recorded volume. A leftover empty
    /// `/Volumes/<name>` directory on the boot disk therefore reads as offline instead of "every file deleted".
    /// If the volume is mounted elsewhere (renamed / second mount), the root is relocated.
    static func localAvailability(_ config: SourceConfiguration) -> (SourceAvailability, SourceConfiguration?) {
        guard let root = config.url?.standardizedFileURL else { return (.offline("缺少路径"), nil) }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir) && isDir.boolValue
        let label = config.volumeName ?? root.lastPathComponent
        if exists, let info = volumeInfo(root) {
            if config.volumeUUID == nil || config.volumeUUID == info.uuid {
                var updated = config
                updated.volumeUUID = info.uuid; updated.volumeName = info.name; updated.volumeRelativePath = info.relative
                guard FileManager.default.isReadableFile(atPath: root.path) else { return (.offline("无法读取"), updated) }
                return (.online, updated)
            }
        } else if exists, config.volumeUUID == nil {
            return (.online, nil) // Volumes without a UUID (some network/FUSE mounts): existence is all we know.
        }
        // Wrong volume or gone: look for the recorded volume mounted somewhere else.
        if let uuid = config.volumeUUID,
           let volume = (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeUUIDStringKey], options: []) ?? [])
            .first(where: { (try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) == uuid }) {
            let moved = config.volumeRelativePath.map { $0.isEmpty ? volume : volume.appendingPathComponent($0, isDirectory: true) } ?? volume
            if FileManager.default.fileExists(atPath: moved.path, isDirectory: &isDir), isDir.boolValue {
                var updated = config; updated.url = moved
                return (.online, updated)
            }
        }
        return (.offline(exists ? "\(label) 未连接（挂载点为空）" : "\(label) 已拔出"), nil)
    }

    static func volumeInfo(_ url: URL) -> (uuid: String, name: String?, relative: String)? {
        guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey, .volumeURLKey]),
              let uuid = values.volumeUUIDString else { return nil }
        let volumePath = values.volume?.standardizedFileURL.path ?? "/"
        var relative = url.standardizedFileURL.path
        if volumePath != "/", relative.hasPrefix(volumePath) { relative.removeFirst(volumePath.count) }
        relative = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return (uuid, values.volumeName, relative)
    }

    func connectionID(forFileID fileID: Int64) async throws -> UUID? {
        try await database.reader.read { db in
            try String.fetchOne(db, sql: "SELECT b.connectionID FROM media_file f JOIN backend_source b ON b.sourceID = f.sourceID WHERE f.id = ?",
                                arguments: [fileID]).flatMap(UUID.init(uuidString:))
        }
    }
}
