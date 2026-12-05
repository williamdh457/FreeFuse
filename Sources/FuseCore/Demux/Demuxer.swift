import CFFmpeg
import Foundation

public struct OpenOptions: Sendable {
    public var cancellationToken: CancellationToken?
    public var headers: [String: String] = [:]
    public var userAgent = "FreeFuse/1.0"
    public var probeSize: Int64 = 10_000_000
    public var analyzeDuration: Int64 = 5_000_000
    /// Use FuseCore's own read-ahead IO for http(s) (default) instead of FFmpeg's http protocol.
    public var useCachingInput = true
    public var cacheMB = 64
    public var streamingCache: StreamingCacheConfiguration?
    /// HLS manifests and segments use bounded, same-origin authenticated HTTP resources.
    public var nestedHTTP = false
    var nestedHTTPConfiguration: URLSessionConfiguration?
    /// HTTP transport policy shared by primary input and any nested resources it opens.
    public var httpConfiguration: URLSessionConfiguration?
    /// Custom byte source (Blu-ray, DVD concat, ...). Takes precedence over the URL.
    public var source: ByteSource?
    public var formatHint: String?
    /// HTTP auth for challenges (Basic/Digest), when the pre-computed Authorization header may expire.
    public var credential: (user: String, password: String)?
    /// Re-resolves expiring temporary links (cloud drives) on rejection or shortly before `linkExpires`.
    public var linkRefresher: HTTPLinkRefresher?
    public var linkExpires: Date?
    /// Follow CDN redirects to other hosts (Authorization/Cookie/X-Emby/X-Plex/X-ZSpace are not forwarded there).
    public var allowCrossOriginRedirects = false
    /// Allow public multi-CDN playlists/segments/keys for HLS while stripping auth headers and blocking HTTPS downgrades.
    public var allowCrossOriginHLS = true
    /// Recovery policy forwarded to HTTPSource and NestedHTTPInput.
    public var recoveryPolicy = HTTPRecoveryPolicy()
    /// Enable interactive Blu-ray / DVD menu mode when opening a disc.
    public var discInteractiveMenus = false
    /// Source names can identify optical images even if the signed resource URL cannot.
    public var remoteOpticalImage = false
    /// Bounded probe deadline (seconds) for interactive disc streams to prevent infinite still frames from hanging open.
    public var interactiveProbeTimeout: TimeInterval = 8.0
    public init() {}
}

/// Immutable thread-safe copy of a subtitle stream's codec parameters, safe to consume off the demux thread.
final class SubtitleStreamSnapshot: @unchecked Sendable {
    let timeBase: AVRational
    let startTime: Double
    let codecpar: UnsafeMutablePointer<AVCodecParameters>

    init(timeBase: AVRational, startTime: Double, source: UnsafeMutablePointer<AVCodecParameters>) throws {
        self.timeBase = timeBase
        self.startTime = startTime
        guard let copy = avcodec_parameters_alloc() else {
            throw FFError(code: ff_averror(ENOMEM), context: "subtitle parameters alloc")
        }
        let r = avcodec_parameters_copy(copy, source)
        if r < 0 {
            var p: UnsafeMutablePointer<AVCodecParameters>? = copy
            avcodec_parameters_free(&p)
            throw FFError(code: r, context: "subtitle parameters copy")
        }
        self.codecpar = copy
    }

    deinit {
        var p: UnsafeMutablePointer<AVCodecParameters>? = codecpar
        avcodec_parameters_free(&p)
    }
}

/// libavformat-based demuxer. Runs a read thread that routes packets into per-stream queues.
public final class Demuxer: @unchecked Sendable {
    public let url: String
    public private(set) var ctx: UnsafeMutablePointer<AVFormatContext>?
    private let infoLock = NSLock()
    private var _info: MediaInfo!
    public var info: MediaInfo! {
        get { infoLock.lock(); defer { infoLock.unlock() }; return _info }
        set { infoLock.lock(); _info = newValue; infoLock.unlock() }
    }
    private let cancellationToken: CancellationToken?
    private var queues: [Int: PacketQueue] = [:]
    private var subtitleQueues: [Int: [PacketQueue]] = [:]
    private var subtitleHistory: [Int: [(time: Double, endTime: Double, packet: Packet)]] = [:]
    private var subtitleHistoryBytes = 0
    private let maxSubtitleHistoryWindow: Double = 25.0
    private let maxSubtitleHistoryBytes = 4 * 1024 * 1024
    private let fontCacheLock = NSLock()
    private var attachmentFonts: [(name: String, data: Data)] = []
    private var attachmentFontsVersion: UInt64 = 0
    private var storedSubtitleFonts: [(name: String, data: Data)]?
    private var subtitleStreamSnapshots: [Int: SubtitleStreamSnapshot] = [:]
    private var streamTimeBases: [Int: AVRational] = [:]
    private var thread: Thread?
    private let lock = NSCondition()
    private var stopFlag = false
    private var pendingSeek: (target: Double, precise: Bool)?
    private var interruptFlag = false
    private var probeDeadline: TimeInterval = 0
    private var probeTimedOut = false
    private var probeFinished = false
    public var maxBufferSeconds: Double = 60
    public var maxBufferBytes = 512 * 1024 * 1024
    private var storedEOF = false
    public var reachedEOF: Bool { lock.lock(); defer { lock.unlock() }; return storedEOF }
    private let errorLock = NSLock()
    private var storedFailure: Error?
    public private(set) var failure: Error? {
        get { errorLock.lock(); defer { errorLock.unlock() }; return storedFailure }
        set { errorLock.lock(); storedFailure = newValue; errorLock.unlock() }
    }
    public var onSeekCompleted: ((Double) -> Void)?
    var captionPrerollEnabled = false
    var onSeekCaptionPreroll: ((_ captions: [(time: Double, data: Data)], _ serial: Int) -> Void)?
    public private(set) var bytesRead: Int64 = 0
    public private(set) var input: CachingInput?
    private var directInput: DirectSequentialInput?
    public private(set) var discMenu: DiscMenuController?
    private var nestedInput: NestedHTTPInput?
    private var bluraySource: BluraySource?
    private var blurayTimeline: BlurayBranchTimeline?
    private var branchPositionByStream: [Int32: Int64] = [:]

    private lazy var needsSeekPreroll: Bool = {
        let n = info.formatName
        return n.contains("mpegts") || n.contains("mpeg") || n == "h264" || n == "hevc" || n.contains("vob")
    }()

