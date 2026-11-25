import CLibSSH2
import CryptoKit
import Darwin
import Foundation

/// An SSH file share with mandatory SHA-256 server identity verification.
public final class SFTPSource: MediaSource {
    public let id: UUID
    public let kind: SourceKind = .sftp
    public let displayName: String
    private let configuration: SFTPConfiguration

    public enum Authentication: Codable, Sendable {
        case password(String)
        case privateKey(pem: String, passphrase: String?)
    }

    public init(id: UUID = UUID(), displayName: String? = nil, host: String, port: Int = 22, basePath: String = "/",
                username: String, hostKeyFingerprint: String, authentication: Authentication) {
        self.id = id
        self.displayName = displayName ?? host
        self.configuration = SFTPConfiguration(host: host, port: port, basePath: SourcePath.normalize(basePath),
                                               username: username, hostKeyFingerprint: hostKeyFingerprint,
                                               authentication: authentication)
    }

    /// Decodes the OpenSSH SHA256 fingerprint format shown by ssh-keygen.
    static func hostKeyDigest(_ fingerprint: String) -> Data? {
        let value = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("SHA256:") else { return nil }
        let rest = String(value.dropFirst(7))
        let padded = rest + String(repeating: "=", count: (4 - rest.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), data.count == SHA256.byteCount else { return nil }
        return data
    }

    public func testConnection() async throws {
        try await withConnection { connection in
            let handle = try connection.open(path: "/", directory: true)
            _ = libssh2_sftp_close_handle(handle)
        }
    }

    public func list(path: String) async throws -> [SourceEntry] {
        try await withConnection { connection in
            let handle = try connection.open(path: path, directory: true)
            defer { libssh2_sftp_close_handle(handle) }
            var result: [SourceEntry] = []
            var nameBuffer = [CChar](repeating: 0, count: 4096)
            while true {
                try connection.socket.checkCancellation()
                var attributes = LIBSSH2_SFTP_ATTRIBUTES()
                let count = libssh2_sftp_readdir_ex(handle, &nameBuffer, nameBuffer.count, nil, 0, &attributes)
                if count == 0 { return result.sortedForBrowsing() }
                guard count > 0, count <= nameBuffer.count else { throw connection.failure("读取目录") }
                guard let name = String(bytes: nameBuffer.prefix(Int(count)).map({ UInt8(bitPattern: $0) }), encoding: .utf8),
                      !name.isEmpty, !name.contains("/"), !name.contains("\0") else {
                    throw MediaSourceError.decoding("SFTP 文件名不是有效的 UTF-8")
                }
                if name == "." || name == ".." { continue }
                let mode = attributes.permissions & UInt(LIBSSH2_SFTP_S_IFMT)
                guard attributes.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0 else {
                    throw MediaSourceError.decoding("SFTP 目录项缺少文件类型")
                }
                guard mode == LIBSSH2_SFTP_S_IFREG || mode == LIBSSH2_SFTP_S_IFDIR else { continue }
                let size = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 ? Int64(exactly: attributes.filesize) : nil
                let modified = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0
                    ? Date(timeIntervalSince1970: TimeInterval(attributes.mtime)) : nil
                result.append(SourceEntry(name: name, isDirectory: mode == LIBSSH2_SFTP_S_IFDIR,
                                          size: size, modified: modified, path: SourcePath.join(path, name)))
            }
        }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        guard !entry.isDirectory else { throw MediaSourceError.unsupported("目录不可直接播放") }
        try configuration.validate()
        let configuration = self.configuration
        let path = SourcePath.normalize(entry.path)
        var components = URLComponents()
        components.scheme = "sftp"
        components.host = configuration.host
        components.port = configuration.port
        components.path = SourcePath.normalize(configuration.basePath + path)
        guard let url = components.url else { throw MediaSourceError.invalidConfiguration("SFTP 地址无效") }

        return PlayableItem(url: url, title: entry.name, reader: ReaderProvider {
            try SFTPReader(configuration: configuration, path: path)
        })
    }

    private func withConnection<Result: Sendable>(
        _ operation: @escaping @Sendable (SFTPSession) throws -> Result
    ) async throws -> Result {
        let configuration = self.configuration
        let socket = SFTPSocket()
        let task = Task.detached(priority: .utility) {
            try operation(SFTPSession(configuration: configuration, socket: socket))
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            socket.cancel()
        }
    }
}

private struct SFTPConfiguration: Sendable {
    let host: String
    let port: Int
    let basePath: String
    let username: String
    let hostKeyFingerprint: String
    let authentication: SFTPSource.Authentication

