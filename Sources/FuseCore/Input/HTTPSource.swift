import Foundation

public enum HTTPSourceError: Error, Equatable, Sendable {
    case rangeUnsupported, invalidRange, truncatedResponse, resourceChanged
    case status(Int), cancelled
}

/// Bounded, cancellation-aware reconnect budget; applies to both opening and subsequent range reads.
public struct HTTPRecoveryPolicy: Sendable, Equatable {
    public var maximumRetries: Int
    public var requestTimeout: TimeInterval
    public var initialBackoff: TimeInterval
    public init(maximumRetries: Int = 3, requestTimeout: TimeInterval = 20, initialBackoff: TimeInterval = 0.2) {
        self.maximumRetries = min(8, max(0, maximumRetries))
        self.requestTimeout = min(60, max(0.1, requestTimeout))
        self.initialBackoff = min(2, max(0, initialBackoff))
    }
}

/// Re-resolves an expiring temporary link (cloud drives). Blocking; called from IO threads only.
public typealias HTTPLinkRefresher = @Sendable () throws -> (url: URL, headers: [String: String], expires: Date?)

/// Strict, bounded random access. Reject ignored ranges before their bodies; pin resource identity across reconnects.
public final class HTTPSource: ByteSource, @unchecked Sendable {
    public var url: URL { condition.lock(); defer { condition.unlock() }; return currentURL }
    public var headers: [String: String] { condition.lock(); defer { condition.unlock() }; return currentHeaders }
    private var currentURL: URL
    private var currentHeaders: [String: String]
    private var expires: Date?
    private let refresher: HTTPLinkRefresher?
    private var refreshCount = 0
    private var refreshGeneration: UInt64 = 0
    private var contentEpochValue: UInt64 = 0
    private var preRefreshValidator: (url: URL, etag: String?, lastModified: String?)?
    private var unvalidatedRefreshPending = false
    private var refreshing = false
    private enum InternalFetchError: Error { case staleGeneration }
    public var refreshes: Int { condition.lock(); defer { condition.unlock() }; return refreshCount }
    public var contentEpoch: UInt64 { condition.lock(); defer { condition.unlock() }; return contentEpochValue }
    public let recoveryPolicy: HTTPRecoveryPolicy
    private var knownSize: Int64?
    private var etag: String?
    private var lastModified: String?
    private let transport: RangeTransport
    private let session: URLSession
    private let condition = NSCondition()
    private var tasks = Set<URLSessionDataTask>()
    private var cancelled = false
    private var reconnectCount = 0
    public var size: Int64? { condition.lock(); defer { condition.unlock() }; return knownSize }
    public var reconnects: Int { condition.lock(); defer { condition.unlock() }; return reconnectCount }

