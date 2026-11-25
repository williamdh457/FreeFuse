import CFFmpeg
import CommonCrypto
import CryptoKit
import Foundation

/// FFmpeg opens HLS playlists, keys and segments through this controlled HTTP bridge. Credentials never
/// enter FFmpeg's HTTP redirect handling, cross-origin requests strip sensitive auth headers and block
/// HTTPS->HTTP downgrades, and media segments use a bounded LRU cache.
final class NestedHTTPInput: @unchecked Sendable {
    private let root: URL
    private let headers: [String: String]
    private let credential: URLCredential?
    private let cancellation: CancellationToken
    private let configuration: URLSessionConfiguration?
    let allowCrossOrigin: Bool
    private let recoveryPolicy: HTTPRecoveryPolicy
    private let segmentCache: HLSSegmentCache

    private let lock = NSLock()
    private var resources: [UInt: Resource] = [:]
    private var residentBytes = 0
    private var pendingResources = 0
    private var reservedBytes = 0
    private var activeCancelHooks: [UUID: @Sendable () -> Void] = [:]
    private var inFlightFetches: [String: InFlightFetch] = [:]
    private var nonCacheableURLs: Set<String> = []

    var cacheMemoryBytes: Int64 { segmentCache.memoryBytes }
    var cacheEntryCount: Int { segmentCache.entryCount }
    var cacheDiskHits: Int64 { segmentCache.diskHits }

    init(
        url: URL,
        headers: [String: String],
        credential: URLCredential?,
        cancellation: CancellationToken,
        configuration: URLSessionConfiguration? = nil,
        allowCrossOrigin: Bool = false,
        streamingCache: StreamingCacheConfiguration = .memoryOnly,
        recoveryPolicy: HTTPRecoveryPolicy = HTTPRecoveryPolicy(maximumRetries: 4, requestTimeout: 20, initialBackoff: 0.2)
    ) {
        root = url
        self.headers = headers
        self.credential = credential
        self.configuration = configuration
        self.allowCrossOrigin = allowCrossOrigin
        self.recoveryPolicy = recoveryPolicy
        self.segmentCache = HLSSegmentCache(configuration: streamingCache)
        let owned = CancellationToken()
        self.cancellation = owned
        // Closing one demuxer must not cancel the whole playback session (HLS seeks replace demuxers).
        // Register exactly one observer on the outer token; per-request hooks live on `activeCancelHooks`.
        cancellation.onCancel { [weak self, weak owned] in
            owned?.cancel()
            self?.cancelActiveRequests()
        }
        if cancellation.isCancelled {
            owned.cancel()
        }
    }