    @discardableResult
    func validate() throws -> Data {
        guard !host.isEmpty, !host.contains(":"), !host.contains("\0"), (1...65535).contains(port),
              !username.isEmpty, !username.contains("\0"), !basePath.contains("\0"),
              let digest = SFTPSource.hostKeyDigest(hostKeyFingerprint) else {
            throw MediaSourceError.invalidConfiguration("请检查 SFTP 地址、用户名和 SHA256 主机指纹")
        }
        return digest
    }
}

private final class SFTPSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false

    deinit { closeSocket() }

    func connect(host: String, port: Int) throws -> Int32 {
        try checkCancellation()
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var addresses: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, String(port), &hints, &addresses)
        guard status == 0, let addresses else { throw MediaSourceError.notMounted }
        defer { freeaddrinfo(addresses) }
        let deadline = ProcessInfo.processInfo.systemUptime + 8
        var next: UnsafeMutablePointer<addrinfo>? = addresses
        while let address = next {
            try checkCancellation()
            next = address.pointee.ai_next
            let descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard descriptor >= 0 else { continue }
            let registered = lock.withLock {
                guard !cancelled else { return false }
                fd = descriptor
                return true
            }
            guard registered else {
                Darwin.close(descriptor)
                throw MediaSourceError.cancelled
            }
            var yes: Int32 = 1
            guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0,
                  fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                closeSocket()
                continue
            }
            let flags = fcntl(descriptor, F_GETFL)
            if flags >= 0 && fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 {
                let result = Darwin.connect(descriptor, address.pointee.ai_addr, address.pointee.ai_addrlen)
                if result == 0 || (errno == EINPROGRESS && waitForConnection(descriptor, deadline: deadline)) {
                    try checkCancellation()
                    return descriptor
                }
            }
            closeSocket()
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
        }
        try checkCancellation()
        throw MediaSourceError.notMounted
    }

    private func waitForConnection(_ descriptor: Int32, deadline: TimeInterval) -> Bool {
        var event = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        while ProcessInfo.processInfo.systemUptime < deadline {
            if lock.withLock({ cancelled }) { return false }
            let ready = poll(&event, 1, 200)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0 else { return false }
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            return getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
        }
        return false
    }

    func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw MediaSourceError.cancelled }
    }

    func cancel() {
        lock.withLock {
            cancelled = true
            if fd >= 0 { _ = shutdown(fd, SHUT_RDWR) }
        }
    }

    func closeSocket() {
        lock.withLock {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }
    }
}

private final class SFTPSession {
    private static let initialized = libssh2_init(0) == 0
    let socket: SFTPSocket
    private let session: OpaquePointer
    private let sftp: OpaquePointer
    private let root: String