    public init(url: URL, headers: [String: String] = [:], credential: URLCredential? = nil, configuration: URLSessionConfiguration? = nil,
                cancellationToken: CancellationToken? = nil, recoveryPolicy: HTTPRecoveryPolicy = .init(),
                refresher: HTTPLinkRefresher? = nil, expires: Date? = nil, allowCrossOriginRedirects: Bool = false) throws {
        currentURL = url; currentHeaders = headers; self.recoveryPolicy = recoveryPolicy
        self.refresher = refresher; self.expires = expires
        transport = RangeTransport(credential: credential, origin: url, allowCrossOrigin: allowCrossOriginRedirects)
        let config = (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = recoveryPolicy.requestTimeout
        config.timeoutIntervalForResource = recoveryPolicy.requestTimeout
        config.httpMaximumConnectionsPerHost = max(8, config.httpMaximumConnectionsPerHost)
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: transport, delegateQueue: nil)
        cancellationToken?.onCancel { [weak self] in self?.cancel() }
        do {
            let result = try fetchWithRecovery(offset: 0, count: 1)
            knownSize = result.total
            etag = result.response?.value(forHTTPHeaderField: "ETag")
            lastModified = result.response?.value(forHTTPHeaderField: "Last-Modified")
        } catch { session.invalidateAndCancel(); throw error }
    }
    deinit { session.invalidateAndCancel() }
    public func cancel() {
        condition.lock(); cancelled = true; let active = tasks; condition.broadcast(); condition.unlock()
        active.forEach { $0.cancel() }
    }
    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, Int64(count) <= Int64.max - offset else { throw HTTPSourceError.invalidRange }
        condition.lock(); let stopped = cancelled; let length = knownSize; condition.unlock()
        if stopped { throw HTTPSourceError.cancelled }
        if count == 0 || length.map({ offset >= $0 }) == true { return Data() }
        let requested = min(Int64(count), length.map { $0 - offset } ?? Int64(count))
        return try fetchWithRecovery(offset: offset, count: Int(requested)).body
    }
    private func fetchWithRecovery(offset: Int64, count: Int) throws -> RangeResult {
        try refreshIfExpiring()
        var linkRefreshes = 0
        var staleRetries = 0
        var attempt = 0
        while attempt <= recoveryPolicy.maximumRetries {
            let gen = currentRefreshGeneration()
            do { return try fetch(offset: offset, count: count) }
            catch InternalFetchError.staleGeneration {
                if staleRetries < 4 {
                    staleRetries += 1
                    continue
                }
                throw HTTPSourceError.resourceChanged
            }
            catch {
                // Expired / revoked temporary links: re-resolve (bounded, single-flight) instead of failing the stream.
                if refresher != nil, linkRefreshes < 2, Self.linkRejected(error) {
                    linkRefreshes += 1
                    try refreshLink(expectedGeneration: gen)
                    continue
                }
                attempt += 1
                condition.lock()
                if cancelled { condition.unlock(); throw HTTPSourceError.cancelled }
                guard attempt <= recoveryPolicy.maximumRetries, Self.retryable(error) else { condition.unlock(); throw error }
                reconnectCount += 1
                let until = Date().addingTimeInterval(min(5, recoveryPolicy.initialBackoff * pow(2, Double(attempt - 1))))
                // Broadcasts/spurious wakes must not remove the backoff; cancel still wakes immediately.
                while !cancelled, Date() < until { _ = condition.wait(until: until) }
                let stopped = cancelled; condition.unlock()
                if stopped { throw HTTPSourceError.cancelled }
            }
        }
        throw HTTPSourceError.truncatedResponse
    }
    private func currentRefreshGeneration() -> UInt64 {
        condition.lock(); defer { condition.unlock() }; return refreshGeneration
    }
    private static func linkRejected(_ error: Error) -> Bool {
        if case HTTPSourceError.status(let code) = error { return [401, 403, 404, 410].contains(code) }
        return false
    }
    private func refreshIfExpiring() throws {
        guard refresher != nil else { return }
        condition.lock()
        let due = expires.map { Date() >= $0.addingTimeInterval(-30) } ?? false
        let gen = refreshGeneration
        condition.unlock()
        if due { try refreshLink(expectedGeneration: gen) }
    }
    /// The new link may live on another CDN node: keep the size pin, drop validators bound to the old URL.
    /// Single-flight guarded so concurrent prefetch workers coalesce into one refresh call.
    private func refreshLink(expectedGeneration: UInt64) throws {
        guard let refresher else { return }
        condition.lock()
        while !cancelled && refreshing {
            condition.wait()
        }
        if cancelled { condition.unlock(); throw HTTPSourceError.cancelled }
        if refreshGeneration != expectedGeneration {
            condition.unlock()
            return
        }
        refreshing = true
        condition.unlock()

        do {
            let link = try refresher()
            condition.lock()
            if preRefreshValidator == nil && (etag != nil || lastModified != nil) {
                preRefreshValidator = (currentURL, etag, lastModified)
            }
            if etag == nil && lastModified == nil {
                unvalidatedRefreshPending = true
            }
            currentURL = link.url; currentHeaders = link.headers; expires = link.expires
            etag = nil; lastModified = nil; refreshCount += 1; refreshGeneration &+= 1
            transport.setOrigin(link.url)
            refreshing = false
            condition.broadcast()
            condition.unlock()
        } catch {
            condition.lock()
            refreshing = false
            condition.broadcast()
            condition.unlock()
            throw error
        }
    }
    fileprivate static func retryable(_ error: Error) -> Bool {
        if case HTTPSourceError.status(let code) = error { return code == 408 || code == 429 || (500...599).contains(code) }
        guard let e = error as? URLError else { return error as? HTTPSourceError == .truncatedResponse }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(e.code)
    }
    private static func sameResourcePath(_ lhs: URL, _ rhs: URL) -> Bool {
        HTTPHeaderSanitizer.sameOrigin(lhs, rhs) && lhs.path == rhs.path
    }

    private func fetch(offset: Int64, count: Int) throws -> RangeResult {
        condition.lock()
        let target = currentURL
        let headers = currentHeaders
        let identity = (knownSize, etag, lastModified)
        let gen = refreshGeneration
        let startEpoch = contentEpochValue
        let stopped = cancelled
        condition.unlock()
        if stopped { throw HTTPSourceError.cancelled }
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: recoveryPolicy.requestTimeout)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue("bytes=\(offset)-\(offset + Int64(count) - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue("FreeFuse/1.0", forHTTPHeaderField: "User-Agent") }
        // RFC 9110 forbids weak ETags in If-Range. Last-Modified remains checked on every 206.
        if let etag = identity.1, !etag.hasPrefix("W/") { request.setValue(etag, forHTTPHeaderField: "If-Range"); request.setValue(etag, forHTTPHeaderField: "If-Match") }
        else if identity.1 == nil, let date = identity.2 { request.setValue(date, forHTTPHeaderField: "If-Unmodified-Since") }
        let operation = RangeOperation(offset: offset, count: count, knownSize: identity.0, etag: identity.1, modified: identity.2)
        let task = session.dataTask(with: request)
        transport.register(operation, task: task)
        condition.lock()
        if cancelled { condition.unlock(); transport.remove(task); throw HTTPSourceError.cancelled }
        tasks.insert(task); condition.unlock(); task.resume()
        if operation.done.wait(timeout: .now() + recoveryPolicy.requestTimeout + 1) == .timedOut {
            operation.complete(URLError(.timedOut)); task.cancel(); transport.remove(task)
        }
        condition.lock(); tasks.remove(task); let wasCancelled = cancelled; condition.unlock()
        if wasCancelled { throw HTTPSourceError.cancelled }
        let result = try operation.result()
        let respETag = result.response?.value(forHTTPHeaderField: "ETag")
        let respModified = result.response?.value(forHTTPHeaderField: "Last-Modified")
        try condition.withLock {
            guard refreshGeneration == gen, contentEpochValue == startEpoch else {
                throw InternalFetchError.staleGeneration
            }
            if etag == nil && lastModified == nil {
                if let prev = preRefreshValidator {
                    let prevWeak = prev.etag?.hasPrefix("W/") == true
                    let etagChanged = prev.etag.map { old in respETag != old } ?? false
                    let modChanged = prev.lastModified.map { old in respModified != old } ?? false
                    let validatorDropped = (prev.etag != nil || prev.lastModified != nil) && respETag == nil && respModified == nil
                    // Weak ETags do not guarantee byte-for-byte identity across CDN refreshes; bump cache epoch whenever
                    // validators change, drop, or start/stay weak. Same-path validator changes reject the mutated file.
                    if etagChanged || modChanged || validatorDropped || prevWeak {
                        contentEpochValue &+= 1
                        if Self.sameResourcePath(prev.url, target) && (etagChanged || modChanged) {
                            preRefreshValidator = nil
                            unvalidatedRefreshPending = false
                            throw HTTPSourceError.resourceChanged
                        }
                    }
                    preRefreshValidator = nil
                    unvalidatedRefreshPending = false
                } else if unvalidatedRefreshPending {
                    // Pre-refresh bytes had no validator, so even if the new response carries validators we cannot
                    // prove equivalence with cached pre-refresh chunks; unconditionally advance contentEpoch.
                    contentEpochValue &+= 1
                    unvalidatedRefreshPending = false
                }
                etag = respETag
                lastModified = respModified
            } else if identity.1 == nil && identity.2 == nil {
                // Another concurrent worker re-pinned validators first after link refresh; verify match.
                if let pinnedETag = etag, !pinnedETag.hasPrefix("W/"), respETag != pinnedETag {
                    throw HTTPSourceError.resourceChanged
                }
                if etag == nil, let pinnedModified = lastModified, respModified != pinnedModified {
                    throw HTTPSourceError.resourceChanged
                }
            }
        }
        return result
    }
}