    public init(url: String, options: OpenOptions = OpenOptions()) throws {
        self.url = url; cancellationToken = options.cancellationToken
        var options = options
        var discChapters: [Chapter]?
        // Probe, normal playback and AirPlay all use this same disc-aware demux path.
        if options.source == nil, !url.contains("://") || url.hasPrefix("file://") {
            let path = url.hasPrefix("file://") ? (URL(string: url)?.path ?? url) : url
            switch DiscDetector.detect(path) {
            case .bluray(let path)?:
                if options.discInteractiveMenus,
                   let menuSource = try? BlurayMenuSource(path: path, cancellationToken: options.cancellationToken),
                   menuSource.hasInteractiveMenus {
                    options.source = menuSource; options.formatHint = "mpegts"
                    self.discMenu = menuSource
                } else {
                    let source = try BluraySource(path: path)
                    options.source = source; options.formatHint = "mpegts"; discChapters = source.mainChapters
                }
            case .dvd(let paths)?:
                if options.discInteractiveMenus, let menuSource = try? DVDMenuSource(path: path), menuSource.hasInteractiveMenus {
                    options.source = menuSource; options.formatHint = "mpeg"
                    self.discMenu = menuSource
                } else {
                    let source = try DVDSource(paths: paths)
                    options.source = source; options.formatHint = "mpeg"; discChapters = source.chapters
                }
            case .image(let path)?:
                let source = try DiscImageSource(path: path, cancellation: options.cancellationToken)
                options.source = source; options.formatHint = source.formatHint; discChapters = source.chapters
            case nil: break
            }
        }
        let remoteURL = URL(string: url)
        let isRemote = url.contains("://") && remoteURL?.isFileURL == false
        let remoteDisc = isRemote && !options.nestedHTTP && (options.remoteOpticalImage ||
            ["iso", "img"].contains(remoteURL?.pathExtension.lowercased() ?? ""))
        if remoteDisc {
            let image: any ByteSource
            if let supplied = options.source {
                image = supplied
            } else if let remoteURL, ["http", "https"].contains(remoteURL.scheme?.lowercased() ?? "") {
                image = try HTTPSource(url: remoteURL, headers: options.headers,
                    credential: options.credential.map { URLCredential(user: $0.user, password: $0.password, persistence: .none) },
                    configuration: options.httpConfiguration, cancellationToken: options.cancellationToken,
                    recoveryPolicy: options.recoveryPolicy, refresher: options.linkRefresher,
                    expires: options.linkExpires, allowCrossOriginRedirects: options.allowCrossOriginRedirects)
            } else {
                throw FFError(code: -1, context: "Remote optical image requires a random access source")
            }
            let disc = try RemoteDiscImageSource(image: image, cancellation: options.cancellationToken)
            options.source = disc
            options.formatHint = disc.formatHint
            discChapters = disc.chapters
        }
        // Recognise an already-open interactive disc menu source passed via options.source
        // without re-opening the disc handle (used when rebuilding Demuxer on program switch).
        if self.discMenu == nil, let menu = options.source as? DiscMenuController {
            self.discMenu = menu
            if options.formatHint == nil {
                if menu is BlurayMenuSource { options.formatHint = "mpegts" }
                else if menu is DVDMenuSource { options.formatHint = "mpeg" }
            }
        }
        bluraySource = (options.source as? BluraySource)
            ?? (options.source as? DiscImageSource)?.blurayReader
            ?? (options.source as? RemoteDiscImageSource)?.blurayReader
        blurayTimeline = bluraySource?.branchTimeline
        var fmt: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        var committed = false
        defer { if !committed { avformat_close_input(&fmt); input?.close(); directInput?.close(); nestedInput?.cancel() } }
        fmt!.pointee.interrupt_callback.callback = { opaque in
            guard let opaque else { return 0 }
            let me = Unmanaged<Demuxer>.fromOpaque(opaque).takeUnretainedValue()
            me.lock.lock()
            let interrupted = me.interruptFlag
            let deadline = me.probeDeadline
            let timedOut = !me.probeFinished && deadline > 0 && ProcessInfo.processInfo.systemUptime >= deadline
            if timedOut {
                me.probeTimedOut = true
            }
            me.lock.unlock()
            return interrupted || timedOut || me.cancellationToken?.isCancelled == true ? 1 : 0
        }
        fmt!.pointee.interrupt_callback.opaque = Unmanaged.passUnretained(self).toOpaque()
        fmt!.pointee.probesize = options.probeSize
        fmt!.pointee.max_analyze_duration = options.analyzeDuration
        var dict: OpaquePointer?
        defer { av_dict_free(&dict) }
        if !options.headers.isEmpty {
            let h = options.headers.map { "\($0.key): \($0.value)\r\n" }.joined()
            av_dict_set(&dict, "headers", h, 0)
        }
        av_dict_set(&dict, "user_agent", options.userAgent, 0)
        av_dict_set(&dict, "reconnect", "1", 0)
        av_dict_set(&dict, "reconnect_streamed", "1", 0)
        av_dict_set(&dict, "reconnect_delay_max", "5", 0)
        if options.nestedHTTP || (options.httpConfiguration != nil && !remoteDisc) {
            guard let root = URL(string: url), ["http", "https"].contains(root.scheme?.lowercased() ?? "") else {
                throw FFError(code: -1, context: "HLS requires an HTTP origin")
            }
            let hlsCache = options.streamingCache ?? StreamingCacheConfiguration(mode: .memoryOnly, memoryMB: options.cacheMB)
            nestedInput = NestedHTTPInput(
                url: root,
                headers: options.headers,
                credential: options.credential.map { URLCredential(user: $0.user, password: $0.password, persistence: .forSession) },
                cancellation: options.cancellationToken ?? CancellationToken(),
                configuration: options.httpConfiguration ?? options.nestedHTTPConfiguration,
                allowCrossOrigin: options.allowCrossOriginHLS,
                streamingCache: hlsCache,
                recoveryPolicy: options.recoveryPolicy
            )
            fmt!.pointee.opaque = Unmanaged.passUnretained(self).toOpaque()
            fmt!.pointee.io_open = { context, output, url, flags, options in
                guard let context, let opaque = context.pointee.opaque, let url else { return ff_averror(EINVAL) }
                let owner = Unmanaged<Demuxer>.fromOpaque(opaque).takeUnretainedValue()
                return owner.nestedInput?.open(String(cString: url), output: output, flags: flags, options: options?.pointee) ?? ff_averror(EIO)
            }
            fmt!.pointee.io_close2 = { context, io in
                guard let context, let opaque = context.pointee.opaque, let io else { return ff_averror(EINVAL) }
                Unmanaged<Demuxer>.fromOpaque(opaque).takeUnretainedValue().nestedInput?.close(io); return 0
            }
            av_dict_set(&dict, "protocol_whitelist", "http,https,tcp,tls,crypto", 0)
        }
        let path = url.hasPrefix("file://") ? (URL(string: url)?.path ?? url) : url
        var src = options.source
        if src == nil, !options.nestedHTTP, options.useCachingInput || options.httpConfiguration != nil,
           let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
            src = try HTTPSource(url: u, headers: options.headers,
                                 credential: options.credential.map { URLCredential(user: $0.user, password: $0.password, persistence: .forSession) },
                                 configuration: options.httpConfiguration, cancellationToken: options.cancellationToken,
                                 recoveryPolicy: options.recoveryPolicy,
                                 refresher: options.linkRefresher, expires: options.linkExpires, allowCrossOriginRedirects: options.allowCrossOriginRedirects)
        }
        if let src {
            if src.isInteractiveStream {
                let di = DirectSequentialInput(source: src)
                directInput = di
                fmt!.pointee.pb = di.avio
                fmt!.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
            } else {
                let ci = options.streamingCache.map { CachingInput(source: src, configuration: $0, cancellationToken: options.cancellationToken) }
                    ?? CachingInput(source: src, cacheMB: options.cacheMB, cancellationToken: options.cancellationToken)
                input = ci
                fmt!.pointee.pb = ci.avio
                fmt!.pointee.flags |= AVFMT_FLAG_CUSTOM_IO
            }
        }
        // Keep remote demux packet queues compact (Infuse-style) so bulk read-ahead stays in
        // CachingInput's seek-reusable RAM/disk cache instead of draining into discard-on-seek AVPackets.
        if input != nil || nestedInput != nil {
            maxBufferSeconds = 12
            maxBufferBytes = 96 * 1024 * 1024
        }
        let ifmt = options.formatHint.flatMap { av_find_input_format($0) }
        var probeWatchdog: DispatchWorkItem?
        if let di = directInput, options.interactiveProbeTimeout > 0 {
            let timeout = options.interactiveProbeTimeout
            lock.lock()
            probeDeadline = ProcessInfo.processInfo.systemUptime + timeout
            probeTimedOut = false
            probeFinished = false
            lock.unlock()
            let work = DispatchWorkItem { [weak self, weak di] in
                guard let self else { return }
                self.lock.lock()
                defer { self.lock.unlock() }
                guard !self.probeFinished, self.probeDeadline > 0 else { return }
                self.probeTimedOut = true
                di?.interruptForProbeTimeout()
            }
            probeWatchdog = work
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + timeout, execute: work)
        }
        defer {
            lock.lock()
            probeFinished = true
            probeDeadline = 0
            probeWatchdog?.cancel()
            lock.unlock()
        }

        let r = avformat_open_input(&fmt, path, ifmt, &dict)
        av_dict_free(&dict)
        if r < 0 {
            lock.lock()
            let timedOut = probeTimedOut
            lock.unlock()
            if timedOut {
                throw FFError(code: ff_averror(ETIMEDOUT), context: "interactive disc probe timed out")
            }
            try check(r, "open media input")
        }

        let findResult = avformat_find_stream_info(fmt, nil)
        var timedOut = false
        var shouldThrowTimeout = false
        lock.lock()
        probeFinished = true
        probeDeadline = 0
        probeWatchdog?.cancel()
        timedOut = probeTimedOut
        if timedOut, let f = fmt {
            let hasVideo = (0..<Int(f.pointee.nb_streams)).contains { i in
                f.pointee.streams[i]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_VIDEO
            }
            if findResult >= 0 || hasVideo {
                directInput?.clearError()
                if let pb = f.pointee.pb {
                    pb.pointee.error = 0
                    pb.pointee.eof_reached = 0
                }
                discMenu?.resumeAfterProbeTimeout()
            } else {
                shouldThrowTimeout = true
            }
        }
        lock.unlock()
        if shouldThrowTimeout {
            throw FFError(code: ff_averror(ETIMEDOUT), context: "interactive disc probe timed out")
        } else if !timedOut, findResult < 0 {
            try check(findResult, "find_stream_info")
        }
        ctx = fmt
        var built = Demuxer.buildInfo(fmt!, url: url)
        if let blurayTimeline { built.duration = blurayTimeline.duration }
        if built.chapters.isEmpty, let discChapters { built.chapters = discChapters }
        info = built
        captureStreamMetadata(from: fmt!, mediaInfo: built)
        committed = true
    }

    /// Snapshots stream time bases, subtitle codec parameters and container font attachments
    /// strictly on the thread that owns `AVFormatContext` (init or demux readLoop between reads).
    private func captureStreamMetadata(from fmt: UnsafeMutablePointer<AVFormatContext>, mediaInfo: MediaInfo) {
        let fs = fmt.pointee.start_time
        let start = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        var newTimeBases: [Int: AVRational] = [:]
        var newSnapshots: [Int: SubtitleStreamSnapshot] = [:]
        var newAttachmentFonts: [(name: String, data: Data)] = []
        let count = Int(fmt.pointee.nb_streams)
        for i in 0..<count {
            guard let st = fmt.pointee.streams[i] else { continue }
            newTimeBases[i] = st.pointee.time_base
            if let par = st.pointee.codecpar, par.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE {
                if let snap = try? SubtitleStreamSnapshot(timeBase: st.pointee.time_base, startTime: start, source: par) {
                    newSnapshots[i] = snap
                }
            }
        }
        for s in mediaInfo.attachments where s.index >= 0 && s.index < count {
            guard let par = fmt.pointee.streams[s.index]?.pointee.codecpar?.pointee,
                  par.extradata_size > 0, let ext = par.extradata else { continue }
            let mime = s.mimeType ?? "", name = s.filename ?? "font"
            let lower = name.lowercased()
            guard mime.contains("font") || mime.contains("truetype") || mime.contains("opentype")
                    || lower.hasSuffix(".ttf") || lower.hasSuffix(".otf") || lower.hasSuffix(".ttc") else { continue }
            newAttachmentFonts.append((name: name, data: Data(bytes: ext, count: Int(par.extradata_size))))
        }
        lock.lock()
        for (k, v) in newTimeBases { streamTimeBases[k] = v }
        for (k, v) in newSnapshots where subtitleStreamSnapshots[k] == nil { subtitleStreamSnapshots[k] = v }
        lock.unlock()
        fontCacheLock.lock()
        if attachmentFonts.count != newAttachmentFonts.count {
            attachmentFonts = newAttachmentFonts
            attachmentFontsVersion &+= 1
            storedSubtitleFonts = nil
        }
        fontCacheLock.unlock()
    }

    func subtitleStreamSnapshot(for index: Int) throws -> SubtitleStreamSnapshot {
        lock.lock(); defer { lock.unlock() }
        guard let snap = subtitleStreamSnapshots[index] else {
            throw FFError(code: -1, context: "subtitle stream \(index) unavailable")
        }
        return snap
    }

    deinit {
        stop()
        if ctx != nil { avformat_close_input(&ctx) }
        input = nil
        directInput = nil
    }

    public func stream(_ index: Int) -> UnsafeMutablePointer<AVStream> { ctx!.pointee.streams[index]! }

    /// Creates (or returns) the queue for a stream; only queued streams are read.
    public func queue(for index: Int) -> PacketQueue {
        lock.lock(); defer { lock.unlock() }
        if let q = queues[index] { return q }
        let q = PacketQueue(timeBase: stream(index).pointee.time_base)
        queues[index] = q
        return q
    }

    /// Attaches a dedicated subscriber queue for an embedded subtitle stream and replays any cached packets
    /// in the recent history window so switching or swapping embedded subtitles does not require seeking
    /// and never shares a `PacketQueue` lifecycle between two active tracks.
    public func attachSubtitleQueue(for index: Int) -> PacketQueue {
        lock.lock(); defer { lock.unlock() }
        let tb = streamTimeBases[index] ?? AVRational(num: 1, den: 1000)
        let q = PacketQueue(timeBase: tb)
        if stopFlag {
            q.abort()
            return q
        }
        if let history = subtitleHistory[index], !history.isEmpty {
            for entry in history {
                q.put(entry.packet.clone())
            }
        }
        if storedEOF { q.putEOF() }
        subtitleQueues[index, default: []].append(q)
        return q
    }

    /// Detaches and aborts a single subtitle subscriber queue by identity without disturbing other subscribers.
    public func detachSubtitleQueue(_ queue: PacketQueue, for index: Int) {
        lock.lock()
        if var list = subtitleQueues[index] {
            list.removeAll { $0 === queue }
            if list.isEmpty { subtitleQueues.removeValue(forKey: index) }
            else { subtitleQueues[index] = list }
        }
        lock.unlock()
        queue.abort()
    }

    /// Returns cached container font attachments + sidecar `Fonts/` files, loaded once per demuxer
    /// without touching `AVFormatContext` off the demux thread.
    func cachedSubtitleFonts() -> [(name: String, data: Data)] {
        fontCacheLock.lock()
        if let cached = storedSubtitleFonts {
            fontCacheLock.unlock()
            return cached
        }
        let embedded = attachmentFonts
        let version = attachmentFontsVersion
        fontCacheLock.unlock()

        var sidecarFonts: [(name: String, data: Data)] = []
        for url in SubtitleTrack.sidecarFonts(near: [url]) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            sidecarFonts.append((name: url.lastPathComponent, data: data))
        }

        fontCacheLock.lock()
        if attachmentFontsVersion == version {
            let fonts = embedded + sidecarFonts
            if storedSubtitleFonts == nil { storedSubtitleFonts = fonts }
            let result = storedSubtitleFonts ?? fonts
            fontCacheLock.unlock()
            return result
        }
        let freshEmbedded = attachmentFonts
        let merged = freshEmbedded + sidecarFonts
        if storedSubtitleFonts == nil { storedSubtitleFonts = merged }
        let result = storedSubtitleFonts ?? merged
        fontCacheLock.unlock()
        return result
    }

    /// Number of currently cached packets for a given embedded subtitle stream (for diagnostics & tests).
    public func cachedSubtitlePacketCount(for index: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        return subtitleHistory[index]?.count ?? 0
    }

    /// Called exclusively on the demux `readLoop` thread so direct `ctx` inspection is safe and never lags behind dynamic PMT discovery.
    private func isEmbeddedSubtitleStreamOnReadLoop(_ index: Int) -> Bool {
        guard let ctx, index >= 0, index < Int(ctx.pointee.nb_streams) else { return false }
        return ctx.pointee.streams[index]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE
    }

    private func subtitlePacketTimestamp(_ packet: Packet, streamIndex: Int) -> Double {
        let p = packet.ptr.pointee
        let raw = p.pts != AV_NOPTS ? p.pts : p.dts
        guard raw != AV_NOPTS, let ctx else { return max(0, lastReadTime) }
        let start = ctx.pointee.start_time == AV_NOPTS ? 0 : Double(ctx.pointee.start_time) / Double(AV_TIME_BASE)
        return Double(raw) * av_q2d(stream(streamIndex).pointee.time_base) - start
    }

    private func recordSubtitleHistoryLocked(index: Int, packet: Packet) {
        let t = subtitlePacketTimestamp(packet, streamIndex: index)
        let rawDur = packet.ptr.pointee.duration
        let dur: Double
        if rawDur > 0, let ctx, index >= 0, index < Int(ctx.pointee.nb_streams) {
            dur = max(0, Double(rawDur) * av_q2d(stream(index).pointee.time_base))
        } else {
            dur = 0
        }
        let endTime = t + dur
        var list = subtitleHistory[index] ?? []
        list.append((time: t, endTime: endTime, packet: packet))
        subtitleHistoryBytes += packet.size
        let cutoff = max(t, lastReadTime) - maxSubtitleHistoryWindow
        while list.count > 1, let first = list.first, first.endTime < cutoff {
            subtitleHistoryBytes -= first.packet.size
            list.removeFirst()
        }
        subtitleHistory[index] = list
        while subtitleHistoryBytes > maxSubtitleHistoryBytes {
            var oldestStream: Int?
            var oldestEndTime = Double.greatestFiniteMagnitude
            for (sid, entries) in subtitleHistory where !entries.isEmpty {
                if entries[0].endTime < oldestEndTime {
                    oldestEndTime = entries[0].endTime
                    oldestStream = sid
                }
            }
            guard let sid = oldestStream, var entries = subtitleHistory[sid], !entries.isEmpty else { break }
            let removed = entries.removeFirst()
            subtitleHistoryBytes -= removed.packet.size
            if entries.isEmpty { subtitleHistory.removeValue(forKey: sid) }
            else { subtitleHistory[sid] = entries }
        }
    }

    public func removeQueue(for index: Int) {
        lock.lock()
        let removedPrimary = queues.removeValue(forKey: index)
        let removedSubs = subtitleQueues.removeValue(forKey: index) ?? []
        lock.unlock()
        removedPrimary?.abort()
        removedSubs.forEach { $0.abort() }
    }

    public func start() {
        // discard all streams that have no queue
        let t = Thread { [weak self] in self?.readLoop() }
        t.name = "fusecore.demux"; t.qualityOfService = .userInitiated
        thread = t; t.start()
    }

    public func stop() {
        lock.lock()
        let alreadyStopped = stopFlag
        stopFlag = true; interruptFlag = true; lock.broadcast(); lock.unlock()
        if !alreadyStopped {
            input?.close()
            directInput?.close()
            nestedInput?.cancel()
        }
        lock.lock()
        let activeQueues = Array(queues.values) + subtitleQueues.values.flatMap { $0 }
        subtitleQueues.removeAll()
        lock.unlock()
        activeQueues.forEach { $0.abort() }
        while let t = thread, t.isExecuting { usleep(1000) }
        thread = nil
    }

    public func seek(to seconds: Double, precise: Bool = true) {
        lock.lock(); pendingSeek = (seconds, precise); storedEOF = false; lock.broadcast(); lock.unlock()
    }

    public var totalBytesRead: Int64 {
        lock.lock(); defer { lock.unlock() }
        return bytesRead
    }

    public struct StreamBufferStats: Sendable {
        public var videoBufferedSeconds: Double = 0
        public var audioBufferedSeconds: Double = 0
        public var videoQueueBytes: Int = 0
        public var audioQueueBytes: Int = 0
        public var videoDequeuedBytes: Int64 = 0
        public var audioDequeuedBytes: Int64 = 0
        public init() {}
    }

    public func streamBufferStats(videoIndex: Int?, audioIndex: Int?) -> StreamBufferStats {
        lock.lock()
        let vq = videoIndex.flatMap { queues[$0] }
        let aq = audioIndex.flatMap { queues[$0] }
        lock.unlock()
        var out = StreamBufferStats()
        if let vq {
            out.videoBufferedSeconds = vq.estimatedBufferedSeconds
            out.videoQueueBytes = vq.bytes
            out.videoDequeuedBytes = vq.dequeuedBytes
        }
        if let aq {
            out.audioBufferedSeconds = aq.estimatedBufferedSeconds
            out.audioQueueBytes = aq.bytes
            out.audioDequeuedBytes = aq.dequeuedBytes
        }
        return out
    }

    public var bufferedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return avBufferedSecondsLocked(useMin: false)
    }

    /// Minimum buffered duration across active audio/video packet queues (or max if EOF reached),
    /// using PTS/DTS span fallback so tracks with `AVPacket.duration == 0` never falsely read as 0s.
    public var minAVBufferedSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return avBufferedSecondsLocked(useMin: true)
    }

    private func avBufferedSecondsLocked(useMin: Bool) -> Double {
        let streams = info?.streams ?? []
        let avQueues = queues.compactMap { (idx, q) -> PacketQueue? in
            guard streams.indices.contains(idx) else { return nil }
            let t = streams[idx].type
            return (t == .video || t == .audio) ? q : nil
        }
        guard !avQueues.isEmpty else { return queues.values.map(\.estimatedBufferedSeconds).max() ?? 0 }
        let durations = avQueues.map { (count: $0.count, seconds: $0.estimatedBufferedSeconds) }
        if storedEOF || !useMin {
            return durations.map(\.seconds).max() ?? 0
        }
        // Only let a queue pull the minimum down to 0 if it is genuinely empty; non-empty queues
        // whose single/untagged packets lack duration/span shouldn't trap playback in buffering forever.
        let measurable = durations.compactMap { entry -> Double? in
            if entry.count == 0 { return 0 }
            return entry.seconds > 0 ? entry.seconds : nil
        }
        return measurable.min() ?? (durations.map(\.seconds).max() ?? 0)
    }

    private func isFull() -> Bool {
        let bytes = queues.values.reduce(0) { $0 + $1.bytes }
            + subtitleQueues.values.reduce(0) { acc, list in acc + list.reduce(0) { $0 + $1.bytes } }
        if bytes > maxBufferBytes { return true }
        // full when every audio/video queue has enough buffered (subtitle queues are sparse)
        let streams = info.streams
        let av = queues.filter {
            guard streams.indices.contains($0.key) else { return false }
            let t = streams[$0.key].type
            return t == .video || t == .audio
        }.map(\.value)
        return !av.isEmpty && av.allSatisfy { $0.bufferedSeconds >= maxBufferSeconds || $0.count > 120_000 }
    }

    private func readLoop() {
        let pkt = av_packet_alloc()!
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        while true {
            lock.lock()
            while !stopFlag && pendingSeek == nil && (storedEOF || isFull()) { lock.wait(until: Date().addingTimeInterval(0.05)) }
            if stopFlag { lock.unlock(); return }
            let seekReq = pendingSeek; pendingSeek = nil
            let qs = queues
            let activeSubIndices = Set(subtitleQueues.keys)
            lock.unlock()

            refreshInfoIfNeeded()
            for i in 0..<Int(ctx!.pointee.nb_streams) {
                let keep = qs[i] != nil || activeSubIndices.contains(i) || isEmbeddedSubtitleStreamOnReadLoop(i)
                stream(i).pointee.discard = keep ? AVDISCARD_DEFAULT : AVDISCARD_ALL
            }

            if let s = seekReq {
                lastReadTime = -1; resyncStep = 0.5; lastPacketPosition = -1
                lock.lock()
                subtitleHistory.removeAll(keepingCapacity: true)
                subtitleHistoryBytes = 0
                lock.unlock()
                let (pending, captionPreroll) = performSeek(to: s.target, queues: qs, activeSubtitleIndices: activeSubIndices, packet: pkt)
                refreshInfoIfNeeded()
                lock.lock()
                let currentQueues = queues
                let currentSubQueues = subtitleQueues.values.flatMap { $0 }
                lock.unlock()
                currentQueues.values.forEach { $0.flush() }
                currentSubQueues.forEach { $0.flush() }
                if !captionPreroll.isEmpty {
                    let streams = info.streams
                    if let videoIndex = currentQueues.keys.first(where: { streams.indices.contains($0) && streams[$0].type == .video }),
                       let videoSerial = currentQueues[videoIndex]?.serial {
                        onSeekCaptionPreroll?(captionPreroll, videoSerial)
                    }
                }
                for (index, packet) in pending {
                    let isSub = isEmbeddedSubtitleStreamOnReadLoop(index)
                    lock.lock()
                    let liveQueue = queues[index]
                    let liveSubQueues = subtitleQueues[index] ?? []
                    let hasConsumers = liveQueue != nil || !liveSubQueues.isEmpty
                    if isSub {
                        recordSubtitleHistoryLocked(index: index, packet: hasConsumers ? packet.clone() : packet)
                    }
                    if let liveQueue {
                        liveQueue.put(liveSubQueues.isEmpty ? packet : packet.clone())
                    }
                    for (subIdx, sq) in liveSubQueues.enumerated() {
                        sq.put(subIdx == liveSubQueues.count - 1 ? packet : packet.clone())
                    }
                    lock.unlock()
                }
                onSeekCompleted?(s.target)
                continue
            }

            let r = readTimelinePacket(pkt)
            if r < 0 {
                if let error = input?.lastError ?? directInput?.lastError { failure = error; return }
                if resyncAfterCorruption() { continue }
                if r == FFError.eof || avio_feof(ctx!.pointee.pb) != 0 {
                    lock.lock()
                    storedEOF = true
                    let liveQueues = Array(queues.values) + subtitleQueues.values.flatMap { $0 }
                    lock.unlock()
                    liveQueues.forEach { $0.putEOF() }
                } else if interruptFlag { return } else {
                    failure = input?.lastError ?? directInput?.lastError ?? FFError(code: r, context: "read input")
                    return
                }
                continue
            }
            refreshInfoIfNeeded()
            noteReadPosition(pkt)
            let streamIdx = Int(pkt.pointee.stream_index)
            let isSub = isEmbeddedSubtitleStreamOnReadLoop(streamIdx)
            lock.lock()
            bytesRead += Int64(pkt.pointee.size)
            let liveQueue = queues[streamIdx]
            let liveSubQueues = subtitleQueues[streamIdx] ?? []
            if liveQueue != nil || !liveSubQueues.isEmpty || isSub {
                let packet = Packet(moving: pkt)
                let hasConsumers = liveQueue != nil || !liveSubQueues.isEmpty
                if isSub {
                    recordSubtitleHistoryLocked(index: streamIdx, packet: hasConsumers ? packet.clone() : packet)
                }
                if let liveQueue {
                    liveQueue.put(liveSubQueues.isEmpty ? packet : packet.clone())
                }
                for (subIdx, sq) in liveSubQueues.enumerated() {
                    sq.put(subIdx == liveSubQueues.count - 1 ? packet : packet.clone())
                }
            } else {
                av_packet_unref(pkt)
            }
            lock.unlock()
        }
    }

    // MARK: - Corruption recovery

    /// Apply clip offsets before downstream decoders and the seek pre-roll inspect timestamps.
    func readTimelinePacket(_ packet: UnsafeMutablePointer<AVPacket>) -> Int32 {
        let result = av_read_frame(ctx, packet)
        guard result >= 0, let blurayTimeline, let ctx else { return result }
        let index = packet.pointee.stream_index
        guard index >= 0, index < ctx.pointee.nb_streams else { return result }
        let position: Int64
        if packet.pointee.pos >= 0 {
            position = packet.pointee.pos
            branchPositionByStream[index] = position
        } else if let last = branchPositionByStream[index] {
            position = last
        } else {
            return result
        }
        let clock90k = AVRational(num: 1, den: 90_000)
        let avClock = AVRational(num: 1, den: AV_TIME_BASE)
        let timeBase = stream(Int(index)).pointee.time_base
        guard timeBase.num > 0, timeBase.den > 0 else { return result }
        let start = ctx.pointee.start_time == AV_NOPTS ? 0 : av_rescale_q(ctx.pointee.start_time, avClock, timeBase)
        func normalize(_ raw: Int64) -> Int64 {
            guard raw != AV_NOPTS,
                  let normalized = blurayTimeline.titleTimestamp90k(av_rescale_q(raw, timeBase, clock90k), at: position) else { return raw }
            let (absolute, overflow) = av_rescale_q(normalized, clock90k, timeBase).addingReportingOverflow(start)
            return overflow ? raw : absolute
        }
        packet.pointee.pts = normalize(packet.pointee.pts)
        packet.pointee.dts = normalize(packet.pointee.dts)
        return result
    }

    /// libavformat's timestamp index follows the unstitched PTS. Let libbluray choose the
    /// title-relative access point and reseek FFmpeg's parser by byte offset.
    private func seekBluray(at time: Double) -> Bool? {
        guard blurayTimeline != nil else { return nil }
        branchPositionByStream.removeAll(keepingCapacity: true)
        guard let offset = bluraySource?.byteOffset(at: time), let ctx else { return false }
        return av_seek_frame(ctx, -1, offset, AVSEEK_FLAG_BYTE) >= 0
    }

    /// Latest audio/video timestamp read (seconds on the media timeline) and resync bookkeeping.
    private var lastReadTime: Double = -1
    private var resyncAttempts = 0
    private var resyncStep = 0.5
    private var lastPacketPosition: Int64 = -1

    private func refreshInfoIfNeeded() {
        guard let ctx else { return }
        let currentCount = Int(ctx.pointee.nb_streams)
        let currentInfo = info!
        guard currentCount != currentInfo.streams.count else { return }
        let existingChapters = currentInfo.chapters
        var updated = Demuxer.buildInfo(ctx, url: url)
        if let blurayTimeline { updated.duration = blurayTimeline.duration }
        if updated.chapters.isEmpty && !existingChapters.isEmpty {
            updated.chapters = existingChapters
        }
        info = updated
        captureStreamMetadata(from: ctx, mediaInfo: updated)
    }

    private func noteReadPosition(_ pkt: UnsafeMutablePointer<AVPacket>) {
        let index = Int(pkt.pointee.stream_index)
        guard index >= 0 else { return }
        if index >= info.streams.count {
            refreshInfoIfNeeded()
        }
        guard index < info.streams.count, let ctx, index < Int(ctx.pointee.nb_streams) else { return }
        let type = info.streams[index].type
        guard type == .video || type == .audio else { return }
        let raw = pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts
        guard raw != AV_NOPTS else { return }
        let start = ctx.pointee.start_time == AV_NOPTS ? 0 : Double(ctx.pointee.start_time) / Double(AV_TIME_BASE)
        let time = Double(raw) * av_q2d(stream(index).pointee.time_base) - start
        if time > lastReadTime { lastReadTime = time; resyncStep = 0.5 }
        if pkt.pointee.pos > lastPacketPosition { lastPacketPosition = pkt.pointee.pos }
    }

    /// A damaged region can make a demuxer give up long before the real end (e.g. a corrupt Matroska element
    /// claiming a huge size). When the read position is still well inside the file and the timeline is not finished,
    /// jump forward past the damage by timestamp (using the container index) and keep going — what mature players do —
    /// instead of ending playback. A file that is merely truncated (read position at its end) still ends normally.
    private func resyncAfterCorruption() -> Bool {
        guard let pb = ctx?.pointee.pb, resyncAttempts < 20, info.duration > 0, lastReadTime >= 0 else { return false }
        // The demuxer may already have skipped its read position to the end while chasing a bogus element size,
        // so judge by where the last good packet was.
        let size = avio_size(pb)
        let position = lastPacketPosition >= 0 ? lastPacketPosition : avio_tell(pb)
        guard size > 0, position >= 0, position < size - min(256 * 1024, size / 20), lastReadTime < info.duration - 1 else { return false }
        resyncAttempts += 1
        let target = lastReadTime + resyncStep
        resyncStep = min(resyncStep * 2, 30)
        guard target < info.duration - 0.5 else { return false }
        if let sought = seekBluray(at: target) { return sought }
        let start = ctx!.pointee.start_time == AV_NOPTS ? 0 : ctx!.pointee.start_time
        let ts = Int64(target * Double(AV_TIME_BASE)) + start
        // Forward seek: land on the first keyframe at or after the damage.
        if avformat_seek_file(ctx, -1, ts, ts, Int64.max, 0) < 0 { return av_seek_frame(ctx, -1, ts, 0) >= 0 }
        NSLog("FuseCore: input damaged near %.2fs, resumed reading at ≥%.2fs (attempt %d)", lastReadTime, target, resyncAttempts)
        return true
    }

    /// Seeks so that decoding starts at a video keyframe at or before `target`.
    /// Indexed containers do this directly. Formats without an index (TS/PS/raw streams) land on arbitrary packets,
    /// often after the target or on a non-keyframe; there we probe for the first video keyframe and, if it is past the
    /// target, back off further (preroll grows ×3) until it is not, finally falling back to the start of the file.
    /// With a subtitle stream active, packets from up to 5 s earlier are scanned (not decoded) so a cue that began
    /// before the keyframe still shows. Returns packets already read so nothing is lost.
    private func performSeek(to target: Double, queues qs: [Int: PacketQueue], activeSubtitleIndices: Set<Int>, packet pkt: UnsafeMutablePointer<AVPacket>) -> (pending: [(Int, Packet)], captionPreroll: [(time: Double, data: Data)]) {
        let startTime = ctx!.pointee.start_time == AV_NOPTS ? 0 : ctx!.pointee.start_time
        let startSeconds = Double(startTime) / Double(AV_TIME_BASE)
        func seconds(_ value: Int64, _ index: Int) -> Double? {
            guard value != AV_NOPTS else { return nil }
            let tb = stream(index).pointee.time_base
            return Double(value) * Double(tb.num) / Double(tb.den) - startSeconds
        }
        // 50 ms margin: the container rescales `ts` into its own time base with round-to-nearest, which can otherwise
        // land one frame late on intra-only streams (e.g. MJPEG AVI at 25 fps).
        func seek(_ value: Double) {
            if seekBluray(at: value) == true { return }
            let ts = Int64(max(0, value) * Double(AV_TIME_BASE)) + startTime
            if avformat_seek_file(ctx, -1, Int64.min, ts, ts, 0) < 0 { av_seek_frame(ctx, -1, ts, AVSEEK_FLAG_BACKWARD) }
        }
        let streams = info.streams
        let video = qs.keys.first { streams.indices.contains($0) && streams[$0].type == .video }
        let subtitles = Set(qs.keys.filter { streams.indices.contains($0) && streams[$0].type == .subtitle }).union(activeSubtitleIndices)
        guard let video else { seek(target - 0.05); return ([], []) }

        /// Reads until the first video packet (keyframe only when `requireKey`); earlier non-video packets are kept.
        var landedKeyPTS = AV_NOPTS
        func readToVideo(requireKey: Bool) -> (pending: [(Int, Packet)], pts: Double?, dts: Int64?, found: Bool) {
            var pending: [(Int, Packet)] = []
            var reads = 0
            while reads < 4_000, !stopFlag {
                guard readTimelinePacket(pkt) >= 0 else { break }
                reads += 1
                let index = Int(pkt.pointee.stream_index)
                guard qs[index] != nil || activeSubtitleIndices.contains(index) || isEmbeddedSubtitleStreamOnReadLoop(index) else {
                    av_packet_unref(pkt); continue
                }
                if index == video {
                    if requireKey, pkt.pointee.flags & AV_PKT_FLAG_KEY == 0 { av_packet_unref(pkt); continue }  // undecodable lead-in
                    let pts = seconds(pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts, index)
                    let dts = pkt.pointee.dts != AV_NOPTS ? pkt.pointee.dts : pkt.pointee.pts
                    landedKeyPTS = pkt.pointee.pts
                    pending.append((index, Packet(moving: pkt)))
                    return (pending, pts, dts, true)
                }
                pending.append((index, Packet(moving: pkt)))
            }
            return (pending, nil, nil, false)
        }

        var landed: (pending: [(Int, Packet)], pts: Double?, dts: Int64?, found: Bool)
        if needsSeekPreroll {
            var preroll = 1.5
            var atFileStart = false
            landed = ([], nil, nil, false)
            for _ in 0..<7 {
                if atFileStart {
                    if seekBluray(at: 0) != true { avformat_seek_file(ctx, -1, Int64.min, 0, 0, AVSEEK_FLAG_BYTE) }
                } else { seek(target - preroll) }
                landed = readToVideo(requireKey: true)
                // No flagged keyframe nearby (e.g. broadcast H.264 with recovery-point I-frames only): plain seek.
                guard let key = landed.pts else { seek(target - 1.5); return ([], []) }
                // Accept when the keyframe is not after the target, or nothing earlier can exist.
                if key <= target + 0.001 || atFileStart { break }
                if target - preroll <= 0 { atFileStart = true } else { preroll = preroll * 3 + 2 }
            }
        } else {
            seek(target - 0.05)
            if subtitles.isEmpty && !captionPrerollEnabled { return ([], []) }
            landed = readToVideo(requireKey: false)
        }
        // On remote HTTP/cloud streams (CachingInput / NestedHTTPInput), seeking back 5 s and linearly
        // scanning up to the keyframe can force downloading 100-250 MB of discarded 4K remux video on every
        // seek when keyframes/MKV Cues are sparse. Match Infuse: start immediately from the landed keyframe.
        let isRemoteStream = (input != nil || nestedInput != nil)
        guard !isRemoteStream, (!subtitles.isEmpty || captionPrerollEnabled), let keyPTS = landed.pts, let keyDTS = landed.dts, keyPTS > 0.05 else {
            return (landed.pending, [])
        }

        // Subtitle & closed-caption preroll: rescan from (keyframe − 5 s) up to the keyframe, keeping subtitle packets
        // still on screen at `target` and extracting A/53 CEA-608/708 triplets without decoding preroll video pixels.
        let vpar = stream(video).pointee.codecpar.pointee
        let videoCodec = vpar.codec_id
        let isHEVC = videoCodec == AV_CODEC_ID_HEVC
        let isH26x = videoCodec == AV_CODEC_ID_H264 || isHEVC
        let extradata = (vpar.extradata != nil && vpar.extradata_size > 0)
            ? Data(bytes: vpar.extradata!, count: Int(vpar.extradata_size))
            : Data()
        let (isAnnexB, nalLengthSize) = CompressedVideoFormat.nalUnitLengthSize(codec: videoCodec, configuration: extradata)
        seek(min(keyPTS, target) - 5)
        var out: [(Int, Packet)] = []
        var captionPreroll: [(time: Double, data: Data)] = []
        var reads = 0
        while reads < 20_000, !stopFlag {
            guard readTimelinePacket(pkt) >= 0 else { break }
            reads += 1
            let index = Int(pkt.pointee.stream_index)
            let isEmbeddedSub = isEmbeddedSubtitleStreamOnReadLoop(index)
            guard qs[index] != nil || activeSubtitleIndices.contains(index) || isEmbeddedSub else { av_packet_unref(pkt); continue }
            if index == video {
                let pts = pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts
                let reached = landedKeyPTS != AV_NOPTS ? (pts != AV_NOPTS && pts >= landedKeyPTS && (pkt.pointee.flags & AV_PKT_FLAG_KEY != 0 || pts == landedKeyPTS))
                                                       : (pkt.pointee.dts != AV_NOPTS && pkt.pointee.dts >= keyDTS)
                if reached {
                    out.append((index, Packet(moving: pkt)))
                    captionPreroll.sort { $0.time < $1.time }
                    return (out, captionPreroll)   // back at the keyframe: normal reading continues from here
                }
                if captionPrerollEnabled, let pktTime = seconds(pts, index) {
                    var ccSize: Int = 0
                    if let rawSide = av_packet_get_side_data(pkt, AV_PKT_DATA_A53_CC, &ccSize), (3...192).contains(ccSize) {
                        captionPreroll.append((pktTime, Data(bytes: rawSide, count: ccSize)))
                    } else if isH26x, pkt.pointee.size > 0, let rawData = pkt.pointee.data,
                              let units = try? VideoBitstream.nalUnits(Data(bytes: rawData, count: Int(pkt.pointee.size)), lengthSize: nalLengthSize, annexB: isAnnexB),
                              let triplets = CaptionUserData.triplets(in: units, hevc: isHEVC) {
                        captionPreroll.append((pktTime, triplets))
                    }
                }
                av_packet_unref(pkt); continue
            }
            if isEmbeddedSub {
                let start = seconds(pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts, index) ?? target
                let length = pkt.pointee.duration > 0 ? Double(pkt.pointee.duration) * av_q2d(stream(index).pointee.time_base) : 10
                if start + length >= target - 0.001 { out.append((index, Packet(moving: pkt))) } else { av_packet_unref(pkt) }
                continue
            }
            let time = seconds(pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts, index) ?? keyPTS
            if time >= keyPTS - 0.2 { out.append((index, Packet(moving: pkt))) } else { av_packet_unref(pkt) }
        }
        // Could not get back to the keyframe (read limit / EOF): fall back to the plain landing.
        seek(target - 0.05)
        return ([], [])
    }

    // MARK: - Info

    static func buildInfo(_ fmt: UnsafeMutablePointer<AVFormatContext>, url: String) -> MediaInfo {
        func meta(_ d: OpaquePointer?, _ key: String) -> String? {
            guard let e = av_dict_get(d, key, nil, 0) else { return nil }
            return String(cString: e.pointee.value)
        }
        var streams: [StreamInfo] = []
        for i in 0..<Int(fmt.pointee.nb_streams) {
            let st = fmt.pointee.streams[i]!
            let par = st.pointee.codecpar!.pointee
            let type: MediaType
            switch par.codec_type {
            case AVMEDIA_TYPE_VIDEO: type = .video
            case AVMEDIA_TYPE_AUDIO: type = .audio
            case AVMEDIA_TYPE_SUBTITLE: type = .subtitle
            case AVMEDIA_TYPE_ATTACHMENT: type = .attachment
            case AVMEDIA_TYPE_DATA: type = .data
            default: type = .unknown
            }
            let desc = avcodec_descriptor_get(par.codec_id)
            var s = StreamInfo(
                index: i, type: type,
                codec: desc.map { String(cString: $0.pointee.name) } ?? "unknown",
                codecLongName: desc.flatMap { $0.pointee.long_name.map { String(cString: $0) } } ?? "",
                profile: avcodec_profile_name(par.codec_id, par.profile).map { String(cString: $0) },
                language: meta(st.pointee.metadata, "language"),
                title: meta(st.pointee.metadata, "title"),
                isDefault: st.pointee.disposition & AV_DISPOSITION_DEFAULT != 0,
                isForced: st.pointee.disposition & AV_DISPOSITION_FORCED != 0,
                bitRate: par.bit_rate)
            if type == .video {
                s.width = Int(par.width); s.height = Int(par.height)
                let fr = st.pointee.avg_frame_rate.num != 0 ? st.pointee.avg_frame_rate : st.pointee.r_frame_rate
                s.frameRate = st.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 ? 0 : fr.double
                s.isInterlaced = par.field_order != AV_FIELD_PROGRESSIVE && par.field_order != AV_FIELD_UNKNOWN
                if par.sample_aspect_ratio.num > 0 { s.sampleAspect = par.sample_aspect_ratio.double }
                if let pd = av_pix_fmt_desc_get(AVPixelFormat(par.format)) {
                    s.pixelFormat = String(cString: pd.pointee.name)
                    s.color.bitDepth = Int(pd.pointee.comp.0.depth)
                }
                s.color = ColorInfo.from(par: st.pointee.codecpar!, bitDepth: s.color.bitDepth)
                if let sd = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX) {
                    s.rotation = sd.pointee.data.withMemoryRebound(to: Int32.self, capacity: 9) { av_display_rotation_get($0) }
                    if s.rotation.isNaN { s.rotation = 0 }
                }
                let stereoSD = av_packet_side_data_get(par.coded_side_data, par.nb_coded_side_data, AV_PKT_DATA_STEREO3D)
                let stereoBuf = stereoSD.flatMap { sd in
                    sd.pointee.data.map { UnsafeRawBufferPointer(start: UnsafeRawPointer($0), count: Int(sd.pointee.size)) }
                }
                s.stereo3D = Stereo3DMode.detect(sideDataBytes: stereoBuf, filename: url)
                s.stereo3DPacking = Stereo3DMode.detectPacking(filename: url)
            } else if type == .audio {
                s.sampleRate = Int(par.sample_rate)
                s.channels = Int(par.ch_layout.nb_channels)
                var buf = [CChar](repeating: 0, count: 64)
                var layout = par.ch_layout
                if av_channel_layout_describe(&layout, &buf, 64) > 0 { s.channelLayout = String(cString: buf) }
            } else if type == .attachment {
                s.filename = meta(st.pointee.metadata, "filename")
                s.mimeType = meta(st.pointee.metadata, "mimetype")
            }
            streams.append(s)
        }
        var chapters: [Chapter] = []
        for i in 0..<Int(fmt.pointee.nb_chapters) {
            let c = fmt.pointee.chapters[i]!.pointee
            chapters.append(Chapter(id: i, start: Double(c.start) * c.time_base.double,
                                    end: Double(c.end) * c.time_base.double,
                                    title: meta(c.metadata, "title") ?? "Chapter \(i + 1)"))
        }
        let iformat = fmt.pointee.iformat!.pointee
        return MediaInfo(
            url: url,
            formatName: String(cString: iformat.name),
            formatLongName: iformat.long_name.map { String(cString: $0) } ?? "",
            duration: fmt.pointee.duration == AV_NOPTS ? 0 : Double(fmt.pointee.duration) / Double(AV_TIME_BASE),
            bitRate: fmt.pointee.bit_rate,
            title: meta(fmt.pointee.metadata, "title"),
            streams: streams, chapters: chapters)
    }
}