    init(configuration: SFTPConfiguration, socket: SFTPSocket) throws {
        let expectedKey = try configuration.validate()
        guard Self.initialized else { throw MediaSourceError.unsupported("无法初始化 SSH") }
        let descriptor = try socket.connect(host: configuration.host, port: configuration.port)
        guard let session = libssh2_session_init_ex(nil, nil, nil, nil) else {
            throw MediaSourceError.unsupported("无法分配 SSH 会话")
        }
        var connected = false
        defer { if !connected { libssh2_session_free(session) } }
        libssh2_session_set_blocking(session, 1)
        libssh2_session_set_timeout(session, 8000)
        guard libssh2_session_handshake(session, descriptor) == 0 else {
            try socket.checkCancellation()
            throw MediaSourceError.notMounted
        }

        var size = 0
        guard let key = libssh2_session_hostkey(session, &size, nil), size > 0,
              Data(SHA256.hash(data: Data(bytes: key, count: size))) == expectedKey else {
            throw MediaSourceError.invalidConfiguration("SFTP 服务器主机指纹不匹配")
        }

        let user = configuration.username
        let authStatus: Int32
        switch configuration.authentication {
        case .password(let password):
            guard let length = UInt32(exactly: password.utf8.count) else {
                throw MediaSourceError.invalidConfiguration("SFTP 密码过长")
            }
            authStatus = libssh2_userauth_password_ex(session, user, UInt32(user.utf8.count), password, length, nil)
        case .privateKey(let pem, let passphrase):
            guard passphrase?.contains("\0") != true else {
                throw MediaSourceError.invalidConfiguration("SFTP 私钥口令包含无效字符")
            }
            authStatus = libssh2_userauth_publickey_frommemory(session, user, user.utf8.count, nil, 0, pem,
                                                                pem.utf8.count, passphrase)
        }
        guard authStatus == 0 else {
            try socket.checkCancellation()
            throw MediaSourceError.authenticationFailed
        }
        guard let sftp = libssh2_sftp_init(session) else {
            try socket.checkCancellation()
            throw MediaSourceError.unsupported("远端没有启用 SFTP")
        }
        do {
            self.root = try Self.realPath(configuration.basePath, sftp: sftp)
        } catch {
            libssh2_sftp_shutdown(sftp)
            try socket.checkCancellation()
            throw error
        }
        self.sftp = sftp
        self.session = session
        self.socket = socket
        connected = true
    }

    deinit {
        libssh2_sftp_shutdown(sftp)
        libssh2_session_free(session)
        socket.closeSocket()
    }

    private static func realPath(_ path: String, sftp: OpaquePointer) throws -> String {
        guard !path.contains("\0") else { throw MediaSourceError.invalidConfiguration("SFTP 路径无效") }
        var buffer = [CChar](repeating: 0, count: 16_384)
        let count = libssh2_sftp_symlink_ex(sftp, path, UInt32(path.utf8.count), &buffer, UInt32(buffer.count),
                                             LIBSSH2_SFTP_REALPATH)
        guard count > 0, count <= buffer.count,
              let canonical = String(bytes: buffer.prefix(Int(count)).map({ UInt8(bitPattern: $0) }), encoding: .utf8),
              canonical.hasPrefix("/"), !canonical.contains("\0") else {
            throw MediaSourceError.notFound(path)
        }
        return SourcePath.normalize(canonical)
    }

    func open(path: String, directory: Bool) throws -> OpaquePointer {
        try socket.checkCancellation()
        let relative = SourcePath.normalize(path)
        let absolute = root == "/" ? relative : (relative == "/" ? root : root + relative)
        let canonical = try Self.realPath(absolute, sftp: sftp)
        guard root == "/" || canonical == root || canonical.hasPrefix(root + "/") else {
            throw MediaSourceError.invalidConfiguration("SFTP 路径超出共享根目录")
        }
        let flags = directory ? 0 : UInt(LIBSSH2_FXF_READ)
        let type = directory ? LIBSSH2_SFTP_OPENDIR : LIBSSH2_SFTP_OPENFILE
        guard let handle = libssh2_sftp_open_ex(sftp, canonical, UInt32(canonical.utf8.count), flags, 0, type) else {
            try socket.checkCancellation()
            throw failure("打开远程路径")
        }
        return handle
    }

    func failure(_ operation: String) -> MediaSourceError {
        .unsupported("SFTP \(operation)失败（SSH \(libssh2_session_last_errno(session)) / SFTP \(libssh2_sftp_last_error(sftp))）")
    }
}

private final class SFTPReader: RandomAccessReader, @unchecked Sendable {
    let size: Int64?
    let modifiedAt: Date?
    private let connection: SFTPSession
    private let handle: OpaquePointer
    private let lock = NSLock()