private struct RangeResult {
    let body: Data
    let response: HTTPURLResponse?
    let total: Int64?
}
private final class RangeOperation: @unchecked Sendable {
    let offset: Int64, count: Int, knownSize: Int64?
    let etag: String?, modified: String?
    let wholeResource: Bool
    let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var body = Data()
    private var response: HTTPURLResponse?
    private var expected = 0
    private var total: Int64?
    private var error: Error?
    private var completed = false
    init(offset: Int64, count: Int, knownSize: Int64?, etag: String?, modified: String?, wholeResource: Bool = false) {
        self.offset = offset; self.count = count; self.knownSize = knownSize; self.etag = etag; self.modified = modified; self.wholeResource = wholeResource
    }
    func accept(_ response: HTTPURLResponse) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed else { return false }
        self.response = response
        if let coding = response.value(forHTTPHeaderField: "Content-Encoding"), coding.lowercased() != "identity" { error = HTTPSourceError.invalidRange; return false }
        if wholeResource {
            guard response.statusCode == 200 else { error = HTTPSourceError.status(response.statusCode); return false }
            guard response.expectedContentLength <= Int64(count) else { error = HTTPSourceError.invalidRange; return false }
            expected = response.expectedContentLength >= 0 ? Int(response.expectedContentLength) : -1
            total = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
            return true
        }
        if response.statusCode == 416, response.value(forHTTPHeaderField: "Content-Range") == "bytes */0", offset == 0, knownSize == nil {
            total = 0; expected = 0; return true
        }
        if response.statusCode == 412 { error = HTTPSourceError.resourceChanged; return false }
        guard response.statusCode == 206 else {
            if response.statusCode == 200 { error = knownSize == nil ? HTTPSourceError.rangeUnsupported : .resourceChanged }
            else { error = HTTPSourceError.status(response.statusCode) }
            return false
        }
        if let etag, let received = response.value(forHTTPHeaderField: "ETag"), received != etag { error = HTTPSourceError.resourceChanged; return false }
        if etag == nil, let modified, let received = response.value(forHTTPHeaderField: "Last-Modified"), received != modified { error = HTTPSourceError.resourceChanged; return false }
        guard let value = response.value(forHTTPHeaderField: "Content-Range"), value.hasPrefix("bytes ") else { error = HTTPSourceError.invalidRange; return false }
        let parts = value.dropFirst(6).split(separator: "/")
        let bounds = parts.first?.split(separator: "-") ?? []
        guard parts.count == 2, bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start == offset, end >= start, end - start < Int64(count), let total = Int64(parts[1]), total > end else { error = HTTPSourceError.invalidRange; return false }
        if let knownSize, knownSize != total { error = HTTPSourceError.resourceChanged; return false }
        self.total = total; expected = Int(end - start + 1)
        if response.expectedContentLength >= 0, response.expectedContentLength != expected { error = HTTPSourceError.invalidRange; return false }
        return true
    }
    func append(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !completed else { return false }
        let maximum = expected >= 0 ? expected : count
        guard data.count <= maximum - body.count else { error = HTTPSourceError.invalidRange; return false }
        body.append(data); return true
    }
    func fail(_ error: Error) { lock.lock(); if !completed { self.error = error }; lock.unlock() }
    func complete(_ transportError: Error?) {
        lock.lock()
        guard !completed else { lock.unlock(); return }; completed = true
        if error == nil { error = transportError ?? (expected < 0 || body.count == expected ? nil : HTTPSourceError.truncatedResponse) }
        lock.unlock(); done.signal()
    }
    func result() throws -> RangeResult {
        lock.lock(); defer { lock.unlock() }
        if let error { throw error }
        return RangeResult(body: body, response: response, total: total)
    }
}
enum HTTPHeaderSanitizer {
    static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "cookie2",
        "x-emby-token",
        "x-emby-authorization",
        "x-mediabrowser-token",
        "x-plex-token",
        "x-zspace-token",
        "x-api-key",
        "api-key",
        "x-auth-token",
    ]

    static func stripSensitiveHeaders(from headers: [String: String]) -> [String: String] {
        headers.filter { !sensitiveHeaderNames.contains($0.key.lowercased()) }
    }

    static func stripSensitiveHeaders(from request: inout URLRequest) {
        guard let fields = request.allHTTPHeaderFields, !fields.isEmpty else { return }
        for key in fields.keys where sensitiveHeaderNames.contains(key.lowercased()) {
            request.setValue(nil, forHTTPHeaderField: key)
        }
    }

    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ u: URL) -> Int? {
            u.port ?? (u.scheme?.lowercased() == "https" ? 443 : u.scheme?.lowercased() == "http" ? 80 : nil)
        }
        return ["http", "https"].contains(a.scheme?.lowercased() ?? "")
            && a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && port(a) == port(b)
    }
}

