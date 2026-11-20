import Foundation

public struct DownloadItem: Sendable, Identifiable, Hashable, Codable {
    public enum State: Sendable, Hashable, Codable {
        case queued, downloading, paused, completed
        case failed(String)

        public var isFinished: Bool {
            switch self {
            case .completed, .failed: true
            default: false
            }
        }
    }

    public var id: UUID
    public var url: URL
    public var fileName: String
    public var state: State
    public var bytesReceived: Int64
    public var totalBytes: Int64?
    /// Final location once completed.
    public var localURL: URL?
    public var dateAdded: Date
    /// True when resume data is on disk (pause / interrupted).
    public var canResume: Bool

    public var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return Double(bytesReceived) / Double(totalBytes)
    }
}

/// Queued URLSession downloads into `~/Movies/FreeFuse`, with pause/resume (resume data persisted to disk,
/// so interrupted downloads survive an app relaunch).
///
/// Secret headers (Authorization, tokens) are kept in memory only. After a relaunch, items come back
/// paused; resuming them uses the resume data (which embeds the original request), or – if that is gone –
/// call `resume(id:headers:)` with fresh headers.
public actor DownloadManager {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("FreeFuse", isDirectory: true)
    }

    public nonisolated let directory: URL
    public let maxConcurrent: Int
    private var stateDirectory: URL { directory.appendingPathComponent(".freefuse-downloads", isDirectory: true) }
    private var queueFile: URL { stateDirectory.appendingPathComponent("queue.json") }

    private var order: [UUID] = []
    private var itemsByID: [UUID: DownloadItem] = [:]
    private var headersByID: [UUID: [String: String]] = [:]
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    // Authenticated / signed cloud URLs and URLSession resume blobs embed credentials.
    // Keep both in memory; queue.json stores only an opaque placeholder after relaunch.
    private var privateURLs = Set<UUID>()
    private var privateResume: [UUID: Data] = [:]
    private var refreshers: [UUID: LinkRefresher] = [:]
    private var preparing: [UUID: Task<Void, Never>] = [:]
    private var prepared = Set<UUID>()
    private var refreshRetries: [UUID: Int] = [:]
    private var crossOrigin = Set<UUID>()
    /// Reader-backed items (FTP, cloud drives…): copied by a background loop into `<id>.part`, resumable
    /// from the part length while the app runs. The provider is in memory only (holds credentials).
    private var readersByID: [UUID: ReaderProvider] = [:]
    private var readerJobs: [UUID: ReaderCopyJob] = [:]
    private var waiters: [UUID: [CheckedContinuation<DownloadItem, Never>]] = [:]
    private var observers: [UUID: AsyncStream<DownloadItem>.Continuation] = [:]
    private let delegate: DownloadDelegate
    private let session: URLSession

    public init(directory: URL = DownloadManager.defaultDirectory, maxConcurrent: Int = 2,
                configuration: URLSessionConfiguration = .default) {
        self.directory = directory
        self.maxConcurrent = max(1, maxConcurrent)
        let delegate = DownloadDelegate(staging: directory.appendingPathComponent(".freefuse-downloads", isDirectory: true))
        self.delegate = delegate
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: q)
        try? FileManager.default.createDirectory(at: directory.appendingPathComponent(".freefuse-downloads"),
                                                 withIntermediateDirectories: true)
        let restored = Self.restore(from: directory.appendingPathComponent(".freefuse-downloads/queue.json"))
        for var item in restored {
            if !item.state.isFinished { item.state = .paused }
            itemsByID[item.id] = item
            order.append(item.id)
        }
        delegate.manager = self
    }

    // MARK: Public API

    public var items: [DownloadItem] { order.compactMap { itemsByID[$0] } }
    public func item(id: UUID) -> DownloadItem? { itemsByID[id] }

    /// Stream of item changes (progress throttled to ~4 per second per item).
    public func updates() -> AsyncStream<DownloadItem> {
        let (stream, cont) = AsyncStream.makeStream(of: DownloadItem.self, bufferingPolicy: .bufferingNewest(256))
        let key = UUID()
        observers[key] = cont
        cont.onTermination = { [weak self] _ in Task { await self?.removeObserver(key) } }
        return stream
    }

    @discardableResult
    public func enqueue(_ playable: PlayableItem, fileName: String? = nil) -> UUID {
        if let reader = playable.reader {
            let id = UUID()
            readersByID[id] = reader
            return enqueue(url: playable.url, id: id, fileName: fileName ?? playable.title.map(Self.sanitize) ?? playable.url.lastPathComponent)
        }
        let id = UUID()
        if let refresher = playable.linkRefresher { refreshers[id] = refresher; privateURLs.insert(id) }
        if playable.allowsCrossOriginRedirects { crossOrigin.insert(id) }
        return enqueue(url: playable.url, id: id, headers: playable.headers,
                       fileName: fileName ?? playable.title.map(Self.sanitize) ?? playable.url.lastPathComponent)
    }

    @discardableResult
    public func enqueue(url: URL, headers: [String: String] = [:], fileName: String? = nil) -> UUID {
        enqueue(url: url, id: UUID(), headers: headers, fileName: fileName)
    }

    private func enqueue(url: URL, id: UUID, headers: [String: String] = [:], fileName: String?) -> UUID {
        if !headers.isEmpty || url.query != nil || url.user != nil || url.password != nil { privateURLs.insert(id) }
        let name = Self.sanitize(fileName ?? url.lastPathComponent)
        let item = DownloadItem(id: id, url: url, fileName: name.isEmpty ? id.uuidString : name, state: .queued,
                                bytesReceived: 0, totalBytes: nil, localURL: nil, dateAdded: Date(), canResume: false)
        itemsByID[id] = item
        headersByID[id] = headers
        order.append(id)
        persist()
        emit(item)
        pump()
        return id
    }

    /// Pause, keeping resume data on disk.
    public func pause(id: UUID) async {
        if let preparation = preparing.removeValue(forKey: id) {
            preparation.cancel()
            if var it = itemsByID[id] { it.state = .paused; set(it) }
            pump(); return
        }
        if let job = readerJobs.removeValue(forKey: id) {
            job.cancel()
            if var it = itemsByID[id] { it.canResume = true; if !it.state.isFinished { it.state = .paused }; set(it) }
            pump(); return
        }
        guard let task = tasks[id] else {
            if var it = itemsByID[id], it.state == .queued { it.state = .paused; set(it) }
            return
        }
        tasks[id] = nil
        let data = await task.cancelByProducingResumeData()
        if var it = itemsByID[id] {
            if let data {
                saveResume(data, id: id)
                it.canResume = true
            }
            if !it.state.isFinished { it.state = .paused }
            set(it)
        }
        pump()
    }

    /// Resume a paused/failed item. Pass `headers` to replace the in-memory headers (e.g. after relaunch).
    public func resume(id: UUID, headers: [String: String]? = nil) {
        guard var it = itemsByID[id], it.state != .completed, tasks[id] == nil, readerJobs[id] == nil, preparing[id] == nil else { return }
        if let headers { headersByID[id] = headers }
        it.state = .queued
        set(it)
        pump()
    }

    /// Stop and delete partial data; the item is removed from the list.
    public func cancel(id: UUID) {
        preparing.removeValue(forKey: id)?.cancel()
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        readerJobs.removeValue(forKey: id)?.cancel()
        try? FileManager.default.removeItem(at: partURL(id))
        readersByID[id] = nil
        tasks[id]?.cancel()
        tasks[id] = nil
        try? FileManager.default.removeItem(at: resumeURL(id))
        if var it = itemsByID[id] {
            it.state = .failed("cancelled")
            finish(it)
        }
        itemsByID[id] = nil
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        headersByID[id] = nil
        order.removeAll { $0 == id }
        persist()
        pump()
    }

    /// Forget a finished item (does not delete the downloaded file).
    public func remove(id: UUID) {
        guard let it = itemsByID[id], it.state.isFinished || it.state == .paused, tasks[id] == nil, preparing[id] == nil, readerJobs[id] == nil else { return }
        try? FileManager.default.removeItem(at: resumeURL(id))
        itemsByID[id] = nil
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        headersByID[id] = nil
        order.removeAll { $0 == id }
        persist()
    }

    /// Suspend until the item completes or fails.
    public func waitUntilFinished(id: UUID) async -> DownloadItem? {
        guard let it = itemsByID[id] else { return nil }
        if it.state.isFinished { return it }
        return await withCheckedContinuation { waiters[id, default: []].append($0) }
    }

    // MARK: Scheduling

    private func pump() {
        let active = tasks.count + readerJobs.count + preparing.count
        guard active < maxConcurrent else { return }
        let next = order.compactMap { itemsByID[$0] }.filter { $0.state == .queued && tasks[$0.id] == nil && readerJobs[$0.id] == nil && preparing[$0.id] == nil }
        for var it in next.prefix(maxConcurrent - active) {
            if let refresher = refreshers[it.id], prepared.remove(it.id) == nil {
                let id = it.id
                it.state = .downloading; set(it)
                preparing[id] = Task { [weak self] in
                    do { let link = try await refresher.refresh(); try Task.checkCancellation(); await self?.cloudPrepared(id: id, link: link, error: nil) }
                    catch { if !Task.isCancelled { await self?.cloudPrepared(id: id, link: nil, error: "云盘链接刷新失败，请重新授权后重试") } }
                }
                continue
            }
            if let provider = readersByID[it.id] {
                let job = ReaderCopyJob(id: it.id, provider: provider, part: partURL(it.id), manager: self)
                readerJobs[it.id] = job
                it.state = .downloading; it.canResume = false
                set(it)
                job.start()
                continue
            }
            if (try? Data(contentsOf: resumeURL(it.id))) == nil, it.url.scheme?.hasPrefix("http") != true {
                // A reader item restored after relaunch: the credentials-bearing provider is gone.
                it.state = .failed("请重新从来源开始下载"); finish(it); continue
            }
            let task: URLSessionDownloadTask
            if let data = privateResume.removeValue(forKey: it.id) ?? (try? Data(contentsOf: resumeURL(it.id))) {
                task = session.downloadTask(withResumeData: data)
                try? FileManager.default.removeItem(at: resumeURL(it.id))
            } else {
                var req = URLRequest(url: it.url)
                for (k, v) in headersByID[it.id] ?? [:] { req.setValue(v, forHTTPHeaderField: k) }
                task = session.downloadTask(with: req)
                it.bytesReceived = 0
            }
            task.taskDescription = it.id.uuidString
            tasks[it.id] = task
            it.state = .downloading
            it.canResume = false
            set(it)
            task.resume()
        }
    }

    // MARK: Delegate callbacks

    private var lastEmit: [UUID: ContinuousClock.Instant] = [:]

    func didWrite(id: UUID, written: Int64, expected: Int64) {
        guard var it = itemsByID[id], tasks[id] != nil else { return }
        it.bytesReceived = written
        it.totalBytes = expected > 0 ? expected : it.totalBytes
        itemsByID[id] = it
        let now = ContinuousClock.now
        if let last = lastEmit[id], now - last < .milliseconds(250) { return }
        lastEmit[id] = now
        emit(it)
    }

    func didFinish(id: UUID, stagedFile: URL, statusCode: Int?) {
        tasks[id] = nil
        guard var it = itemsByID[id] else { try? FileManager.default.removeItem(at: stagedFile); return }
        if let statusCode, !(200..<300).contains(statusCode) {
            try? FileManager.default.removeItem(at: stagedFile)
            if [401, 403, 404, 410].contains(statusCode), refreshers[id] != nil, (refreshRetries[id] ?? 0) < 1 {
                refreshRetries[id, default: 0] += 1; privateResume[id] = nil
                it.state = .queued; set(it); pump(); return
            }
            it.state = .failed("HTTP \(statusCode)")
            finish(it)
            pump()
            return
        }
        do {
            let dest = uniqueDestination(for: it.fileName)
            try FileManager.default.moveItem(at: stagedFile, to: dest)
            let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            it.localURL = dest
            it.bytesReceived = size ?? it.bytesReceived
            it.totalBytes = size ?? it.totalBytes
            it.state = .completed
        } catch {
            it.state = .failed("move failed: \(error.localizedDescription)")
        }
        finish(it)
        pump()
    }

    func didFail(id: UUID, error: Error, resumeData: Data?) {
        // Cancellation by pause()/cancel() already handled there.
        guard tasks[id] != nil else { return }
        tasks[id] = nil
        guard var it = itemsByID[id] else { return }
        if let resumeData {
            saveResume(resumeData, id: id)
            it.canResume = true
        }
        it.state = .failed(privateURLs.contains(id) ? "下载连接失败，请从来源重试" : error.localizedDescription)
        finish(it)
        pump()
    }

    func readerProgress(id: UUID, written: Int64, total: Int64?) { didWriteReader(id: id, written: written, total: total) }

    private func didWriteReader(id: UUID, written: Int64, total: Int64?) {
        guard var it = itemsByID[id], readerJobs[id] != nil else { return }
        it.bytesReceived = written; it.totalBytes = total ?? it.totalBytes
        itemsByID[id] = it
        let now = ContinuousClock.now
        if let last = lastEmit[id], now - last < .milliseconds(250) { return }
        lastEmit[id] = now
        emit(it)
    }

    func readerFinished(id: UUID, error: String?) {
        guard readerJobs.removeValue(forKey: id) != nil, var it = itemsByID[id] else { return }
        if let error {
            it.state = .failed(error); it.canResume = true
            finish(it); pump(); return
        }
        readersByID[id] = nil
        didFinish(id: id, stagedFile: partURL(id), statusCode: nil)
    }

    // MARK: Helpers

    private func set(_ it: DownloadItem) {
        itemsByID[it.id] = it
        persist()
        emit(it)
    }

    private func finish(_ it: DownloadItem) {
        set(it)
        for w in waiters.removeValue(forKey: it.id) ?? [] { w.resume(returning: it) }
    }

    private func emit(_ it: DownloadItem) { for c in observers.values { c.yield(it) } }
    private func removeObserver(_ key: UUID) { observers[key] = nil }

    private func partURL(_ id: UUID) -> URL { stateDirectory.appendingPathComponent("\(id.uuidString).reader.part") }

    private func resumeURL(_ id: UUID) -> URL { stateDirectory.appendingPathComponent("\(id.uuidString).resume") }

    private func uniqueDestination(for name: String) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = directory.appendingPathComponent(name)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    private func cloudPrepared(id: UUID, link: ResolvedLink?, error: String?) {
        guard preparing.removeValue(forKey: id) != nil, var it = itemsByID[id] else { return }
        if let link {
            it.url = link.url; headersByID[id] = link.headers; prepared.insert(id); it.state = .queued; set(it)
        } else { it.state = .failed(error ?? "云盘链接刷新失败"); finish(it) }
        pump()
    }

    private func saveResume(_ data: Data, id: UUID) {
        if privateURLs.contains(id) { privateResume[id] = data }
        else { try? data.write(to: resumeURL(id), options: .atomic) }
    }

    func redirected(id: UUID, from origin: URL, request: URLRequest) -> URLRequest? {
        guard let target = request.url, target.user == nil, target.password == nil else { return nil }
        if ServerStreamURL.sameOrigin(origin, target) { return request }
        guard crossOrigin.contains(id), origin.scheme == "https", target.scheme == "https" else { return nil }
        var clean = request
        clean.allHTTPHeaderFields = clean.allHTTPHeaderFields?.filter { !["authorization", "cookie", "x-plex-token", "x-emby-token"].contains($0.key.lowercased()) }
        return clean
    }

    private func persist() {
        let list = order.compactMap { id -> DownloadItem? in
            guard var it = itemsByID[id] else { return nil }
            if privateURLs.contains(id) {
                it.url = URL(string: "freefuse-download://\(id.uuidString)")!
                it.canResume = false
            }
            return it
        }
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        try? data.write(to: queueFile, options: .atomic)
    }

    private static func restore(from url: URL) -> [DownloadItem] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DownloadItem].self, from: data)) ?? []
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\\0").union(.controlCharacters)
        return name.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
    }
}

