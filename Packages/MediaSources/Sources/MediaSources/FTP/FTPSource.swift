import CCurl
import Foundation

/// FTP / FTPS share over the system libcurl (Infuse: FCCurlShare + FCFTPBrowser on libcurl).
/// Listing uses MLSD, falling back to LIST parsing; playback hands the player a random-access reader
/// that keeps one RETR running for sequential reads and restarts it (REST) on seeks.
public final class FTPSource: MediaSource, @unchecked Sendable {
    public enum Security: String, Codable, Sendable {
        /// Plain FTP.
        case none
        /// AUTH TLS on port 21 (control + data encrypted).
        case explicit
        /// TLS from the first byte (ftps://, usually port 990).
        case implicit
    }

    public let id: UUID
    public let kind: SourceKind = .ftp
    public let displayName: String
    let connection: FTPConnection

    public init(id: UUID = UUID(), displayName: String? = nil, host: String, port: Int? = nil, basePath: String = "/",
                username: String? = nil, password: String? = nil, security: Security = .none, allowInvalidCertificates: Bool = false) {
        self.id = id
        self.displayName = displayName ?? host
        connection = FTPConnection(host: host, port: port, basePath: SourcePath.normalize(basePath), username: username,
                                   password: password, security: security, allowInvalidCertificates: allowInvalidCertificates)
    }

    public func list(path: String) async throws -> [SourceEntry] {
        let dir = SourcePath.normalize(path)
        let c = connection
        return try await Task.detached(priority: .userInitiated) { try c.list(dir) }.value
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        let c = connection
        let path = SourcePath.normalize(entry.path)
        var subs: [URL] = []
        // Sidecar subtitles are small: fetch them now so the player can open them as files.
        if let siblings = try? await list(path: SourcePath.parent(path)) {
            for sub in SourcePath.sidecarSubtitles(for: entry, in: siblings) {
                if let local = try? await Task.detached(operation: { try c.download(sub.path, limit: 8 << 20) }).value {
                    subs.append(local)
                }
            }
        }
        if entry.fileExtension == "strm" {
            let local = try await Task.detached { try c.download(path, limit: STRMParser.maxFileSize) }.value
            defer { try? FileManager.default.removeItem(at: local) }
            let data = try Data(contentsOf: local)
            let target = try STRMParser.parse(data: data)
            return PlayableItem(url: target.url, headers: target.headers, externalSubtitles: subs,
                                title: entry.name, allowsCrossOriginRedirects: true)
        }
        var size = entry.size
        if size == nil { size = try await Task.detached { try c.size(of: path) }.value }
        let known = size
        return PlayableItem(url: c.url(for: path, directory: false, withCredentials: false),
                            externalSubtitles: subs, title: entry.name,
                            reader: ReaderProvider { FTPReader(connection: c, path: path, size: known) })
    }

    public func testConnection() async throws {
        let c = connection
        _ = try await Task.detached(priority: .userInitiated) { try c.list("/") }.value
    }
}

extension FTPSource: FileOperations {
    public var deletionIsPermanent: Bool { true }
    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        let name = try FileOperationNames.validate(newName)
        let to = SourcePath.join(SourcePath.parent(entry.path), name)
        let c = connection
        // RNTO silently overwrites on most servers: refuse when the name is taken.
        if try await list(path: SourcePath.parent(entry.path)).contains(where: { $0.name == name }) {
            throw MediaSourceError.invalidConfiguration("“\(name)” already exists")
        }
        try await Task.detached { try c.command(["RNFR " + c.serverPath(entry.path), "RNTO " + c.serverPath(to)]) }.value
        var e = entry; e.name = name; e.path = to; return e
    }
    public func delete(_ entry: SourceEntry) async throws {
        let c = connection
        let cmd = (entry.isDirectory ? "RMD " : "DELE ") + c.serverPath(entry.path)
        try await Task.detached { try c.command([cmd]) }.value
    }
}