private final class RangeTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let credential: URLCredential?
    let allowCrossOrigin: Bool
    private var storedOrigin: URL
    var origin: URL { lock.lock(); defer { lock.unlock() }; return storedOrigin }
    private let lock = NSLock()
    private var pending: [Int: RangeOperation] = [:]
    init(credential: URLCredential?, origin: URL, allowCrossOrigin: Bool = false) { self.credential = credential; storedOrigin = origin; self.allowCrossOrigin = allowCrossOrigin }
    func setOrigin(_ url: URL) { lock.lock(); storedOrigin = url; lock.unlock() }
    func register(_ operation: RangeOperation, task: URLSessionTask) { lock.lock(); pending[task.taskIdentifier] = operation; lock.unlock() }
    func remove(_ task: URLSessionTask) { lock.lock(); pending[task.taskIdentifier] = nil; lock.unlock() }
    private func operation(_ task: URLSessionTask) -> RangeOperation? { lock.lock(); defer { lock.unlock() }; return pending[task.taskIdentifier] }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let op = operation(dataTask), let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        completionHandler(op.accept(http) ? .allow : .cancel)
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let op = operation(dataTask), op.append(data) else { dataTask.cancel(); return }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let op = operation(task) else { return }; op.complete(error); remove(task)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let method = space.authenticationMethod
        let origin = self.origin
        let originScheme = origin.scheme?.lowercased() ?? ""
        let expectedPort = origin.port ?? (originScheme == "https" ? 443 : 80)
        let expectedProto = originScheme == "https" ? NSURLProtectionSpaceHTTPS : NSURLProtectionSpaceHTTP
        if space.host.lowercased() == origin.host?.lowercased(), space.port == expectedPort, space.protocol == expectedProto,
           !space.isProxy(), challenge.previousFailureCount < 2,
           method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest, let credential {
            completionHandler(.useCredential, credential)
        } else { completionHandler(.performDefaultHandling, nil) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let origin = self.origin
        let hopSource = response.url ?? origin
        let originScheme = origin.scheme?.lowercased() ?? ""
        let hopScheme = hopSource.scheme?.lowercased() ?? ""
        let nextScheme = request.url?.scheme?.lowercased() ?? ""
        // Never allow HTTPS to downgrade to plaintext HTTP or any non-HTTPS scheme across any hop.
        if (originScheme == "https" || hopScheme == "https"), nextScheme != "https" {
            operation(task)?.fail(HTTPSourceError.status(response.statusCode))
            completionHandler(nil)
            task.cancel()
            return
        }
        if allowCrossOrigin, let next = request.url, next.user == nil, next.password == nil,
           ["http", "https"].contains(nextScheme) {
            // CDN hand-off: never forward auth tokens / cookies across different (scheme, host, port).
            var forwarded = request
            if !HTTPHeaderSanitizer.sameOrigin(origin, next) || !HTTPHeaderSanitizer.sameOrigin(hopSource, next) {
                HTTPHeaderSanitizer.stripSensitiveHeaders(from: &forwarded)
            }
            completionHandler(forwarded)
            return
        }
        let allowed = request.url.map {
            $0.user == nil && $0.password == nil
                && HTTPHeaderSanitizer.sameOrigin(origin, $0)
                && HTTPHeaderSanitizer.sameOrigin(hopSource, $0)
        } ?? false
        if !allowed { operation(task)?.fail(HTTPSourceError.status(response.statusCode)) }
        completionHandler(allowed ? request : nil)
    }
}