/// URLSession delegate; moves the finished file synchronously (URLSession deletes it on return),
/// then hops to the actor.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let staging: URL
    weak var manager: DownloadManager?

    init(staging: URL) { self.staging = staging }

    private func id(_ task: URLSessionTask) -> UUID? { task.taskDescription.flatMap(UUID.init(uuidString:)) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let id = id(task), let origin = task.originalRequest?.url else { completionHandler(nil); return }
        let m = manager
        Task { completionHandler(await m?.redirected(id: id, from: origin, request: request)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = id(downloadTask) else { return }
        let staged = staging.appendingPathComponent("\(id.uuidString).part")
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: staged)
        do { try FileManager.default.moveItem(at: location, to: staged) } catch { return }
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode
        let m = manager
        Task { await m?.didFinish(id: id, stagedFile: staged, statusCode: status) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = id(downloadTask) else { return }
        let m = manager
        Task { await m?.didWrite(id: id, written: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        guard let id = id(downloadTask) else { return }
        let m = manager
        Task { await m?.didWrite(id: id, written: fileOffset, expected: expectedTotalBytes) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = id(task) else { return }
        if (error as? URLError)?.code == .cancelled { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let m = manager
        Task { await m?.didFail(id: id, error: error, resumeData: resume) }
    }
}

/// Copies a RandomAccessReader into a part file on its own thread, appending from the current part length.
final class ReaderCopyJob: @unchecked Sendable {
    let id: UUID
    let provider: ReaderProvider
    let part: URL
    weak var manager: DownloadManager?
    private let lock = NSLock()
    private var reader: (any RandomAccessReader)?
    private var cancelled = false

    init(id: UUID, provider: ReaderProvider, part: URL, manager: DownloadManager) {
        self.id = id; self.provider = provider; self.part = part; self.manager = manager
    }

    func cancel() {
        lock.lock(); cancelled = true; let r = reader; lock.unlock()
        r?.cancel()
    }

    func start() {
        let t = Thread { [self] in run() }
        t.name = "FreeFuse.ReaderDownload"; t.qualityOfService = .utility
        t.start()
    }

    private func run() {
        var failure: String?
        do {
            let r = try provider.make()
            lock.lock(); reader = r; let stop = cancelled; lock.unlock()
            defer { r.cancel() }
            if stop { return }
            if !FileManager.default.fileExists(atPath: part.path) {
                try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: part.path, contents: nil)
            }
            let fh = try FileHandle(forWritingTo: part)
            defer { try? fh.close() }
            var offset = Int64(try fh.seekToEnd())
            let total = r.size
            while true {
                lock.lock(); let stop = cancelled; lock.unlock()
                if stop { return }
                if let total, offset >= total { break }
                let chunk = try r.read(at: offset, count: 1 << 20)
                if chunk.isEmpty { break }
                try fh.write(contentsOf: chunk)
                offset += Int64(chunk.count)
                let m = manager, id = id, o = offset
                Task { await m?.readerProgress(id: id, written: o, total: total) }
            }
        } catch {
            lock.lock(); let stop = cancelled; lock.unlock()
            if stop { return }
            failure = String(describing: error)
        }
        let m = manager, id = id, f = failure
        Task { await m?.readerFinished(id: id, error: f) }
    }
}