    deinit {
        cancel()
        segmentCache.close()
        // Failed opens/cancelled manifests may leave child IOs that FFmpeg never returns to io_close2.
        // No open call can remain active once the owning demuxer has joined its worker.
        lock.lock()
        let pointers = resources.keys.compactMap { UnsafeMutablePointer<AVIOContext>(bitPattern: $0) }
        lock.unlock()
        pointers.forEach { close($0) }
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ u: URL) -> Int { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80) }
        return ["http", "https"].contains(b.scheme?.lowercased() ?? "") && b.user == nil && b.password == nil
            && a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }

    func isAllowedTarget(_ target: URL) -> Bool {
        guard target.user == nil, target.password == nil,
              let targetScheme = target.scheme?.lowercased(),
              ["http", "https"].contains(targetScheme) else {
            return false
        }
        if root.scheme?.lowercased() == "https", targetScheme != "https" {
            return false
        }
        if !allowCrossOrigin {
            return Self.sameOrigin(root, target)
        }
        return true
    }

    private func registerCancelHook(_ hook: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        lock.lock()
        let alreadyCancelled = cancellation.isCancelled
        if !alreadyCancelled {
            activeCancelHooks[id] = hook
        }
        lock.unlock()
        if alreadyCancelled {
            hook()
        }
        return id
    }

    private func unregisterCancelHook(_ id: UUID) {
        lock.lock()
        activeCancelHooks.removeValue(forKey: id)
        lock.unlock()
    }

    private func cancelActiveRequests() {
        lock.lock()
        let hooks = Array(activeCancelHooks.values)
        activeCancelHooks.removeAll()
        lock.unlock()
        hooks.forEach { $0() }
    }

    func open(
        _ url: String,
        output: UnsafeMutablePointer<UnsafeMutablePointer<AVIOContext>?>?,
        flags: Int32,
        options: OpaquePointer? = nil
    ) -> Int32 {
        output?.pointee = nil
        let isCrypto = url.lowercased().hasPrefix("crypto+")
        let rawTarget = isCrypto ? String(url.dropFirst("crypto+".count)) : url
        guard flags & AVIO_FLAG_WRITE == 0, let output, let target = URL(string: rawTarget),
              isAllowedTarget(target), !cancellation.isCancelled else {
            return ff_averror(EACCES)
        }
        let cryptoParams: (key: Data, iv: Data)?
        if isCrypto {
            guard let parsed = Self.parseCryptoOptions(options) else {
                return ff_averror(EACCES)
            }
            cryptoParams = parsed
        } else {
            cryptoParams = nil
        }

        let ext = target.pathExtension.lowercased()
        let isManifest = !isCrypto && (ext == "m3u8" || ext == "m3u")
        let limit = isManifest ? 4 << 20 : 64 << 20
        let budget = max(128 << 20, Int(segmentCache.memoryLimit) * 2)

        lock.lock()
        let isKnownKey = nonCacheableURLs.contains(target.absoluteString)
        guard resources.count + pendingResources < 16,
              residentBytes + reservedBytes <= budget - limit else {
            lock.unlock()
            return ff_averror(ENOMEM)
        }
        pendingResources += 1
        reservedBytes += limit
        lock.unlock()
        defer {
            lock.lock()
            pendingResources -= 1
            reservedBytes -= limit
            lock.unlock()
        }

        do {
            let cacheKey: String
            if let cryptoParams {
                var hasher = SHA256()
                hasher.update(data: cryptoParams.key)
                hasher.update(data: cryptoParams.iv)
                let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                cacheKey = "\(target.absoluteString)#crypto=\(digest)"
            } else {
                cacheKey = target.absoluteString
            }
            let allowCache = !isManifest && !isKnownKey
            let rawData: Data
            if allowCache, let cached = segmentCache.get(cacheKey) {
                rawData = cached
            } else {
                rawData = try fetchCoalesced(
                    url: target,
                    cacheKey: cacheKey,
                    isManifest: isManifest,
                    allowCache: allowCache,
                    cryptoParams: cryptoParams,
                    limit: limit
                )
            }
            let data: Data
            if let cryptoParams {
                data = try Self.decryptAES128CBC(ciphertext: rawData, key: cryptoParams.key, iv: cryptoParams.iv)
            } else {
                data = rawData
            }
            if cancellation.isCancelled { return ff_averror(ECANCELED) }

            let resource = Resource(data, cancellation: cancellation)
            lock.lock()
            guard !cancellation.isCancelled else { lock.unlock(); return ff_averror(ECANCELED) }
            let bufferSize: Int32 = 32768
            guard let buffer = av_malloc(Int(bufferSize))?.assumingMemoryBound(to: UInt8.self) else {
                lock.unlock()
                return ff_averror(ENOMEM)
            }
            guard let io = avio_alloc_context(buffer, bufferSize, 0, Unmanaged.passUnretained(resource).toOpaque(), { opaque, dest, count in
                guard let opaque, let dest, count > 0 else { return ff_averror(EINVAL) }
                return Unmanaged<Resource>.fromOpaque(opaque).takeUnretainedValue().read(dest, count)
            }, nil, { opaque, offset, whence in
                guard let opaque else { return -1 }
                return Unmanaged<Resource>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence)
            }) else {
                av_free(buffer)
                lock.unlock()
                return ff_averror(ENOMEM)
            }
            io.pointee.seekable = AVIO_SEEKABLE_NORMAL
            resources[UInt(bitPattern: io)] = resource
            residentBytes += data.count
            // Trim segment cache if active resident allocations + cache exceed total budget.
            let maxCache = max(0, Int64(budget) - Int64(residentBytes))
            lock.unlock()
            if segmentCache.memoryBytes > maxCache {
                segmentCache.trimMemory(to: maxCache)
            }
            output.pointee = io
            return 0
        } catch {
            return cancellation.isCancelled ? ff_averror(ECANCELED) : ff_averror(EIO)
        }
    }

    private func fetchCoalesced(
        url: URL,
        cacheKey: String,
        isManifest: Bool,
        allowCache: Bool,
        cryptoParams: (key: Data, iv: Data)?,
        limit: Int
    ) throws -> Data {
        if !isManifest {
            lock.lock()
            if let existing = inFlightFetches[cacheKey] {
                lock.unlock()
                return try existing.wait(cancellation: cancellation)
            }
            let fetch = InFlightFetch()
            inFlightFetches[cacheKey] = fetch
            lock.unlock()

            do {
                let (rawData, finalURL) = try performFetch(url: url, limit: limit)
                if let cryptoParams {
                    // Validate ciphertext integrity before caching.
                    _ = try Self.decryptAES128CBC(ciphertext: rawData, key: cryptoParams.key, iv: cryptoParams.iv)
                }
                let isDetectedManifest = cryptoParams == nil && Self.isM3U8PlaylistData(rawData)
                let data: Data
                if isDetectedManifest {
                    data = processPlaylistData(rawData, requestURL: url, finalURL: finalURL)
                } else {
                    data = rawData
                    let markedNonCacheable = lock.withLock {
                        nonCacheableURLs.contains(url.absoluteString) || nonCacheableURLs.contains(finalURL.absoluteString)
                    }
                    if allowCache
                        && !markedNonCacheable
                        && HLSSegmentCache.isCacheable(url: url, data: rawData)
                        && HLSSegmentCache.isCacheable(url: finalURL, data: rawData) {
                        segmentCache.put(cacheKey, data: rawData)
                    }
                }
                lock.lock()
                inFlightFetches.removeValue(forKey: cacheKey)
                lock.unlock()
                fetch.complete(.success(data))
                return data
            } catch {
                lock.lock()
                inFlightFetches.removeValue(forKey: cacheKey)
                lock.unlock()
                fetch.complete(.failure(error))
                throw error
            }
        }
        let (manifestData, finalURL) = try performFetch(url: url, limit: limit)
        return processPlaylistData(manifestData, requestURL: url, finalURL: finalURL)
    }

    private func processPlaylistData(_ data: Data, requestURL: URL, finalURL: URL) -> Data {
        recordManifestKeyURIs(playlistData: data, baseURL: finalURL)
        guard let magicStart = Self.playlistMagicStartIndex(in: data) else {
            return data
        }
        let normalized = magicStart == data.startIndex ? data : Data(data[magicStart...])
        if finalURL != requestURL {
            return Self.rewriteManifestRelativeURIs(normalized, baseURL: finalURL)
        }
        return normalized
    }

    private static let manifestMagic = Data("#EXTM3U".utf8)
    private static let uriTagPrefixes = [
        "#EXT-X-KEY:",
        "#EXT-X-SESSION-KEY:",
        "#EXT-X-MAP:",
        "#EXT-X-MEDIA:",
        "#EXT-X-I-FRAME-STREAM-INF:",
        "#EXT-X-PART:",
        "#EXT-X-PRELOAD-HINT:",
        "#EXT-X-RENDITION-REPORT:",
        "#EXT-X-SESSION-DATA:",
    ]

    private static func playlistMagicStartIndex(in data: Data) -> Data.Index? {
        guard !data.isEmpty, data.count <= 16 << 20 else { return nil }
        var start = data.startIndex
        let end = data.index(start, offsetBy: min(data.count, 512))
        if data[start..<end].starts(with: [0xEF, 0xBB, 0xBF]) {
            start = data.index(start, offsetBy: 3)
        }
        while start < end {
            let byte = data[start]
            if byte == 0x20 || byte == 0x09 || byte == 0x0D || byte == 0x0A {
                start = data.index(after: start)
            } else {
                break
            }
        }
        return data[start..<end].starts(with: manifestMagic) ? start : nil
    }

    fileprivate static func isM3U8PlaylistData(_ data: Data) -> Bool {
        playlistMagicStartIndex(in: data) != nil
    }

    private static func uriAttributeValueRange(in line: String) -> Range<String.Index>? {
        var searchStart = line.startIndex
        while let uriRange = line.range(of: "URI=\"", range: searchStart..<line.endIndex) {
            let boundaryOK: Bool
            if uriRange.lowerBound == line.startIndex {
                boundaryOK = true
            } else {
                let prev = line[line.index(before: uriRange.lowerBound)]
                boundaryOK = prev == ":" || prev == "," || prev == " " || prev == "\t"
            }
            if boundaryOK {
                let valueStart = uriRange.upperBound
                if let endQuote = line[valueStart...].firstIndex(of: "\"") {
                    return valueStart..<endQuote
                }
                return nil
            }
            searchStart = uriRange.upperBound
        }
        return nil
    }

    private static func rewriteManifestRelativeURIs(_ data: Data, baseURL: URL) -> Data {
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        let rawLines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var rewrittenLines: [String] = []
        rewrittenLines.reserveCapacity(rawLines.count)
        var modified = false

        for rawSub in rawLines {
            let line = String(rawSub)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                rewrittenLines.append(line)
                continue
            }
            if trimmed.hasPrefix("#") {
                if uriTagPrefixes.contains(where: { trimmed.hasPrefix($0) }),
                   let valueRange = uriAttributeValueRange(in: line) {
                    let rawURI = String(line[valueRange])
                    if !rawURI.isEmpty,
                       URL(string: rawURI)?.scheme == nil,
                       let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL {
                        var updated = line
                        updated.replaceSubrange(valueRange, with: resolved.absoluteString)
                        rewrittenLines.append(updated)
                        modified = true
                        continue
                    }
                }
                rewrittenLines.append(line)
                continue
            }

            if URL(string: trimmed)?.scheme == nil,
               let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                rewrittenLines.append(resolved.absoluteString)
                modified = true
            } else {
                rewrittenLines.append(line)
            }
        }

        guard modified else { return data }
        return Data(rewrittenLines.joined(separator: "\n").utf8)
    }

    private func recordManifestKeyURIs(playlistData: Data, baseURL: URL) {
        var text = String(decoding: playlistData, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        var discovered: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("#EXT-X-KEY:") || line.hasPrefix("#EXT-X-SESSION-KEY:") else { continue }
            if let valueRange = Self.uriAttributeValueRange(in: line) {
                let rawURI = String(line[valueRange])
                if !rawURI.isEmpty, let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL {
                    discovered.append(resolved.absoluteString)
                }
            }
        }
        guard !discovered.isEmpty else { return }
        lock.lock()
        for uri in discovered { nonCacheableURLs.insert(uri) }
        lock.unlock()
    }

    private static func parseHex16(_ raw: String) -> Data? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.lowercased().hasPrefix("0x") {
            hex = String(hex.dropFirst(2))
        }
        guard hex.count == 32 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(16)
        var idx = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            bytes.append(byte)
            idx = next
        }
        return Data(bytes)
    }

    private static func parseCryptoOptions(_ options: OpaquePointer?) -> (key: Data, iv: Data)? {
        guard let options,
              let keyEntry = av_dict_get(options, "key", nil, 0),
              let keyPtr = keyEntry.pointee.value,
              let keyData = parseHex16(String(cString: keyPtr)) else {
            return nil
        }
        let ivData: Data
        if let ivEntry = av_dict_get(options, "iv", nil, 0), let ivPtr = ivEntry.pointee.value {
            guard let parsedIV = parseHex16(String(cString: ivPtr)) else { return nil }
            ivData = parsedIV
        } else {
            ivData = Data(repeating: 0, count: 16)
        }
        return (keyData, ivData)
    }

    private static func decryptAES128CBC(ciphertext: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128,
              !ciphertext.isEmpty, ciphertext.count % kCCBlockSizeAES128 == 0 else {
            throw HTTPSourceError.invalidRange
        }
        var out = Data(count: ciphertext.count + kCCBlockSizeAES128)
        var outLength = 0
        let outCapacity = out.count
        let status = out.withUnsafeMutableBytes { outBytes in
            ciphertext.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress, ciphertext.count,
                            outBytes.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw HTTPSourceError.invalidRange
        }
        out.removeSubrange(outLength..<out.count)
        return out
    }

    private func performFetch(url: URL, limit: Int) throws -> (data: Data, finalURL: URL) {
        let isSame = Self.sameOrigin(root, url)
        let reqHeaders = isSame ? headers : HTTPHeaderSanitizer.stripSensitiveHeaders(from: headers)
        let reqCredential = isSame ? credential : nil
        return try HTTPResourceReader.readInternal(
            url: url,
            headers: reqHeaders,
            cancellationToken: cancellation,
            limit: limit,
            credential: reqCredential,
            configuration: configuration,
            recoveryPolicy: recoveryPolicy,
            allowCrossOriginRedirects: allowCrossOrigin,
            cancelHookRegister: { [weak self] hook in
                self?.registerCancelHook(hook) ?? UUID()
            },
            cancelHookUnregister: { [weak self] id in
                self?.unregisterCancelHook(id)
            }
        )
    }

    func close(_ io: UnsafeMutablePointer<AVIOContext>) {
        // Keep the Swift resource alive until native AVIO destruction finishes.
        lock.lock()
        let resource = resources.removeValue(forKey: UInt(bitPattern: io))
        residentBytes -= resource?.data.count ?? 0
        lock.unlock()
        guard resource != nil else { return }
        av_freep(&io.pointee.buffer)
        var pointer: UnsafeMutablePointer<AVIOContext>? = io
        avio_context_free(&pointer)
        withExtendedLifetime(resource) {}
    }

    func cancel() {
        cancellation.cancel()
        cancelActiveRequests()
    }

    private final class InFlightFetch: @unchecked Sendable {
        private let cond = NSCondition()
        private var result: Result<Data, Error>?

        func complete(_ res: Result<Data, Error>) {
            cond.lock()
            result = res
            cond.broadcast()
            cond.unlock()
        }

        func wait(cancellation: CancellationToken) throws -> Data {
            cond.lock()
            defer { cond.unlock() }
            while result == nil {
                if cancellation.isCancelled { throw HTTPSourceError.cancelled }
                cond.wait(until: Date().addingTimeInterval(0.02))
            }
            return try result!.get()
        }
    }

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