/// Bounded whole-resource loader for HLS playlists/segments, including servers without Range support.
/// The caller must allow-list nested resource origins before forwarding its root playlist credentials.
public enum HTTPResourceReader {
    private static let slots = DispatchSemaphore(value: 8)
    public static func read(url: URL, headers: [String: String] = [:], cancellationToken: CancellationToken? = nil, limit: Int,
                            credential: URLCredential? = nil, configuration: URLSessionConfiguration? = nil,
                            recoveryPolicy: HTTPRecoveryPolicy = .init(), allowCrossOriginRedirects: Bool = false) throws -> Data {
        try readInternal(url: url, headers: headers, cancellationToken: cancellationToken, limit: limit,
                         credential: credential, configuration: configuration, recoveryPolicy: recoveryPolicy,
                         allowCrossOriginRedirects: allowCrossOriginRedirects).data
    }

    public static func readWithFinalURL(url: URL, headers: [String: String] = [:], cancellationToken: CancellationToken? = nil, limit: Int,
                                        credential: URLCredential? = nil, configuration: URLSessionConfiguration? = nil,
                                        recoveryPolicy: HTTPRecoveryPolicy = .init(), allowCrossOriginRedirects: Bool = false) throws -> (data: Data, finalURL: URL) {
        try readInternal(url: url, headers: headers, cancellationToken: cancellationToken, limit: limit,
                         credential: credential, configuration: configuration, recoveryPolicy: recoveryPolicy,
                         allowCrossOriginRedirects: allowCrossOriginRedirects)
    }

