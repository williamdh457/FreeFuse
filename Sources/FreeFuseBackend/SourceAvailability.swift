import AppKit
import Darwin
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
    var lastSatisfied: Bool?
    deinit {
        tokens.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        path?.cancel()
    }
}

enum VolumeEventKind: Sendable {
    case mount
    case unmount
    case rename
}

struct MountedShareInfo: Sendable {
    let fsType: String
    let from: String
    let on: String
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

    /// Ordered `source.id` list reflecting the user's global source priority (`registry.configurations` order).
    public func orderedSourceIDs() async -> [Int64] {
        let configs = await registry.configurations
        guard let entries = try? await scopeEntries(), !entries.isEmpty else { return [] }
        var grouped: [UUID: [LibraryScopeEntry]] = [:]
        for entry in entries { grouped[entry.connectionID, default: []].append(entry) }
        var ordered: [Int64] = []
        ordered.reserveCapacity(entries.count)
        for config in configs {
            if let list = grouped[config.id] {
                ordered.append(contentsOf: list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.map(\.sourceID))
            }
        }
        return ordered
    }

    /// Resolves the switcher selection to library source rows.
    public func sourceScope(for scope: LibraryScope, hideOffline: Bool = false) async throws -> SourceScope {
        let priority = await orderedSourceIDs()
        switch scope {
        case .all:
            return SourceScope(hideOffline: hideOffline, sourcePriority: priority)
        case .connection(let id):
            let ids = try await scopeEntries().filter { $0.connectionID == id }.map(\.sourceID)
            return SourceScope(sourceIDs: Set(ids), hideOffline: hideOffline, preferredSourceIDs: Set(ids), sourcePriority: priority)
        case .library(let id, let library):
            let ids = try await scopeEntries().filter { $0.connectionID == id && $0.libraryID == library }.map(\.sourceID)
            return SourceScope(sourceIDs: Set(ids), hideOffline: hideOffline, preferredSourceIDs: Set(ids), sourcePriority: priority)
        }
    }

    // MARK: Monitor lifecycle

    /// Initializes availability at startup without mounting or probing sleeping protected NAS shares.
    /// Protected remote shares (SMB/NFS/WebDAV/FTP/SFTP) stay `.unknown` with `nextProbe = .distantFuture`
    /// until explicitly browsed, played, or checked via "重新检测连接".
    func initializeAvailabilityOnStartup() async {
        let configs = await registry.configurations
        await withTaskGroup(of: Void.self) { group in
            for config in configs {
                if config.kind != .local && isDiskProtected(config) {
                    probeBackoff[config.id] = nil
                    nextProbe[config.id] = .distantFuture
                    if availabilityState[config.id] == nil {
                        availabilityState[config.id] = .unknown
                    }
                    continue
                }
                group.addTask { await self.check(config, allowMount: true) }
            }
        }
    }