    init(configuration: SFTPConfiguration, path: String) throws {
        let connection = try SFTPSession(configuration: configuration, socket: SFTPSocket())
        let handle = try connection.open(path: path, directory: false)
        var attributes = LIBSSH2_SFTP_ATTRIBUTES()
        guard libssh2_sftp_fstat_ex(handle, &attributes, 0) == 0 else {
            libssh2_sftp_close_handle(handle)
            throw connection.failure("读取文件属性")
        }
        if attributes.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0,
           attributes.permissions & UInt(LIBSSH2_SFTP_S_IFMT) != UInt(LIBSSH2_SFTP_S_IFREG) {
            libssh2_sftp_close_handle(handle)
            throw MediaSourceError.unsupported("SFTP 路径不是文件")
        }
        self.connection = connection
        self.handle = handle
        self.size = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0 ? Int64(exactly: attributes.filesize) : nil
        self.modifiedAt = attributes.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0
            ? Date(timeIntervalSince1970: TimeInterval(attributes.mtime)) : nil
    }

    deinit { libssh2_sftp_close_handle(handle) }

    func cancel() { connection.socket.cancel() }

    func reverify(expectedSize: Int64?, expectedModified: Date?) throws {
        try connection.socket.checkCancellation()
        try lock.withLock {
            try connection.socket.checkCancellation()
            var attributes = LIBSSH2_SFTP_ATTRIBUTES()
            guard libssh2_sftp_fstat_ex(handle, &attributes, 0) == 0 else {
                throw connection.failure("复验文件属性")
            }
            if attributes.flags & UInt(LIBSSH2_SFTP_ATTR_PERMISSIONS) != 0,
               attributes.permissions & UInt(LIBSSH2_SFTP_S_IFMT) != UInt(LIBSSH2_SFTP_S_IFREG) {
                throw MediaSourceError.unsupported("SFTP 路径已不再是常规文件")
            }
            if let expectedSize {
                guard attributes.flags & UInt(LIBSSH2_SFTP_ATTR_SIZE) != 0,
                      Int64(exactly: attributes.filesize) == expectedSize else {
                    throw MediaSourceError.invalidConfiguration("SFTP 源文件大小在传输期间发生变化")
                }
            }
            if let expectedModified {
                guard attributes.flags & UInt(LIBSSH2_SFTP_ATTR_ACMODTIME) != 0 else {
                    throw MediaSourceError.invalidConfiguration("SFTP 源文件缺少修改时间校验属性")
                }
                let actual = Date(timeIntervalSince1970: TimeInterval(attributes.mtime))
                if abs(actual.timeIntervalSince(expectedModified)) > 0.001 {
                    throw MediaSourceError.invalidConfiguration("SFTP 源文件修改时间在传输期间发生变化")
                }
            }
        }
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw MediaSourceError.invalidConfiguration("SFTP 读取范围无效") }
        try connection.socket.checkCancellation()
        let available = size.map { max(0, $0 - offset) } ?? Int64.max
        let length = min(count, Int(available), 2 << 20)
        guard length > 0 else { return Data() }
        return try lock.withLock {
            try connection.socket.checkCancellation()
            if libssh2_sftp_tell64(handle) != UInt64(offset) { libssh2_sftp_seek64(handle, UInt64(offset)) }
            var buffer = [CChar](repeating: 0, count: length)
            var read = 0
            try buffer.withUnsafeMutableBufferPointer { bytes in
                guard let start = bytes.baseAddress else { return }
                while read < length {
                    try connection.socket.checkCancellation()
                    let result = libssh2_sftp_read(handle, start.advanced(by: read), length - read)
                    if result == 0 { break }
                    guard result > 0 else {
                        try connection.socket.checkCancellation()
                        throw connection.failure("读取文件")
                    }
                    read += result
                }
            }
            return buffer.withUnsafeBytes { Data($0.prefix(read)) }
        }
    }
}
