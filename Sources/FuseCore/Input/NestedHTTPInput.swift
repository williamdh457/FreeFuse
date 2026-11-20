import CFFmpeg
import Foundation

/// FFmpeg opens HLS playlists, keys and segments through this origin-bound bridge. Credentials never
/// enter FFmpeg's HTTP redirect handling. Whole resources are bounded and released by io_close2.
final class NestedHTTPInput {
    private let root: URL
    private let headers: [String: String]
    private let credential: URLCredential?
    private let cancellation: CancellationToken
    private let configuration: URLSessionConfiguration?
    private let lock = NSLock()
    private var resources: [UInt: Resource] = [:]
    private var residentBytes = 0
    private var pendingResources = 0
    private var reservedBytes = 0
    init(url: URL, headers: [String: String], credential: URLCredential?, cancellation: CancellationToken, configuration: URLSessionConfiguration? = nil) {
        root = url; self.headers = headers; self.credential = credential; self.configuration = configuration
        let owned = CancellationToken(); self.cancellation = owned
        // Closing one demuxer must not cancel the whole playback session (HLS seeks replace demuxers).
        cancellation.onCancel { [weak owned] in owned?.cancel() }
    }
    deinit {
        // Failed opens/cancelled manifests may leave child IOs that FFmpeg never returns to io_close2.
        // No open call can remain active once the owning demuxer has joined its worker.
        lock.lock(); let pointers = resources.keys.compactMap { UnsafeMutablePointer<AVIOContext>(bitPattern: $0) }; lock.unlock()
        pointers.forEach { close($0) }
    }
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        return ["http", "https"].contains(b.scheme?.lowercased() ?? "") && b.user == nil && b.password == nil
            && a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }
    func open(_ url: String, output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?, flags: Int32) -> Int32 {
        output?.pointee = nil
        guard flags & AVIO_FLAG_WRITE == 0, let output, let target = URL(string: url), Self.sameOrigin(root, target),
              !cancellation.isCancelled else { return ff_averror(EACCES) }
        let limit = target.pathExtension.lowercased() == "m3u8" ? 4 << 20 : 64 << 20
        lock.lock()
        guard resources.count + pendingResources < 16,
              residentBytes + reservedBytes <= (128 << 20) - limit else { lock.unlock(); return ff_averror(ENOMEM) }
        pendingResources += 1; reservedBytes += limit; lock.unlock()
        defer { lock.lock(); pendingResources -= 1; reservedBytes -= limit; lock.unlock() }
        do {
            let data = try HTTPResourceReader.read(url: target, headers: headers, cancellationToken: cancellation,
                limit: limit, credential: credential, configuration: configuration)
            if cancellation.isCancelled { return ff_averror(ECANCELED) }
            let resource = Resource(data, cancellation: cancellation)
            lock.lock()
            guard !cancellation.isCancelled else { lock.unlock(); return ff_averror(ECANCELED) }
            let bufferSize: Int32 = 32768
            guard let buffer = av_malloc(Int(bufferSize))?.assumingMemoryBound(to: UInt8.self) else { lock.unlock(); return ff_averror(ENOMEM) }
            guard let io = avio_alloc_context(buffer, bufferSize, 0, Unmanaged.passUnretained(resource).toOpaque(), { opaque, dest, count in
                guard let opaque, let dest, count > 0 else { return ff_averror(EINVAL) }
                return Unmanaged<Resource>.fromOpaque(opaque).takeUnretainedValue().read(dest, count)
            }, nil, { opaque, offset, whence in
                guard let opaque else { return -1 }
                return Unmanaged<Resource>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence)
            }) else { av_free(buffer); lock.unlock(); return ff_averror(ENOMEM) }
            io.pointee.seekable = AVIO_SEEKABLE_NORMAL
            resources[UInt(bitPattern: io)] = resource; residentBytes += data.count
            lock.unlock(); output.pointee = io; return 0
        } catch { return cancellation.isCancelled ? ff_averror(ECANCELED) : ff_averror(EIO) }
    }
    func close(_ io: UnsafeMutablePointer<AVIOContext>) {
        // Keep the Swift resource alive until native AVIO destruction finishes.
        lock.lock(); let resource = resources.removeValue(forKey: UInt(bitPattern: io))
        residentBytes -= resource?.data.count ?? 0; lock.unlock()
        guard resource != nil else { return }
        av_freep(&io.pointee.buffer); var pointer: UnsafeMutablePointer<AVIOContext>? = io; avio_context_free(&pointer)
        withExtendedLifetime(resource) {}
    }
    func cancel() { cancellation.cancel() }
    private final class Resource {
        let data: Data
        private let cancellation: CancellationToken
        private var position = 0
        init(_ data: Data, cancellation: CancellationToken) { self.data = data; self.cancellation = cancellation }
        func read(_ target: UnsafeMutablePointer<UInt8>, _ count: Int32) -> Int32 {
            if cancellation.isCancelled { return ff_averror(ECANCELED) }
            let length = min(Int(count), data.count - position)
            guard length > 0 else { return ff_averror_eof() }
            data.withUnsafeBytes { target.update(from: $0.baseAddress!.advanced(by: position).assumingMemoryBound(to: UInt8.self), count: length) }
            position += length; return Int32(length)
        }
        func seek(_ offset: Int64, _ whence: Int32) -> Int64 {
            if cancellation.isCancelled { return -1 }
            if whence & AVSEEK_SIZE != 0 { return Int64(data.count) }
            let base: Int64
            switch whence & ~AVSEEK_FORCE { case SEEK_SET: base = 0; case SEEK_CUR: base = Int64(position); case SEEK_END: base = Int64(data.count); default: return -1 }
            let (next, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, next >= 0, next <= data.count else { return -1 }
            position = Int(next); return next
        }
    }
}