/// Bounded memory LRU + optional session-private disk tier for HLS media segments.
/// Playlists (.m3u8/.m3u) and encryption keys are never cached.
private final class HLSSegmentCache: @unchecked Sendable {
    let memoryLimit: Int64
    private let lock = NSLock()
    private var memoryEntries: [String: Data] = [:]
    private var access: [String: UInt64] = [:]
    private var tick: UInt64 = 0
    private var storedMemoryBytes: Int64 = 0
    private var diskIDs: [String: Int64] = [:]
    private var nextDiskID: Int64 = 1
    private var disk: StreamingDiskCache?
    private var storedDiskHits: Int64 = 0
    private var closed = false

    var memoryBytes: Int64 { lock.lock(); defer { lock.unlock() }; return storedMemoryBytes }
    var entryCount: Int { lock.lock(); defer { lock.unlock() }; return memoryEntries.count }
    var diskHits: Int64 { lock.lock(); defer { lock.unlock() }; return storedDiskHits }

    init(configuration: StreamingCacheConfiguration) {
        if configuration.mode == .legacy {
            memoryLimit = 0
            disk = nil
        } else {
            memoryLimit = Int64(min(256, max(1, configuration.memoryMB))) << 20
            if configuration.mode == .automatic || configuration.mode == .limited {
                let diskLimit = Int64(min(2048, max(0, configuration.diskMB))) << 20
                disk = StreamingDiskCache(root: configuration.directory, limit: diskLimit)
            }
        }
    }