extension ChromaLocation {
    static func from(_ loc: AVChromaLocation) -> ChromaLocation {
        switch loc {
        case AVCHROMA_LOC_LEFT: return .left
        case AVCHROMA_LOC_CENTER: return .center
        case AVCHROMA_LOC_TOPLEFT: return .topleft
        case AVCHROMA_LOC_TOP: return .top
        case AVCHROMA_LOC_BOTTOMLEFT: return .bottomleft
        case AVCHROMA_LOC_BOTTOM: return .bottom
        default: return .unspecified
        }
    }
}

extension ColorInfo {
    static func from(par p: UnsafeMutablePointer<AVCodecParameters>, bitDepth: Int) -> ColorInfo {
        let par = p.pointee
        var c = ColorInfo()
        c.bitDepth = bitDepth
        c.rangeExplicit = (par.color_range == AVCOL_RANGE_JPEG || par.color_range == AVCOL_RANGE_MPEG)
        c.fullRange = par.color_range == AVCOL_RANGE_JPEG
        c.chromaLocation = ChromaLocation.from(par.chroma_location)
        switch par.color_primaries {
        case AVCOL_PRI_BT2020: c.primaries = .bt2020; c.primariesExplicit = true
        case AVCOL_PRI_BT709: c.primaries = .bt709; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M: c.primaries = .bt601; c.primariesExplicit = true
        case AVCOL_PRI_BT470BG: c.primaries = .bt601PAL; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE432: c.primaries = .p3; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE431: c.primaries = .dciP3; c.primariesExplicit = true
        default: c.primaries = .unknown; c.primariesExplicit = false
        }
        switch par.color_trc {
        case AVCOL_TRC_SMPTE2084: c.transfer = .pq
        case AVCOL_TRC_ARIB_STD_B67: c.transfer = .hlg
        case AVCOL_TRC_LINEAR: c.transfer = .linear
        case AVCOL_TRC_SMPTE428: c.transfer = .smpte428
        default: c.transfer = .sdr
        }
        switch par.color_space {
        case AVCOL_SPC_BT2020_NCL: c.matrix = .bt2020nc
        case AVCOL_SPC_BT2020_CL: c.matrix = .bt2020c
        case AVCOL_SPC_BT709: c.matrix = .bt709
        case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: c.matrix = .bt601
        case AVCOL_SPC_SMPTE240M: c.matrix = .smpte240m
        case AVCOL_SPC_RGB: c.matrix = .rgb
        default: c.matrix = .unknown
        }
        if c.matrix == .rgb && !c.rangeExplicit { c.fullRange = true }
        let sd = par.coded_side_data, n = par.nb_coded_side_data
        if let m = av_packet_side_data_get(sd, n, AV_PKT_DATA_MASTERING_DISPLAY_METADATA) {
            let md = UnsafeRawPointer(m.pointee.data).assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
            if md.has_luminance != 0 {
                c.mastering = MasteringDisplay(minLuminance: md.min_luminance.double, maxLuminance: md.max_luminance.double)
            }
        }
        if let l = av_packet_side_data_get(sd, n, AV_PKT_DATA_CONTENT_LIGHT_LEVEL) {
            let cl = UnsafeRawPointer(l.pointee.data).assumingMemoryBound(to: AVContentLightMetadata.self).pointee
            c.contentLight = ContentLightLevel(maxCLL: Double(cl.MaxCLL), maxFALL: Double(cl.MaxFALL))
        }
        if let d = av_packet_side_data_get(sd, n, AV_PKT_DATA_DOVI_CONF) {
            let dv = UnsafeRawPointer(d.pointee.data).assumingMemoryBound(to: AVDOVIDecoderConfigurationRecord.self).pointee
            c.dolbyVision = DolbyVisionConfig(profile: Int(dv.dv_profile), level: Int(dv.dv_level),
                                              rpuPresent: dv.rpu_present_flag != 0, elPresent: dv.el_present_flag != 0,
                                              blPresent: dv.bl_present_flag != 0,
                                              blSignalCompatibilityID: Int(dv.dv_bl_signal_compatibility_id))
        }
        return c
    }
}

