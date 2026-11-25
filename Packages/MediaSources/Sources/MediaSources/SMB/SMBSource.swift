import Darwin
import Foundation
import NetFS
import Network

/// One share discovered on an SMB server.
public struct SMBShareInfo: Sendable, Hashable, Codable, Identifiable {
    public let name: String
    public let type: String
    public let comment: String?
    public var id: String { name }

    public init(name: String, type: String = "Disk", comment: String? = nil) {
        self.name = name
        self.type = type
        self.comment = comment
    }
}

/// SMB share, mounted through NetFS and then browsed like a local folder.
///
/// The share is mounted lazily on first use (`/Volumes/<share>` by default, or `mountPoint`).
/// If the mount disappears (server reboot, Wi-Fi change, sleep) the next call remounts once.
public actor SMBSource: MediaSource {
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .smb
    public nonisolated let displayName: String
    public nonisolated let host: String
    public nonisolated let port: Int?
    public nonisolated let share: String
    public nonisolated let username: String?
    private let password: String?
    /// Custom mount directory. When nil NetFS picks `/Volumes/<share>`.
    public nonisolated let mountPoint: URL?

    public private(set) var mountedURL: URL?
    /// True when this instance created the mount (and so may unmount it).
    private var ownsMount = false
    /// Coalesces concurrent mount attempts so two `NetFSMountURLSync` calls never overlap on the same share.
    private var activeMount: Task<(URL, Bool), Error>?

    public init(id: UUID = UUID(), displayName: String? = nil, host: String, port: Int? = nil, share: String,
                username: String? = nil, password: String? = nil, mountPoint: URL? = nil) {
        self.id = id
        self.host = host
        self.port = port
        self.share = share.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.username = username
        self.password = password
        // NetFS refuses mount points reached through symlinks (/tmp, /var → /private/…) with ELOOP.
        self.mountPoint = mountPoint.map { Self.resolved($0) }
        self.displayName = displayName ?? "\(share) on \(host)"
    }

    /// `smb://user@host:port/share` (no password; NetFS gets it separately).
    public nonisolated var shareURL: URL {
        var c = URLComponents()
        c.scheme = "smb"
        c.host = host
        c.port = port
        c.user = username
        c.path = "/" + share
        return c.url!
    }

    // MARK: MediaSource

    public func list(path: String) async throws -> [SourceEntry] {
        try await withMount { root in try LocalSource.listDirectory(root: root, path: path) }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        try await withMount { root in try LocalSource.playable(root: root, entry: entry) }
    }

    public func testConnection() async throws {
        let root = try await mount()
        _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
    }

    /// Checks whether an already-mounted share root is readable without triggering `NetFSMountURLSync`.
    /// Returns `nil` when the share is not currently mounted.
    public func probeExistingMount() -> Bool? {
        let root: URL?
        if let mountedURL, Self.isLiveMount(mountedURL) {
            root = mountedURL
        } else if let existing = Self.findExistingMount(host: host, port: port, share: share, user: username) {
            mountedURL = existing
            ownsMount = false
            root = existing
        } else {
            mountedURL = nil
            root = nil
        }
        guard let root else { return nil }
        return (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil
    }

    /// Lightweight pure-userspace TCP reachability check used only by background availability polling
    /// to avoid invoking `NetFSMountURLSync` against unreachable hosts.
    public func isServerReachable() async -> Bool {
        await Self.isHostReachable(host: host, port: port ?? 445, timeout: 3)
    }

    // MARK: Mounting

    /// Mount (or reuse an existing mount of the same share) and return the local root.
    /// Preserves native NetFS fallbacks (e.g. `nsmb.conf` NetBIOS) while coalescing concurrent mounts.
    @discardableResult
    public func mount() async throws -> URL {
        if let mountedURL, Self.isLiveMount(mountedURL) { return mountedURL }
        mountedURL = nil
        if let existing = Self.findExistingMount(host: host, port: port, share: share, user: username) {
            mountedURL = existing
            ownsMount = false
            return existing
        }
        if let activeMount { return try await activeMount.value.0 }
        let host = self.host
        let port = self.port
        let share = self.share
        let url = shareURL
        let user = username
        let pass = password
        let mp = mountPoint
        let task = Task<(URL, Bool), Error> {
            if let mp {
                try? FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true)
            }
            let result: (Int32, [String]) = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: Self.mountSync(url: url, mountPoint: mp, user: user, password: pass))
                }
            }
            let (status, points) = result
            if status == EEXIST, let existing = Self.findExistingMount(host: host, port: port, share: share, user: user) {
                return (existing, false)
            }
            guard status == 0, let first = points.first else {
                if status == EAUTH || status == EACCES || status == EPERM || status == Int32(-6600) {
                    throw MediaSourceError.authenticationFailed
                }
                throw MediaSourceError.mountFailed(status)
            }
            return (URL(fileURLWithPath: first, isDirectory: true), true)
        }
        activeMount = task
        defer { activeMount = nil }
        let (root, owned) = try await task.value
        mountedURL = root
        ownsMount = owned
        return root
    }

    /// Unmount the share if this instance mounted it (or `force` to unmount regardless).
    public func unmount(force: Bool = false) async throws {
        guard let mountedURL else { return }
        defer { self.mountedURL = nil; ownsMount = false }
        guard ownsMount || force else { return }
        try Self.unmountPath(mountedURL.path)
    }

    /// Run `body` against the mount root, remounting once if the mount went stale.
    func withMount<T>(_ body: (URL) throws -> T) async throws -> T {
        let root = try await mount()
        do {
            return try body(root)
        } catch {
            guard Self.isDisconnectError(error) || !Self.isLiveMount(root) else { throw error }
            if ownsMount { try? Self.unmountPath(root.path) }
            mountedURL = nil
            let again = try await mount()
            return try body(again)
        }
    }

    // MARK: Helpers (nonisolated, blocking)

    /// Pure userspace TCP reachability probe; never touches NetFS or kernel filesystems.
    static func isHostReachable(host: String, port: Int, timeout: TimeInterval = 3) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            private let conn: NWConnection
            private let cont: CheckedContinuation<Bool, Never>
            init(conn: NWConnection, cont: CheckedContinuation<Bool, Never>) { self.conn = conn; self.cont = cont }
            func finish(_ ok: Bool) {
                lock.lock()
                guard !done else { lock.unlock(); return }
                done = true
                lock.unlock()
                conn.stateUpdateHandler = nil
                conn.cancel()
                cont.resume(returning: ok)
            }
        }
        return await withCheckedContinuation { cont in
            let queue = DispatchQueue(label: "freefuse.tcp.probe", qos: .utility)
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
            let gate = Gate(conn: conn, cont: cont)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: gate.finish(true)
                case .failed, .cancelled: gate.finish(false)
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { gate.finish(false) }
        }
    }

    /// Resolve symlinks in the existing part of the path (the leaf may not exist yet).
    static func resolved(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        // URL.resolvingSymlinksInPath() strips "/private", which brings the symlink back; use realpath(3).
        var out = existing
        if let rp = realpath(existing.path, nil) {
            out = URL(fileURLWithPath: String(cString: rp), isDirectory: true)
            free(rp)
        }
        for t in tail { out.appendPathComponent(t, isDirectory: true) }
        return out
    }

    private static func mountSync(url: URL, mountPoint: URL?, user: String?, password: String?) -> (Int32, [String]) {
        let open = NSMutableDictionary()
        open[kNAUIOptionKey as String] = kNAUIOptionNoUI as String
        if user == nil { open[kNetFSUseGuestKey as String] = true }
        // Don't piggy-back on an existing authenticated session to the same server: the credentials
        // we were given must be verified (and a stale session must not be reused after a reconnect).
        open[kNetFSForceNewSessionKey as String] = true
        let mountOpts = NSMutableDictionary()
        mountOpts[kNetFSSoftMountKey as String] = true
        if mountPoint != nil { mountOpts[kNetFSMountAtMountDirKey as String] = true }
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, mountPoint as CFURL?, user as CFString?, password as CFString?,
                                       open as CFMutableDictionary, mountOpts as CFMutableDictionary, &points)
        let arr = (points?.takeRetainedValue() as? [String]) ?? []
        return (status, arr)
    }

    static func unmountPath(_ path: String) throws {
        if Darwin.unmount(path, 0) == 0 { return }
        if Darwin.unmount(path, MNT_FORCE) == 0 { return }
        // Fall back to umount(8), which goes through the same checks but handles autofs edge cases.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = [path]
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw MediaSourceError.mountFailed(errno) }
    }

    static func isDisconnectError(_ error: Error) -> Bool {
        let ns = error as NSError
        let codes: Set<Int> = [Int(ENOTCONN), Int(EIO), Int(ETIMEDOUT), Int(ESTALE), Int(ENXIO), Int(ENETRESET),
                               Int(ECONNRESET), Int(EPIPE)]
        if ns.domain == NSPOSIXErrorDomain, codes.contains(ns.code) { return true }
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain,
           codes.contains(u.code) { return true }
        return false
    }

    /// Mounted SMB filesystems: (mount-from, mount-on).
    static func smbMounts() -> [(from: String, on: String)] { mounts(type: "smbfs") }

    /// Mounted filesystems of one type ("smbfs", "nfs"): (mount-from, mount-on).
    static func mounts(type wanted: String) -> [(from: String, on: String)] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let buf else { return [] }
        var out: [(String, String)] = []
        for i in 0..<Int(n) {
            var fs = buf[i]
            let type = withUnsafePointer(to: &fs.f_fstypename) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            guard type == wanted else { continue }
            let from = withUnsafePointer(to: &fs.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &fs.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            out.append((from, on))
        }
        return out
    }

    static func isLiveMount(_ url: URL) -> Bool {
        // No realpath here: stat()ing a dead mount can block until the soft-mount timeout.
        func norm(_ p: String) -> String {
            var p = URL(fileURLWithPath: p).standardizedFileURL.path
            for pre in ["/var/", "/tmp/", "/etc/"] where p.hasPrefix(pre) { p = "/private" + p }
            if p.count > 1, p.hasSuffix("/") { p.removeLast() }
            return p
        }
        let want = norm(url.path)
        return smbMounts().contains { norm($0.on) == want }
    }

    /// Match "//user@host:port/share" (user and port optional) against an existing smbfs mount.
    static func findExistingMount(host: String, port: Int?, share: String, user: String?) -> URL? {
        for m in smbMounts() {
            guard let parsed = parseMountFrom(m.from) else { continue }
            guard parsed.host.caseInsensitiveCompare(host) == .orderedSame,
                  parsed.share.caseInsensitiveCompare(share) == .orderedSame else { continue }
            if let port, let p = parsed.port, p != port { continue }
            if port != nil, port != 445, parsed.port == nil { continue }
            if let user, let u = parsed.user, u.caseInsensitiveCompare(user) != .orderedSame { continue }
            return URL(fileURLWithPath: m.on, isDirectory: true)
        }
        return nil
    }

    static func parseMountFrom(_ s: String) -> (user: String?, host: String, port: Int?, share: String)? {
        guard s.hasPrefix("//") else { return nil }
        var rest = Substring(s.dropFirst(2))
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at]).removingPercentEncoding
            if let semi = user?.firstIndex(of: ";") { user = String(user![user!.index(after: semi)...]) } // DOMAIN;user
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

    // MARK: Safe SMB share enumeration

    /// Validates host/username/port and builds `smbutil view` arguments without ever putting passwords in argv.
    public static func buildEnumerateArguments(host: String, port: Int? = nil, username: String? = nil,
                                               allowPrompt: Bool = false) throws -> [String] {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              !trimmedHost.hasPrefix("-"),
              !trimmedHost.hasPrefix("/"),
              trimmedHost.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              !trimmedHost.contains("@"), !trimmedHost.contains("/") else {
            throw MediaSourceError.invalidConfiguration("无效的 SMB 主机地址")
        }
        if let port, !(1...65535).contains(port) {
            throw MediaSourceError.invalidConfiguration("无效的 SMB 端口")
        }
        let cleanUser: String?
        if let username = username?.trimmingCharacters(in: .whitespacesAndNewlines), !username.isEmpty {
            guard username.rangeOfCharacter(from: .controlCharacters) == nil,
                  !username.contains("@"), !username.contains("/"), !username.contains(":") else {
                throw MediaSourceError.invalidConfiguration("无效的 SMB 用户名")
            }
            cleanUser = username
        } else {
            cleanUser = nil
        }

        let hostSpec = (port != nil && port != 445) ? "\(trimmedHost):\(port!)" : trimmedHost
        let target: String
        if let cleanUser {
            let encodedUser = cleanUser.addingPercentEncoding(withAllowedCharacters: .urlUserAllowed) ?? cleanUser
            target = "//\(encodedUser)@\(hostSpec)"
        } else {
            target = "//\(hostSpec)"
        }
        return allowPrompt ? ["view", "-f", target] : ["view", "-N", target]
    }

    /// Parses `smbutil view` tabular output into `SMBShareInfo` entries.
    public static func parseShareListOutput(_ output: String, includeAdministrative: Bool = false) -> [SMBShareInfo] {
        var results: [SMBShareInfo] = []
        var seen = Set<String>()
        var pastHeader = false
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if !pastHeader {
                if line.hasPrefix("---") {
                    pastHeader = true
                }
                continue
            }
            if line.hasSuffix(" shares listed") || line.lowercased().hasPrefix("server ") { continue }
            // Columns in `smbutil view` are separated by 2+ spaces (or tabs).
            let parts = line.components(separatedBy: CharacterSet.whitespaces)
            // Find the type token among known types (`Disk`, `Pipe`, `Printer`, `IPC`) from the right side,
            // or split on runs of >= 2 spaces so share names with single spaces survive.
            let columns = splitColumns(line)
            guard !columns.isEmpty else { continue }
            let name = columns[0]
            let type = columns.count >= 2 ? columns[1] : "Disk"
            let comment = columns.count >= 3 ? columns[2...].joined(separator: " ") : nil
            _ = parts
            if !includeAdministrative {
                if type.caseInsensitiveCompare("Pipe") == .orderedSame
                    || type.caseInsensitiveCompare("Printer") == .orderedSame
                    || type.caseInsensitiveCompare("IPC") == .orderedSame
                    || name.hasSuffix("$") {
                    continue
                }
            }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            results.append(SMBShareInfo(name: name, type: type, comment: comment?.isEmpty == true ? nil : comment))
        }
        return results
    }

    private static func splitColumns(_ line: String) -> [String] {
        var cols: [String] = []
        var current = ""
        var spaceRun = 0
        for ch in line {
            if ch == " " || ch == "\t" {
                spaceRun += 1
                if spaceRun == 1 && ch == " " {
                    current.append(ch)
                } else if spaceRun >= 2 {
                    let trimmed = current.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { cols.append(trimmed) }
                    current = ""
                }
            } else {
                spaceRun = 0
                current.append(ch)
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { cols.append(tail) }
        return cols
    }

    /// Safely enumerates visible shares on an SMB server.
    /// Enforces a hard timeout and output byte limit, and never passes the password in CLI arguments or environment.
    public static func enumerateShares(
        host: String,
        port: Int? = nil,
        username: String? = nil,
        password: String? = nil,
        timeout: TimeInterval = 8,
        maxOutputBytes: Int = 256 << 10
    ) async throws -> [SMBShareInfo] {
        let hasPassword = !(password?.isEmpty ?? true)
        let args = try buildEnumerateArguments(host: host, port: port, username: username, allowPrompt: hasPassword)
        let clampedTimeout = min(30, max(0.5, timeout))
        let clampedLimit = min(1 << 20, max(4096, maxOutputBytes))
        let secret = password

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let output = try runSMBUtilBounded(
                        arguments: args,
                        password: secret,
                        timeout: clampedTimeout,
                        maxOutputBytes: clampedLimit
                    )
                    continuation.resume(returning: parseShareListOutput(output))
                } catch {
                    continuation.resume(throwing: scrubSecret(error, secret: secret))
                }
            }
        }
    }

    private static func scrubSecret(_ error: Error, secret: String?) -> Error {
        guard let secret, !secret.isEmpty else { return error }
        let desc = String(describing: error)
        if desc.contains(secret) {
            return MediaSourceError.authenticationFailed
        }
        return error
    }

    private static func runSMBUtilBounded(
        arguments: [String],
        password: String?,
        timeout: TimeInterval,
        maxOutputBytes: Int
    ) throws -> String {
        let executable = URL(fileURLWithPath: "/usr/bin/smbutil")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw MediaSourceError.unsupported("系统缺少 smbutil 工具")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        // Never pass password via argv or environment. When a password is provided, feed it
        // over a pty after `smbutil` prompts, or run with `-N` when no password is needed.
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        let outPipe = Pipe()
        let errPipe = Pipe()

        if password != nil {
            guard openpty(&masterFD, &slaveFD, nil, nil, nil) == 0 else {
                throw MediaSourceError.mountFailed(errno)
            }
            let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: false)
            process.standardInput = slaveHandle
            process.standardOutput = outPipe
            process.standardError = errPipe
        } else {
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outPipe
            process.standardError = errPipe
        }

        defer {
            if masterFD >= 0 { Darwin.close(masterFD) }
            if slaveFD >= 0 { Darwin.close(slaveFD) }
        }

        final class StateBox: @unchecked Sendable {
            let lock = NSLock()
            var timedOut = false
            var overflowed = false
            var outData = Data()
            var errData = Data()
        }
        let state = StateBox()
        try process.run()
        if slaveFD >= 0 {
            Darwin.close(slaveFD)
            slaveFD = -1
        }
        if let password, masterFD >= 0 {
            let payload = Data((password + "\n").utf8)
            _ = payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(masterFD, base, payload.count)
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler {
            state.lock.withLock { state.timedOut = true }
            if process.isRunning {
                process.terminate()
                kill(process.processIdentifier, SIGKILL)
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let group = DispatchGroup()
        func drain(_ handle: FileHandle, intoErr: Bool) {
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    let exceeded = state.lock.withLock { () -> Bool in
                        if intoErr {
                            if state.errData.count + chunk.count > maxOutputBytes {
                                state.overflowed = true
                                return true
                            }
                            state.errData.append(chunk)
                        } else {
                            if state.outData.count + chunk.count > maxOutputBytes {
                                state.overflowed = true
                                return true
                            }
                            state.outData.append(chunk)
                        }
                        return false
                    }
                    if exceeded {
                        if process.isRunning {
                            process.terminate()
                            kill(process.processIdentifier, SIGKILL)
                        }
                        break
                    }
                }
            }
        }
        drain(outPipe.fileHandleForReading, intoErr: false)
        drain(errPipe.fileHandleForReading, intoErr: true)

        process.waitUntilExit()
        group.wait()

        let (timedOut, overflowed, outData, errData) = state.lock.withLock {
            (state.timedOut, state.overflowed, state.outData, state.errData)
        }
        if timedOut {
            throw MediaSourceError.mountFailed(ETIMEDOUT)
        }
        if overflowed {
            throw MediaSourceError.decoding("SMB 共享列表输出超出限制")
        }
        guard process.terminationStatus == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).lowercased()
            if errText.contains("auth") || errText.contains("denied") || errText.contains("password") {
                throw MediaSourceError.authenticationFailed
            }
            throw MediaSourceError.mountFailed(process.terminationStatus)
        }
        return String(decoding: outData, as: UTF8.self)
    }
}