    static func isCacheable(url: URL, data: Data) -> Bool {
        guard data.count > 256 else { return false }
        let ext = url.pathExtension.lowercased()
        if ["m3u8", "m3u", "key"].contains(ext) { return false }
        if NestedHTTPInput.isM3U8PlaylistData(data) { return false }
        if ext.isEmpty && data.count <= 1024 { return false }
        if url.lastPathComponent.lowercased().contains("key") && data.count <= 1024 { return false }
        return true
    }

    func get(_ key: String) -> Data? {
        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        if let hit = memoryEntries[key] {
            tick &+= 1
            access[key] = tick
            lock.unlock()
            return hit
        }
        let diskID = diskIDs[key]
        let activeDisk = disk
        lock.unlock()

        guard let diskID, let activeDisk else { return nil }
        guard let diskData = activeDisk.read(diskID) else {
            lock.lock()
            if !closed, diskIDs[key] == diskID { diskIDs.removeValue(forKey: key) }
            lock.unlock()
            return nil
        }
        lock.lock()
        guard !closed else { lock.unlock(); return nil }
        storedDiskHits += 1
        insertMemoryLocked(key, data: diskData)
        let evicted = evictExcessLocked(limit: memoryLimit)
        lock.unlock()
        spillToDisk(evicted)
        return diskData
    }