/// Direct uncached sequential AVIOContext bridge for stateful interactive disc streams.
final class DirectSequentialInput: @unchecked Sendable {
    private let source: ByteSource
    private let lock = NSLock()
    private var position: Int64 = 0
    private var stopped = false
    private(set) var lastError: Error?
    private(set) var avio: UnsafeMutablePointer<AVIOContext>?

    init(source: ByteSource) {
        self.source = source
        let bufSize: Int32 = 64 * 1024
        let buf = av_malloc(Int(bufSize))!.assumingMemoryBound(to: UInt8.self)
        avio = avio_alloc_context(
            buf,
            bufSize,
            0,
            Unmanaged.passUnretained(self).toOpaque(),
            { opaque, buf, size in
                Unmanaged<DirectSequentialInput>.fromOpaque(opaque!).takeUnretainedValue().avRead(buf!, Int(size))
            },
            nil,
            { opaque, offset, whence in
                Unmanaged<DirectSequentialInput>.fromOpaque(opaque!).takeUnretainedValue().avSeek(offset, whence)
            }
        )
        avio?.pointee.seekable = 0
    }

    deinit {
        close()
        if avio != nil {
            av_freep(&avio!.pointee.buffer)
            avio_context_free(&avio)
        }
    }

    func close() {
        lock.lock()
        stopped = true
        lock.unlock()
        source.cancel()
    }