// MARK: - libcurl plumbing

final class FTPConnection: @unchecked Sendable {
    let host: String, port: Int?, basePath: String
    let username: String?, password: String?
    let security: FTPSource.Security
    let allowInvalidCertificates: Bool
    private static let globalInit: Void = { curl_global_init(Int(CURL_GLOBAL_DEFAULT)) }()

    init(host: String, port: Int?, basePath: String, username: String?, password: String?, security: FTPSource.Security, allowInvalidCertificates: Bool) {
        _ = Self.globalInit
        self.host = host; self.port = port; self.basePath = basePath; self.username = username; self.password = password
        self.security = security; self.allowInvalidCertificates = allowInvalidCertificates
    }

    /// Absolute server path for a source path ("/" = basePath).
    func serverPath(_ path: String) -> String { SourcePath.normalize(basePath + "/" + path) }

    /// ftp(s)://host:port/<percent-encoded path>. Credentials go through CURLOPT_USERNAME/PASSWORD, never the URL.
    func url(for path: String, directory: Bool, withCredentials: Bool) -> URL {
        var c = URLComponents()
        c.scheme = security == .implicit ? "ftps" : "ftp"
        c.host = host; c.port = port
        var p = serverPath(path)
        if directory, !p.hasSuffix("/") { p += "/" }
        c.path = p
        return c.url!
    }

    final class Sink {
        var data = Data()
        var limit: Int?
        var reachedLimit = false
        var cancelled: () -> Bool = { false }
        var onData: ((Data) -> Bool)?
    }

    func makeHandle() -> UnsafeMutableRawPointer {
        curl_easy_init()!
    }

    func configure(_ h: UnsafeMutableRawPointer, url: URL) {
        ff_curl_setopt_str(h, CURLOPT_URL, url.absoluteString)
        ff_curl_setopt_long(h, CURLOPT_NOSIGNAL, 1)
        ff_curl_setopt_long(h, CURLOPT_CONNECTTIMEOUT, 15)
        ff_curl_setopt_long(h, CURLOPT_LOW_SPEED_LIMIT, 1)
        ff_curl_setopt_long(h, CURLOPT_LOW_SPEED_TIME, 30)
        ff_curl_setopt_long(h, CURLOPT_FTP_USE_EPSV, 1)
        ff_curl_setopt_long(h, CURLOPT_TCP_KEEPALIVE, 1)
        // Keep the user's IPv6-off policy: resolve and connect over IPv4 only.
        ff_curl_setopt_long(h, CURLOPT_IPRESOLVE, Int(CURL_IPRESOLVE_V4))
        if let username { ff_curl_setopt_str(h, CURLOPT_USERNAME, username) }
        if let password { ff_curl_setopt_str(h, CURLOPT_PASSWORD, password) }
        if security == .explicit { ff_curl_setopt_long(h, CURLOPT_USE_SSL, Int(CURLUSESSL_ALL.rawValue)) }
        if security != .none, allowInvalidCertificates {
            ff_curl_setopt_long(h, CURLOPT_SSL_VERIFYPEER, 0); ff_curl_setopt_long(h, CURLOPT_SSL_VERIFYHOST, 0)
        }
    }