    static func readInternal(
        url: URL,
        headers: [String: String] = [:],
        cancellationToken: CancellationToken? = nil,
        limit: Int,
        credential: URLCredential? = nil,
        configuration: URLSessionConfiguration? = nil,
        recoveryPolicy: HTTPRecoveryPolicy = .init(),
        allowCrossOriginRedirects: Bool = false,
        cancelHookRegister: ((@escaping @Sendable () -> Void) -> UUID)? = nil,
        cancelHookUnregister: ((UUID) -> Void)? = nil
    ) throws -> (data: Data, finalURL: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), limit > 0, limit <= 64 << 20 else { throw HTTPSourceError.invalidRange }
        let until = Date().addingTimeInterval(20)
        while slots.wait(timeout: .now() + 0.05) == .timedOut {
            if cancellationToken?.isCancelled == true { throw HTTPSourceError.cancelled }
            if Date() >= until { throw URLError(.timedOut) }
        }
        defer { slots.signal() }
        for attempt in 0...recoveryPolicy.maximumRetries {
            do {
                return try load(url: url, headers: headers, cancellationToken: cancellationToken, limit: limit,
                                credential: credential, configuration: configuration, policy: recoveryPolicy,
                                allowCrossOrigin: allowCrossOriginRedirects,
                                cancelHookRegister: cancelHookRegister, cancelHookUnregister: cancelHookUnregister)
            } catch {
                if cancellationToken?.isCancelled == true { throw HTTPSourceError.cancelled }
                guard attempt < recoveryPolicy.maximumRetries, HTTPSource.retryable(error) else { throw error }
                let until = Date().addingTimeInterval(min(5, recoveryPolicy.initialBackoff * pow(2, Double(attempt))))
                while Date() < until {
                    if cancellationToken?.isCancelled == true { throw HTTPSourceError.cancelled }
                    Thread.sleep(forTimeInterval: min(0.02, max(0, until.timeIntervalSinceNow)))
                }
            }
        }
        throw HTTPSourceError.truncatedResponse
    }

    private static func load(
        url: URL,
        headers: [String: String],
        cancellationToken: CancellationToken?,
        limit: Int,
        credential: URLCredential?,
        configuration: URLSessionConfiguration?,
        policy: HTTPRecoveryPolicy,
        allowCrossOrigin: Bool,
        cancelHookRegister: ((@escaping @Sendable () -> Void) -> UUID)?,
        cancelHookUnregister: ((UUID) -> Void)?
    ) throws -> (data: Data, finalURL: URL) {
        if cancellationToken?.isCancelled == true { throw HTTPSourceError.cancelled }
        let transport = RangeTransport(credential: credential, origin: url, allowCrossOrigin: allowCrossOrigin)
        let config = (configuration?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = policy.requestTimeout; config.timeoutIntervalForResource = policy.requestTimeout
        config.urlCache = nil; config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: transport, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: policy.requestTimeout)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if request.value(forHTTPHeaderField: "User-Agent") == nil { request.setValue("FreeFuse/1.0", forHTTPHeaderField: "User-Agent") }
        let operation = RangeOperation(offset: 0, count: limit, knownSize: nil, etag: nil, modified: nil, wholeResource: true)
        let task = session.dataTask(with: request)
        transport.register(operation, task: task)
        let hookID = cancelHookRegister? { [weak task, weak operation] in
            task?.cancel()
            operation?.complete(HTTPSourceError.cancelled)
        }
        defer { if let hookID { cancelHookUnregister?(hookID) } }
        task.resume()
        let deadline = Date().addingTimeInterval(policy.requestTimeout + 1)
        while operation.done.wait(timeout: .now() + 0.02) == .timedOut {
            if cancellationToken?.isCancelled == true {
                operation.complete(HTTPSourceError.cancelled)
                task.cancel()
                transport.remove(task)
                throw HTTPSourceError.cancelled
            }
            if Date() >= deadline {
                operation.complete(URLError(.timedOut))
                task.cancel()
                transport.remove(task)
                break
            }
        }
        if cancellationToken?.isCancelled == true { throw HTTPSourceError.cancelled }
        let result = try operation.result()
        let finalURL = task.currentRequest?.url ?? result.response?.url ?? url
        return (result.body, finalURL)
    }
}