    func interruptForProbeTimeout() {
        source.cancel()
    }

    func clearError() {
        lock.lock()
        lastError = nil
        lock.unlock()
    }

    func reset() {
        lock.lock()
        position = 0
        stopped = false
        lastError = nil
        lock.unlock()
        if let avio {
            avio_flush(avio)
        }
    }

    private func avRead(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int) -> Int32 {
        guard size > 0 else { return 0 }
        lock.lock()
        if stopped {
            lock.unlock()
            return ff_averror(ECANCELED)
        }
        let pos = position
        lock.unlock()

        do {
            let data = try source.read(at: pos, count: size)
            if data.isEmpty {
                return ff_averror_eof()
            }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                buffer.update(from: base.assumingMemoryBound(to: UInt8.self), count: data.count)
            }
            lock.lock()
            position = pos + Int64(data.count)
            lock.unlock()
            return Int32(data.count)
        } catch HTTPSourceError.cancelled {
            return ff_averror(ECANCELED)
        } catch let err as FFError where err.code == ff_averror(ECANCELED) {
            return ff_averror(ECANCELED)
        } catch {
            lock.lock()
            lastError = error
            lock.unlock()
            return ff_averror(EIO)
        }
    }

    private func avSeek(_ offset: Int64, _ whence: Int32) -> Int64 {
        if whence & AVSEEK_SIZE != 0 {
            return source.size ?? -1
        }
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return -1 }
        return -1
    }
}