    func put(_ key: String, data: Data) {
        guard memoryLimit > 0, Int64(data.count) <= memoryLimit / 2 else { return }
        lock.lock()
        guard !closed else { lock.unlock(); return }
        insertMemoryLocked(key, data: data)
        let evicted = evictExcessLocked(limit: memoryLimit)
        lock.unlock()
        spillToDisk(evicted)
    }

    func trimMemory(to limit: Int64) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        let evicted = evictExcessLocked(limit: max(0, limit))
        lock.unlock()
        spillToDisk(evicted)
    }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        memoryEntries.removeAll()
        access.removeAll()
        diskIDs.removeAll()
        storedMemoryBytes = 0
        let activeDisk = disk
        disk = nil
        lock.unlock()
        activeDisk?.close()
    }

    private func insertMemoryLocked(_ key: String, data: Data) {
        if let old = memoryEntries.removeValue(forKey: key) {
            storedMemoryBytes -= Int64(old.count)
        }
        memoryEntries[key] = data
        storedMemoryBytes += Int64(data.count)
        tick &+= 1
        access[key] = tick
    }

    private func evictExcessLocked(limit: Int64) -> [(Int64, Data)] {
        var spilled: [(Int64, Data)] = []
        while storedMemoryBytes > limit {
            guard let victim = memoryEntries.keys.min(by: { access[$0, default: 0] < access[$1, default: 0] }),
                  let data = memoryEntries.removeValue(forKey: victim) else {
                break
            }
            storedMemoryBytes -= Int64(data.count)
            access.removeValue(forKey: victim)
            if disk != nil {
                let id: Int64
                if let existing = diskIDs[victim] {
                    id = existing
                } else {
                    id = nextDiskID
                    nextDiskID += 1
                    diskIDs[victim] = id
                }
                spilled.append((id, data))
            }
        }
        return spilled
    }

    private func pruneDeadDiskIDsLocked() {
        guard let activeDisk = disk else {
            if !diskIDs.isEmpty { diskIDs.removeAll(keepingCapacity: false) }
            return
        }
        if diskIDs.count > max(64, memoryEntries.count * 2) {
            diskIDs = diskIDs.filter { memoryEntries[$0.key] != nil || activeDisk.contains($0.value) }
        }
    }

    private func spillToDisk(_ entries: [(Int64, Data)]) {
        guard !entries.isEmpty else { return }
        lock.lock()
        let activeDisk = closed ? nil : disk
        lock.unlock()
        guard let activeDisk else { return }
        for (id, data) in entries {
            do {
                try activeDisk.store(data, at: id, protecting: -1)
            } catch {
                activeDisk.close()
                lock.lock()
                if self.disk === activeDisk {
                    self.disk = nil
                    diskIDs.removeAll(keepingCapacity: false)
                }
                lock.unlock()
                return
            }
        }
        lock.lock()
        if !closed { pruneDeadDiskIDsLocked() }
        lock.unlock()
    }
}