    /// Runs one transfer; `prepare` adds request-specific options.
    @discardableResult
    func perform(_ h: UnsafeMutableRawPointer, sink: Sink, prepare: (UnsafeMutableRawPointer) -> Void) throws -> CURLcode {
        let box = Unmanaged.passRetained(sink)
        defer { box.release() }
        ff_curl_setopt_write(h) { ptr, size, n, ud in
            let sink = Unmanaged<Sink>.fromOpaque(ud!).takeUnretainedValue()
            let count = size * n
            if sink.cancelled() { return 0 }
            guard let ptr else { return count }
            if let onData = sink.onData { return onData(Data(bytes: ptr, count: count)) ? count : 0 }
            if let limit = sink.limit {
                let room = limit - sink.data.count
                if room <= count { sink.data.append(Data(bytes: ptr, count: max(0, room))); sink.reachedLimit = true; return 0 }
            }
            sink.data.append(Data(bytes: ptr, count: count)); return count
        }
        ff_curl_setopt_ptr(h, CURLOPT_WRITEDATA, box.toOpaque())
        ff_curl_setopt_xfer(h) { ud, _, _, _, _ in Unmanaged<Sink>.fromOpaque(ud!).takeUnretainedValue().cancelled() ? 1 : 0 }
        ff_curl_setopt_ptr(h, CURLOPT_XFERINFODATA, box.toOpaque())
        prepare(h)
        let code = curl_easy_perform(h)
        if code == CURLE_OK || (code == CURLE_WRITE_ERROR && sink.reachedLimit) { return code }
        if sink.cancelled() { throw MediaSourceError.cancelled }
        throw Self.error(code, handle: h)
    }

    static func error(_ code: CURLcode, handle: UnsafeMutableRawPointer) -> MediaSourceError {
        var response = 0
        _ = ff_curl_getinfo_long(handle, CURLINFO_RESPONSE_CODE, &response)
        switch code {
        case CURLE_LOGIN_DENIED: return .authenticationFailed
        case CURLE_REMOTE_FILE_NOT_FOUND: return .notFound("FTP \(response)")
        case CURLE_REMOTE_ACCESS_DENIED where response == 550: return .notFound("FTP 550")
        default:
            let text = String(cString: curl_easy_strerror(code))
            return .unsupported("FTP: \(text)\(response > 0 ? " (\(response))" : "")")
        }
    }

    func list(_ dir: String) throws -> [SourceEntry] {
        let h = makeHandle(); defer { curl_easy_cleanup(h) }
        let url = self.url(for: dir, directory: true, withCredentials: false)
        let utf8 = curl_slist_append(nil, "*OPTS UTF8 ON"); defer { curl_slist_free_all(utf8) }
        let mlsd = Sink()
        do {
            configure(h, url: url)
            try perform(h, sink: mlsd) { h in
                ff_curl_setopt_str(h, CURLOPT_CUSTOMREQUEST, "MLSD")
                ff_curl_setopt_slist(h, CURLOPT_QUOTE, utf8)
            }
            let entries = FTPListing.parseMLSD(String(decoding: mlsd.data, as: UTF8.self), in: dir)
            if !entries.isEmpty || mlsd.data.isEmpty { return entries.sortedForBrowsing() }
        } catch MediaSourceError.authenticationFailed { throw MediaSourceError.authenticationFailed }
        catch {}
        curl_easy_reset(h)
        configure(h, url: url)
        let list = Sink()
        try perform(h, sink: list) { h in ff_curl_setopt_slist(h, CURLOPT_QUOTE, utf8) }
        return FTPListing.parseLIST(String(decoding: list.data, as: UTF8.self), in: dir).sortedForBrowsing()
    }

    func size(of path: String) throws -> Int64? {
        let h = makeHandle(); defer { curl_easy_cleanup(h) }
        configure(h, url: url(for: path, directory: false, withCredentials: false))
        try perform(h, sink: Sink()) { h in ff_curl_setopt_long(h, CURLOPT_NOBODY, 1); ff_curl_setopt_long(h, CURLOPT_FILETIME, 1) }
        var len: curl_off_t = -1
        _ = ff_curl_getinfo_off(h, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &len)
        return len >= 0 ? Int64(len) : nil
    }