    func startAvailabilityMonitor() {
        guard availabilityTask == nil else { return }
        let observers = AvailabilityObservers()
        let center = NSWorkspace.shared.notificationCenter
        let volumeEvents: [(Notification.Name, VolumeEventKind)] = [
            (NSWorkspace.didMountNotification, .mount),
            (NSWorkspace.didUnmountNotification, .unmount),
            (NSWorkspace.didRenameVolumeNotification, .rename),
        ]
        for (name, kind) in volumeEvents {
            observers.tokens.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                let eventURL = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.standardizedFileURL
                let oldURL = (note.userInfo?[NSWorkspace.oldVolumeURLUserInfoKey] as? URL)?.standardizedFileURL
                let urls = [eventURL, oldURL].compactMap { $0 }
                Task { await self?.handleVolumeNotification(kind: kind, urls: urls) }
            })
        }
        let path = NWPathMonitor()
        path.pathUpdateHandler = { [weak self, weak observers] nwPath in
            guard let observers else { return }
            let satisfied = nwPath.status == .satisfied
            guard let previous = observers.lastSatisfied else {
                observers.lastSatisfied = satisfied
                Task { await self?.seedInitialNetworkSatisfied(satisfied) }
                return
            }
            guard previous != satisfied else { return }
            observers.lastSatisfied = satisfied
            Task { await self?.handleNetworkPathChange(isSatisfied: satisfied) }
        }
        path.start(queue: DispatchQueue(label: "FreeFuse.availability.path"))
        observers.path = path
        availabilityObservers = observers
        availabilityTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await self?.probeDueSources()
            }
        }
    }

    func stopAvailabilityMonitor() {
        availabilityTask?.cancel(); availabilityTask = nil
        availabilityObservers = nil
        lastNetworkSatisfied = nil
    }

    private func seedInitialNetworkSatisfied(_ satisfied: Bool) {
        if lastNetworkSatisfied == nil {
            lastNetworkSatisfied = satisfied
        }
    }

    private func removeAvailabilityContinuation(_ id: UUID) { availabilityContinuations[id] = nil }

    func handleVolumeNotification(kind: VolumeEventKind, urls: [URL], mountedShares: [MountedShareInfo]? = nil) async {
        let configs = await registry.configurations
        let shares = configs.contains(where: { $0.kind == .smb || $0.kind == .nfs })
            ? (mountedShares ?? Self.mountedNetworkShares())
            : []
        for config in configs {
            if config.kind == .local {
                guard Self.localConfigMatchesVolumeEvent(config, eventURLs: urls, availability: availabilityState[config.id]) else {
                    continue
                }
                await check(config, allowMount: false)
            } else if config.kind == .smb || config.kind == .nfs {
                switch kind {
                case .unmount:
                    // Never trigger NetFS remount or network I/O on unmount: check the local kernel mount table only.
                    if availabilityState[config.id]?.isOnline == true,
                       Self.matchingMountPoint(for: config, in: shares) == nil {
                        shareMountRejected.insert(config.id)
                        await record(.offline("共享未挂载"), for: config)
                    }
                case .mount, .rename:
                    // Only inspect the specific share whose mount point matches this volume event so mounting
                    // share A (or an unrelated local USB/DMG) never wakes sleeping NAS B.
                    guard let mounted = Self.matchingMountPoint(for: config, in: shares) else { continue }
                    if !urls.isEmpty {
                        let normMounted = Self.normalizeMountPath(mounted.path)
                        guard urls.contains(where: { Self.normalizeMountPath($0.path) == normMounted }) else { continue }
                    } else if availabilityState[config.id]?.isOffline != true {
                        continue
                    }
                    shareMountRejected.remove(config.id)
                    await check(config, allowMount: false)
                }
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

    func handleNetworkPathChange(isSatisfied: Bool) async {
        guard lastNetworkSatisfied != isSatisfied else { return }
        lastNetworkSatisfied = isSatisfied
        for config in await registry.configurations where config.kind != .local {
            if isDiskProtected(config) {
                // Protected NAS shares stay untouched on network loss and while online/unknown so transient
                // Wi-Fi/VPN changes never wake sleeping disks; only retry shares previously marked offline.
                guard isSatisfied, availabilityState[config.id]?.isOffline == true else { continue }
                shareMountRejected.remove(config.id)
                await check(config, allowMount: false)
            } else {
                if isSatisfied { shareMountRejected.remove(config.id) }
                await check(config, allowMount: false)
            }
        }
    }

    static func mountedNetworkShares() -> [MountedShareInfo] {
        var buf: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&buf, MNT_NOWAIT)
        guard count > 0, let buf else { return [] }
        var result: [MountedShareInfo] = []
        for i in 0..<Int(count) {
            var fs = buf[i]
            let fsType = withUnsafePointer(to: &fs.f_fstypename) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard fsType == "smbfs" || fsType == "nfs" else { continue }
            let from = withUnsafePointer(to: &fs.f_mntfromname) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            let on = withUnsafePointer(to: &fs.f_mntonname) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            result.append(MountedShareInfo(fsType: fsType, from: from, on: on))
        }
        return result
    }

    static func normalizeMountPath(_ path: String) -> String {
        var p = URL(fileURLWithPath: path).standardizedFileURL.path
        for pre in ["/var/", "/tmp/", "/etc/"] where p.hasPrefix(pre) { p = "/private" + p }
        if p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func matchingMountPoint(for config: SourceConfiguration, in mounts: [MountedShareInfo]) -> URL? {
        let normCustomMP = config.mountPoint.map { normalizeMountPath($0.path) }
        switch config.kind {
        case .smb:
            guard let host = config.host, let rawShare = config.share else { return nil }
            let share = rawShare.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            for m in mounts where m.fsType == "smbfs" {
                if let normCustomMP, normalizeMountPath(m.on) == normCustomMP {
                    return URL(fileURLWithPath: m.on, isDirectory: true)
                }
                guard let parsed = parseSMBMountFrom(m.from) else { continue }
                guard parsed.host.caseInsensitiveCompare(host) == .orderedSame,
                      parsed.share.caseInsensitiveCompare(share) == .orderedSame else { continue }
                if let port = config.port, let p = parsed.port, p != port { continue }
                if let port = config.port, port != 445, parsed.port == nil { continue }
                if let user = config.username, let u = parsed.user, u.caseInsensitiveCompare(user) != .orderedSame { continue }
                return URL(fileURLWithPath: m.on, isDirectory: true)
            }
            return nil
        case .nfs:
            guard let host = config.host, let rawExport = config.share else { return nil }
            let export = SourcePath.normalize(rawExport)
            for m in mounts where m.fsType == "nfs" {
                if let normCustomMP, normalizeMountPath(m.on) == normCustomMP {
                    return URL(fileURLWithPath: m.on, isDirectory: true)
                }
                guard let parsed = parseNFSMountFrom(m.from),
                      parsed.host.caseInsensitiveCompare(host) == .orderedSame,
                      SourcePath.normalize(parsed.export) == export else { continue }
                return URL(fileURLWithPath: m.on, isDirectory: true)
            }
            return nil
        default:
            return nil
        }
    }

    private static func parseSMBMountFrom(_ s: String) -> (user: String?, host: String, port: Int?, share: String)? {
        guard s.hasPrefix("//") else { return nil }
        var rest = Substring(s.dropFirst(2))
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at]).removingPercentEncoding
            if let semi = user?.firstIndex(of: ";") { user = String(user![user!.index(after: semi)...]) }
            rest = rest[rest.index(after: at)...]
        }
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var hostPart = String(rest[..<slash])
        let share = String(rest[rest.index(after: slash)...]).removingPercentEncoding ?? ""
        var port: Int?
        if let colon = hostPart.lastIndex(of: ":"), let p = Int(hostPart[hostPart.index(after: colon)...]) {
            port = p
            hostPart = String(hostPart[..<colon])
        }
        return (user, hostPart, port, share)
    }

    private static func parseNFSMountFrom(_ s: String) -> (host: String, export: String)? {
        guard let colon = s.firstIndex(of: ":"), s[s.index(after: colon)...].hasPrefix("/") else { return nil }
        return (String(s[..<colon]), String(s[s.index(after: colon)...]))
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
        let protectedDisk = isDiskProtected(config)
        if protectedDisk {
            // Protected local/external disks and NAS file shares (SMB/NFS/WebDAV/FTP/SFTP) never poll on a timer:
            // NSWorkspace mount/unmount events, NWPathMonitor network changes, and explicit playback/browse failures drive updates.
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
        // A disk plugged back in may have new files: rescan shares that explicitly enabled auto-scan
        // (never while playing, and skip protected disks/NAS unless backgroundScanOnProtectedDisk == true).
        let skipProtectedAutoScan = protectedDisk && config.indexing?.backgroundScanOnProtectedDisk != true
        if previous?.isOffline == true, state.isOnline, !config.kind.isMediaServer, config.includedInLibrary,
           config.indexing?.autoScan == true, !skipProtectedAutoScan, activePlayback == 0 {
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