    /// Small file → temp file URL (sidecar subtitles, NFO).
    func download(_ path: String, limit: Int) throws -> URL {
        let h = makeHandle(); defer { curl_easy_cleanup(h) }
        configure(h, url: url(for: path, directory: false, withCredentials: false))
        let sink = Sink(); sink.limit = limit + 1
        try perform(h, sink: sink) { _ in }
        guard sink.data.count <= limit else { throw MediaSourceError.unsupported("file too large") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuseFTP", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(UUID().uuidString + "-" + (path as NSString).lastPathComponent)
        try sink.data.write(to: file, options: .atomic)
        return file
    }

    /// Raw commands (RNFR/RNTO, DELE, RMD) on the control connection.
    func command(_ commands: [String]) throws {
        let h = makeHandle(); defer { curl_easy_cleanup(h) }
        configure(h, url: url(for: "/", directory: true, withCredentials: false))
        var list: UnsafeMutablePointer<curl_slist>?
        for c in commands { list = curl_slist_append(list, c) }
        defer { curl_slist_free_all(list) }
        try perform(h, sink: Sink()) { h in ff_curl_setopt_slist(h, CURLOPT_QUOTE, list); ff_curl_setopt_long(h, CURLOPT_NOBODY, 1) }
    }
}

// MARK: - Random-access reader

/// Keeps one RETR streaming into a bounded window; sequential reads are served from it, other offsets
/// restart the transfer with REST. Reads block (IO threads only).
final class FTPReader: RandomAccessReader, @unchecked Sendable {
    let connection: FTPConnection
    let path: String
    let size: Int64?
    private let cond = NSCondition()
    private var stream: Stream?
    private var closed = false
    static let window = 16 << 20
    static let lookahead: Int64 = 8 << 20

    final class Stream: @unchecked Sendable {   // guarded by `cond`
        let start: Int64
        var dataStart: Int64
        var data = Data()
        var finished = false
        var error: Error?
        var cancelled = false
        init(start: Int64) { self.start = start; dataStart = start }
        var end: Int64 { dataStart + Int64(data.count) }
    }

    init(connection: FTPConnection, path: String, size: Int64?) {
        self.connection = connection; self.path = path; self.size = size
    }

    deinit { cancel() }

    func cancel() {
        cond.lock(); closed = true; stream?.cancelled = true; cond.broadcast(); cond.unlock()
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw MediaSourceError.invalidConfiguration("bad range") }
        if count == 0 || size.map({ offset >= $0 }) == true { return Data() }
        cond.lock(); defer { cond.unlock() }
        var restarts = 0
        while true {
            if closed { throw MediaSourceError.cancelled }
            if let s = stream, offset >= s.dataStart, offset <= s.end + Self.lookahead {
                // Fill the whole request (bounded by half the window so the producer can always make room).
                let want = offset + Int64(min(count, Self.window / 2))
                while !closed, s.error == nil, !s.finished, s.end < want { cond.wait() }
                if closed { throw MediaSourceError.cancelled }
                if s.end > offset {
                    let from = Int(offset - s.dataStart)
                    let n = min(count, s.data.count - from)
                    let out = s.data.subdata(in: from..<(from + n))
                    // Keep 1 MiB behind the read position for small backward hops (container probing).
                    let keep = max(0, from - (1 << 20))
                    if keep > 0 { s.data.removeSubrange(0..<keep); s.dataStart += Int64(keep) }
                    cond.broadcast()
                    return out
                }
                if s.finished, !s.cancelled, s.error == nil { return Data() }   // EOF
                if !s.cancelled, restarts >= 2 { throw s.error ?? MediaSourceError.unsupported("FTP stream ended") }
                if s.cancelled { continue }
            }
            restarts += 1
            startStream(at: offset)
        }
    }

    /// Caller holds `cond`.
    private func startStream(at offset: Int64) {
        stream?.cancelled = true
        let s = Stream(start: offset)
        stream = s
        let connection = connection, path = path, cond = cond
        let t = Thread {
            let h = connection.makeHandle(); defer { curl_easy_cleanup(h) }
            connection.configure(h, url: connection.url(for: path, directory: false, withCredentials: false))
            let sink = FTPConnection.Sink()
            sink.cancelled = { cond.lock(); defer { cond.unlock() }; return s.cancelled }
            sink.onData = { chunk in
                cond.lock(); defer { cond.unlock() }
                while !s.cancelled, s.data.count >= FTPReader.window { cond.wait() }
                if s.cancelled { return false }
                s.data.append(chunk); cond.broadcast(); return true
            }
            var failure: Error?
            do { try connection.perform(h, sink: sink) { h in if offset > 0 { ff_curl_setopt_off(h, CURLOPT_RESUME_FROM_LARGE, curl_off_t(offset)) } } }
            catch { failure = error }
            cond.lock(); s.finished = true; if !s.cancelled { s.error = failure }; cond.broadcast(); cond.unlock()
        }
        t.name = "FreeFuse.FTPReader"; t.qualityOfService = .userInitiated
        t.start()
    }
}

// MARK: - Listing parsers

enum FTPListing {
    /// RFC 3659 MLSD: "type=file;size=123;modify=20240101120000; name".
    static func parseMLSD(_ text: String, in dir: String) -> [SourceEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let sp = line.firstIndex(of: " ") else { return nil }
            let name = String(line[line.index(after: sp)...])
            var facts: [String: String] = [:]
            for f in line[..<sp].split(separator: ";") {
                let kv = f.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { facts[kv[0].lowercased()] = String(kv[1]) }
            }
            let type = facts["type"]?.lowercased() ?? "file"
            guard type == "file" || type == "dir", name != ".", name != "..", !name.isEmpty, !hidden(name) else { return nil }
            let modified = facts["modify"].flatMap { mlsdDate.date(from: String($0.prefix(14))) }
            return SourceEntry(name: name, isDirectory: type == "dir", size: type == "file" ? facts["size"].flatMap { Int64($0) } : nil,
                               modified: modified, path: SourcePath.join(dir, name))
        }
    }

    /// Unix "ls -l" and Windows/IIS "MM-DD-YY HH:MMPM <DIR> name" listings.
    static func parseLIST(_ text: String, in dir: String) -> [SourceEntry] {
        text.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = String(raw)
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            if let first = line.first, "-dl".contains(first), cols.count >= 9 {
                // perms links owner group size month day time|year name...
                guard let range = nameRange(line, skippingColumns: 8) else { return nil }
                var name = String(line[range])
                if first == "l", let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
                guard name != ".", name != "..", !hidden(name) else { return nil }
                let isDir = first == "d"
                return SourceEntry(name: name, isDirectory: isDir, size: isDir ? nil : Int64(cols[4]), modified: nil, path: SourcePath.join(dir, name))
            }
            if cols.count >= 4, cols[0].contains("-"), let r = nameRange(line, skippingColumns: 3) {
                let name = String(line[r]); let isDir = cols[2] == "<DIR>"
                guard !hidden(name) else { return nil }
                return SourceEntry(name: name, isDirectory: isDir, size: isDir ? nil : Int64(cols[2]), modified: nil, path: SourcePath.join(dir, name))
            }
            return nil
        }
    }

    private static func hidden(_ name: String) -> Bool { name.hasPrefix(".") || name.hasPrefix("@eaDir") || name == "#recycle" }

    /// Index after the first `n` whitespace-separated columns (names may contain spaces).
    private static func nameRange(_ line: String, skippingColumns n: Int) -> Range<String.Index>? {
        var i = line.startIndex, seen = 0
        while seen < n {
            while i < line.endIndex, line[i] == " " { i = line.index(after: i) }
            guard i < line.endIndex else { return nil }
            while i < line.endIndex, line[i] != " " { i = line.index(after: i) }
            seen += 1
        }
        while i < line.endIndex, line[i] == " " { i = line.index(after: i) }
        return i < line.endIndex ? i..<line.endIndex : nil
    }

    static let mlsdDate: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMddHHmmss"; return f
    }()
}
