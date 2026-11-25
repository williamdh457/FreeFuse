import Darwin
import Foundation
import Network
import Security

/// DNS-Pinned HTTPS 客户端：
/// - 在 DNS 解析前预留并发槽（<=4）与总截止时间
/// - 通过 `getaddrinfo` 解析全部记录并严格拦截私网/回环/链路本地/ULA/CGNAT/组播/未指定及 IPv4-mapped IPv6（`::ffff:0:0/96`）
/// - 使用 `NWConnection` 直连已核准数值 IP，杜绝二次 DNS 解析（DNS Rebinding）
/// - 显式设置 TLS SNI、主机名证书校验（`SecPolicyCreateSSL(true, originalHost)`）与 `Host:` 头
/// - 手动处理最多 3 跳 HTTPS 重定向（逐跳重检，拒绝降级 HTTP）
/// - 请求体 <=64 KiB、流式响应体 <=1 MiB、支持随时取消全部连接
final class PinnedHTTPSClient: @unchecked Sendable {
    struct Response: Sendable {
        let ok: Bool
        let status: Int
        let body: String
        let error: String?
        var rawBody: Data? = nil
    }

    enum ResolvedAddress: Equatable, Sendable {
        case ipv4(String)
        case ipv6(String)

        var literal: String {
            switch self {
            case .ipv4(let s), .ipv6(let s): return s
            }
        }
    }

    private final class ActiveRequest: @unchecked Sendable {
        let id: Int
        let origin: URL
        let headers: [String: String]
        var connection: NWConnection?
        var deadlineWork: DispatchWorkItem?
        var completed = false
        let completion: @Sendable (Response) -> Void

        init(id: Int, origin: URL, headers: [String: String], completion: @escaping @Sendable (Response) -> Void) {
            self.id = id
            self.origin = origin
            self.headers = headers
            self.completion = completion
        }
    }

    private let lock = NSLock()
    private var nextRequestID = 1
    private var activeRequests: [Int: ActiveRequest] = [:]
    private var cancelled = false

    private let dnsQueue = DispatchQueue(label: "freefuse.pluginhost.https.dns", qos: .userInitiated, attributes: .concurrent)
    private let networkQueue = DispatchQueue(label: "freefuse.pluginhost.https.net", qos: .userInitiated)
    private let verifyQueue = DispatchQueue(label: "freefuse.pluginhost.https.tls-verify", qos: .userInitiated)
    /// 独立于 HTTP 并发槽的 DNS 在途解析配额：仅在同步 `getaddrinfo` 工作块真正退出时释放，
    /// 绝不因 HTTP 请求超时而提前释放，避免慢/卡死 DNS 导致线程与 DNS 槽泄漏。
    private let dnsSemaphore: DispatchSemaphore

    let maxConcurrentRequests: Int
    let maxConcurrentDNSLookups: Int
    let maxRequestBodyBytes: Int
    let maxResponseBodyBytes: Int
    let maxRedirectHops: Int
    let requestTimeoutSeconds: TimeInterval
    private let allowsPublicHTTPS: Bool
    private let lanEndpoints: Set<String>

    #if FREEFUSE_PLUGIN_HOST_TESTING
    /// 仅测试构建可用：允许指定合成测试域名映射到指定测试 IP（其余所有域名与重定向目标仍走真实 SSRF 校验）。
    var testPinnedHostOverrides: [String: ResolvedAddress] = [:]
    /// 仅测试构建可用：为自签测试证书注入额外信任锚（仍执行 `SecPolicyCreateSSL(true, originalHost)` 主机名校验）。
    var testAnchorCertificates: [SecCertificate] = []
    /// 仅测试构建可用：模拟慢速/阻塞的同步 DNS 解析，以验证独立 `dnsSemaphore` 在 HTTP 超时后不泄漏配额。
    var testDNSResolverOverride: (@Sendable (String) -> Result<ResolvedAddress, SSRFRejection>)?
    #endif

    init(
        maxConcurrentRequests: Int = PluginIPCLimits.maxConcurrentRequests,
        maxConcurrentDNSLookups: Int = PluginIPCLimits.maxConcurrentDNSLookups,
        maxRequestBodyBytes: Int = PluginIPCLimits.maxRequestBodyBytes,
        maxResponseBodyBytes: Int = PluginIPCLimits.maxResponseBodyBytes,
        maxRedirectHops: Int = PluginIPCLimits.maxRedirectHops,
        requestTimeoutSeconds: TimeInterval = PluginIPCLimits.requestTimeoutSeconds,
        allowsPublicHTTPS: Bool = true,
        lanEndpoints: [String] = []
    ) {
        self.maxConcurrentRequests = maxConcurrentRequests
        self.maxConcurrentDNSLookups = max(1, maxConcurrentDNSLookups)
        self.dnsSemaphore = DispatchSemaphore(value: max(1, maxConcurrentDNSLookups))
        self.maxRequestBodyBytes = maxRequestBodyBytes
        self.maxResponseBodyBytes = maxResponseBodyBytes
        self.maxRedirectHops = maxRedirectHops
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.allowsPublicHTTPS = allowsPublicHTTPS
        self.lanEndpoints = Set(lanEndpoints.prefix(16).filter(PluginLANPolicy.isExactEndpoint))
    }


    deinit {
        cancelAll()
    }

    func perform(
        method: String,
        urlString: String,
        body: String?,
        headers: [String: String] = [:],
        completion: @escaping @Sendable (Response) -> Void
    ) {
        let normalizedMethod = method.uppercased()
        guard normalizedMethod == "GET" || normalizedMethod == "POST" else {
            completion(Response(ok: false, status: 0, body: "", error: "不支持的 HTTP 方法：\(normalizedMethod)"))
            return
        }

        guard let url = URL(string: urlString), url.user == nil, url.password == nil, url.fragment == nil,
              let rawHost = url.host, !rawHost.isEmpty else {
            completion(Response(ok: false, status: 0, body: "", error: "无效的请求 URL"))
            return
        }
        let local = url.scheme?.lowercased() == "http" && url.port.map { lanEndpoints.contains("\(rawHost):\($0)") } == true
        guard local || (allowsPublicHTTPS && url.scheme?.lowercased() == "https") else {
            completion(Response(ok: false, status: 0, body: "", error: "未授权的网络地址"))
            return
        }

        guard let headers = Self.validatedHeaders(headers) else {
            completion(Response(ok: false, status: 0, body: "", error: "自定义 HTTP 请求头无效或超过限制"))
            return
        }

        let bodyData: Data?
        if let body {
            let data = Data(body.utf8)
            guard data.count <= maxRequestBodyBytes else {
                completion(Response(ok: false, status: 0, body: "", error: "请求体超过 64 KB 限制"))
                return
            }
            bodyData = data
        } else {
            bodyData = nil
        }

        // 进入 DNS 解析前先预留并发槽与总截止时间
        lock.lock()
        if cancelled {
            lock.unlock()
            completion(Response(ok: false, status: 0, body: "", error: "插件已停用"))
            return
        }
        guard activeRequests.count < maxConcurrentRequests else {
            lock.unlock()
            completion(Response(ok: false, status: 0, body: "", error: "并发网络请求已达上限（最多 \(maxConcurrentRequests) 个）"))
            return
        }
        let reqID = nextRequestID
        nextRequestID += 1
        let active = ActiveRequest(id: reqID, origin: url, headers: headers, completion: completion)
        let deadlineWork = DispatchWorkItem { [weak self] in
            self?.finishRequest(id: reqID, response: Response(ok: false, status: 0, body: "", error: "网络请求超时"))
        }
        active.deadlineWork = deadlineWork
        activeRequests[reqID] = active
        lock.unlock()

        networkQueue.asyncAfter(deadline: .now() + requestTimeoutSeconds, execute: deadlineWork)

        if local, let port = url.port, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) {
            connectPinned(requestID: reqID, method: normalizedMethod, url: url, originalHost: rawHost,
                          port: nwPort, portNumber: port, pinnedAddress: .ipv4(rawHost), bodyData: bodyData, redirectCount: 0)
            return
        }
        executeHop(
            requestID: reqID,
            method: normalizedMethod,
            url: url,
            bodyData: bodyData,
            redirectCount: 0
        )
    }

    func cancelAll() {
        lock.lock()
        cancelled = true
        let pending = Array(activeRequests.values)
        activeRequests.removeAll()
        lock.unlock()

        for req in pending {
            req.deadlineWork?.cancel()
            req.connection?.cancel()
            if !req.completed {
                req.completed = true
                req.completion(Response(ok: false, status: 0, body: "", error: "请求已取消"))
            }
        }
    }

    // MARK: - Hop Execution (DNS -> Pinned NWConnection -> Streaming HTTP/1.1)

    private func executeHop(
        requestID: Int,
        method: String,
        url: URL,
        bodyData: Data?,
        redirectCount: Int
    ) {
        guard isRequestActive(requestID) else { return }

        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let rawHost = url.host, !rawHost.isEmpty else {
            finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "仅允许 HTTPS 协议"))
            return
        }

        let portInt = url.port ?? 443
        guard portInt >= 1, portInt <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(portInt)) else {
            finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "无效的目标端口"))
            return
        }

        let cleanHost = Self.stripBrackets(rawHost).lowercased()

        // 独立获取 DNS 在途解析配额（<=4）；若当前已有 4 个在途 getaddrinfo（含已超时的慢解析），立即拒绝
        guard dnsSemaphore.wait(timeout: .now()) == .success else {
            finishRequest(
                id: requestID,
                response: Response(
                    ok: false,
                    status: 0,
                    body: "",
                    error: "DNS 解析并发已达上限（最多 \(maxConcurrentDNSLookups) 个在途解析）"
                )
            )
            return
        }

        let dnsSem = self.dnsSemaphore
        dnsQueue.async { [weak self] in
            defer {
                // 仅在同步 getaddrinfo 工作块真正退出时释放 DNS 配额，绝不因 HTTP 超时提前释放
                dnsSem.signal()
            }
            guard let self, self.isRequestActive(requestID) else { return }

            let resolution: Result<ResolvedAddress, SSRFRejection>
            #if FREEFUSE_PLUGIN_HOST_TESTING
            if let resolver = self.testDNSResolverOverride {
                resolution = resolver(cleanHost)
            } else if let override = self.testPinnedHostOverrides[cleanHost] {
                resolution = .success(override)
            } else {
                resolution = Self.resolveAndValidateHost(cleanHost)
            }
            #else
            resolution = Self.resolveAndValidateHost(cleanHost)
            #endif

            // 若在阻塞的 DNS 解析期间请求已超时或取消，直接退出（不建立连接）
            guard self.isRequestActive(requestID) else { return }

            switch resolution {
            case .failure(let reason):
                self.finishRequest(
                    id: requestID,
                    response: Response(ok: false, status: 0, body: "", error: "禁止访问本地、内网或不可信目标地址（\(reason.message)）")
                )
            case .success(let pinnedAddress):
                self.connectPinned(
                    requestID: requestID,
                    method: method,
                    url: url,
                    originalHost: cleanHost,
                    port: nwPort,
                    portNumber: portInt,
                    pinnedAddress: pinnedAddress,
                    bodyData: bodyData,
                    redirectCount: redirectCount
                )
            }
        }
    }

    private func connectPinned(
        requestID: Int,
        method: String,
        url: URL,
        originalHost: String,
        port: NWEndpoint.Port,
        portNumber: Int,
        pinnedAddress: ResolvedAddress,
        bodyData: Data?,
        redirectCount: Int
    ) {
        guard isRequestActive(requestID) else { return }

        let nwHost: NWEndpoint.Host
        switch pinnedAddress {
        case .ipv4(let literal):
            guard let addr = IPv4Address(literal) else {
                finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "无效的 IPv4 地址"))
                return
            }
            nwHost = .ipv4(addr)
        case .ipv6(let literal):
            guard let addr = IPv6Address(literal) else {
                finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "无效的 IPv6 地址"))
                return
            }
            nwHost = .ipv6(addr)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.connectionTimeout = max(1, Int(ceil(requestTimeoutSeconds)))
        let parameters: NWParameters
        if url.scheme?.lowercased() == "http" {
            parameters = NWParameters(tls: nil, tcp: tcpOptions)
        } else {
            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
            // 显式设置 TLS SNI 为原始主机名
            sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, originalHost)

        #if FREEFUSE_PLUGIN_HOST_TESTING
            let testAnchors = self.testAnchorCertificates
        #endif

            // 显式绑定原始主机名执行 SSL 证书校验
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, secTrust, complete in
                    let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                    let policy = SecPolicyCreateSSL(true, originalHost as CFString)
                    SecTrustSetPolicies(trust, policy)
                #if FREEFUSE_PLUGIN_HOST_TESTING
                    if !testAnchors.isEmpty {
                        SecTrustSetAnchorCertificates(trust, testAnchors as CFArray)
                        SecTrustSetAnchorCertificatesOnly(trust, false)
                    }
                #endif
                    var cfError: CFError?
                    let ok = SecTrustEvaluateWithError(trust, &cfError)
                    complete(ok)
                },
                verifyQueue
            )

            parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        }

        let connection = NWConnection(to: .hostPort(host: nwHost, port: port), using: parameters)
        guard attachConnection(connection, to: requestID) else {
            connection.cancel()
            return
        }

        let requestBytes = buildHTTPRequest(
            method: method,
            url: url,
            originalHost: originalHost,
            portNumber: portNumber,
            bodyData: bodyData,
            extraHeaders: headersForHop(requestID: requestID, url: url)
        )

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                connection.send(content: requestBytes, completion: .contentProcessed { [weak self] sendErr in
                    guard let self else { return }
                    if let sendErr {
                        self.finishRequest(
                            id: requestID,
                            response: Response(ok: false, status: 0, body: "", error: "发送请求失败：\(sendErr.localizedDescription)")
                        )
                        return
                    }
                    let parser = StreamingHTTPParser(maxBodyBytes: self.maxResponseBodyBytes)
                    self.receiveLoop(
                        requestID: requestID,
                        connection: connection,
                        parser: parser,
                        method: method,
                        url: url,
                        bodyData: bodyData,
                        redirectCount: redirectCount
                    )
                })
            case .failed(let err):
                self.finishRequest(
                    id: requestID,
                    response: Response(ok: false, status: 0, body: "", error: "网络连接失败：\(err.localizedDescription)")
                )
            case .waiting(let err):
                self.finishRequest(
                    id: requestID,
                    response: Response(ok: false, status: 0, body: "", error: "网络连接受阻：\(err.localizedDescription)")
                )
            default:
                break
            }
        }

        connection.start(queue: networkQueue)
    }

    private func receiveLoop(
        requestID: Int,
        connection: NWConnection,
        parser: StreamingHTTPParser,
        method: String,
        url: URL,
        bodyData: Data?,
        redirectCount: Int
    ) {
        guard isRequestActive(requestID) else {
            connection.cancel()
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            guard self.isRequestActive(requestID) else {
                connection.cancel()
                return
            }

            if let data, !data.isEmpty {
                switch parser.append(data) {
                case .continueReading:
                    if let redirectLocation = parser.redirectLocationIfReady() {
                        connection.cancel()
                        self.handleRedirect(
                            requestID: requestID,
                            statusCode: parser.statusCode,
                            location: redirectLocation,
                            currentURL: url,
                            method: method,
                            bodyData: bodyData,
                            redirectCount: redirectCount
                        )
                        return
                    }
                case .finished:
                    connection.cancel()
                    self.completeFromParser(requestID: requestID, parser: parser)
                    return
                case .error(let message):
                    connection.cancel()
                    self.finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: message))
                    return
                }
            }

            if let error {
                if parser.headersParsed, parser.canFinishOnEOF() {
                    connection.cancel()
                    self.completeFromParser(requestID: requestID, parser: parser)
                } else {
                    connection.cancel()
                    self.finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "读取响应失败：\(error.localizedDescription)"))
                }
                return
            }

            if isComplete {
                connection.cancel()
                if let redirectLocation = parser.redirectLocationIfReady() {
                    self.handleRedirect(
                        requestID: requestID,
                        statusCode: parser.statusCode,
                        location: redirectLocation,
                        currentURL: url,
                        method: method,
                        bodyData: bodyData,
                        redirectCount: redirectCount
                    )
                    return
                }
                if parser.headersParsed {
                    self.completeFromParser(requestID: requestID, parser: parser)
                } else {
                    self.finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "服务器提前关闭连接"))
                }
                return
            }

            self.receiveLoop(
                requestID: requestID,
                connection: connection,
                parser: parser,
                method: method,
                url: url,
                bodyData: bodyData,
                redirectCount: redirectCount
            )
        }
    }

    private func handleRedirect(
        requestID: Int,
        statusCode: Int,
        location: String,
        currentURL: URL,
        method: String,
        bodyData: Data?,
        redirectCount: Int
    ) {
        guard currentURL.scheme?.lowercased() == "https" else {
            finishRequest(id: requestID, response: Response(ok: false, status: statusCode, body: "", error: "局域网请求不允许重定向"))
            return
        }
        let nextHop = redirectCount + 1
        guard nextHop <= maxRedirectHops else {
            finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "重定向次数超过上限（最多 \(maxRedirectHops) 次）"))
            return
        }

        guard let nextURL = URL(string: location, relativeTo: currentURL)?.absoluteURL else {
            finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "无效的重定向地址"))
            return
        }

        guard nextURL.scheme?.lowercased() == "https" else {
            finishRequest(id: requestID, response: Response(ok: false, status: 0, body: "", error: "禁止从 HTTPS 降级重定向到非 HTTPS 地址"))
            return
        }

        let nextMethod: String
        let nextBody: Data?
        if statusCode == 301 || statusCode == 302 || statusCode == 303 {
            nextMethod = "GET"
            nextBody = nil
        } else {
            nextMethod = method
            nextBody = bodyData
        }

        executeHop(
            requestID: requestID,
            method: nextMethod,
            url: nextURL,
            bodyData: nextBody,
            redirectCount: nextHop
        )
    }

    private func completeFromParser(requestID: Int, parser: StreamingHTTPParser) {
        let status = parser.statusCode
        let bodyText = String(data: parser.bodyData, encoding: .utf8) ?? ""
        let ok = (200..<300).contains(status)
        finishRequest(id: requestID, response: Response(ok: ok, status: status, body: bodyText, error: nil, rawBody: parser.bodyData))
    }

    private func buildHTTPRequest(
        method: String,
        url: URL,
        originalHost: String,
        portNumber: Int,
        bodyData: Data?,
        extraHeaders: [String: String]
    ) -> Data {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let rawPath = components?.percentEncodedPath ?? url.path
        let path = rawPath.isEmpty ? "/" : rawPath
        let target: String
        if let query = components?.percentEncodedQuery, !query.isEmpty {
            target = "\(path)?\(query)"
        } else {
            target = path
        }

        let hostHeaderValue: String
        let formattedHost = originalHost.contains(":") ? "[\(originalHost)]" : originalHost
        if portNumber == 443 {
            hostHeaderValue = formattedHost
        } else {
            hostHeaderValue = "\(formattedHost):\(portNumber)"
        }

        var headers = extraHeaders
        if headers["user-agent"] == nil { headers["user-agent"] = "FreeFusePlugin/1.0" }
        headers["host"] = hostHeaderValue
        headers["accept-encoding"] = "identity"
        headers["connection"] = "close"
        if let bodyData {
            if headers["content-type"] == nil { headers["content-type"] = "application/json; charset=utf-8" }
            headers["content-length"] = String(bodyData.count)
        }
        let lines = ["\(method) \(target) HTTP/1.1"] + headers.keys.sorted().compactMap { key in
            headers[key].map { "\(key): \($0)" }
        }
        var data = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if let bodyData {
            data.append(bodyData)
        }
        return data
    }

    static func validatedHeaders(_ values: [String: String]) -> [String: String]? {
        guard values.count <= 24 else { return nil }
        let reserved: Set<String> = [
            "host", "connection", "keep-alive", "content-length", "transfer-encoding", "te", "trailer",
            "upgrade", "expect", "accept-encoding", "proxy-connection", "proxy-authorization"
        ]
        let punctuation = Set("!#$%&'*+-.^_`|~".utf8)
        var result: [String: String] = [:]
        var total = 0
        for (key, value) in values {
            let normalized = key.lowercased()
            guard !key.isEmpty, key.utf8.count <= 64, value.utf8.count <= 4096,
                  key.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                                        (97...122).contains($0) || punctuation.contains($0) }),
                  value.utf8.allSatisfy({ (32...126).contains($0) }),
                  !reserved.contains(normalized), result[normalized] == nil else { return nil }
            total += key.utf8.count + value.utf8.count + 4
            guard total <= 8192 else { return nil }
            result[normalized] = value
        }
        return result
    }

    private func headersForHop(requestID: Int, url: URL) -> [String: String] {
        lock.withLock {
            guard let active = activeRequests[requestID],
                  active.origin.host?.lowercased() == url.host?.lowercased(),
                  (active.origin.port ?? 443) == (url.port ?? 443) else { return [:] }
            return active.headers
        }
    }

    // MARK: - Request State Bookkeeping

    private func isRequestActive(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !cancelled && activeRequests[id] != nil
    }

    private func attachConnection(_ connection: NWConnection, to id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled, let req = activeRequests[id] else { return false }
        req.connection?.cancel()
        req.connection = connection
        return true
    }

    private func finishRequest(id: Int, response: Response) {
        lock.lock()
        guard let req = activeRequests.removeValue(forKey: id) else {
            lock.unlock()
            return
        }
        let shouldComplete = !req.completed
        req.completed = true
        let deadline = req.deadlineWork
        let conn = req.connection
        req.deadlineWork = nil
        req.connection = nil
        lock.unlock()

        deadline?.cancel()
        conn?.cancel()
        if shouldComplete {
            req.completion(response)
        }
    }

    // MARK: - Strict DNS & IP Guard

    struct SSRFRejection: Error, Sendable {
        let message: String
    }

    static func stripBrackets(_ host: String) -> String {
        var s = host
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s.removeFirst()
            s.removeLast()
        }
        return s
    }

    /// 解析全部 IP 记录并严格校验，返回已核准的数值 IP 字面量。
    static func resolveAndValidateHost(_ rawHost: String) -> Result<ResolvedAddress, SSRFRejection> {
        let host = stripBrackets(rawHost).lowercased()
        guard !host.isEmpty else {
            return .failure(SSRFRejection(message: "缺少目标主机"))
        }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".local.") {
            return .failure(SSRFRejection(message: "禁止访问本地域名"))
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &res)
        defer {
            if let res {
                freeaddrinfo(res)
            }
        }
        guard status == 0, let first = res else {
            return .failure(SSRFRejection(message: "域名解析失败"))
        }

        var firstApprovedV4: ResolvedAddress?
        var firstApprovedV6: ResolvedAddress?
        var sawAddress = false
        var cursor: UnsafeMutablePointer<addrinfo>? = first

        while let info = cursor {
            sawAddress = true
            guard let addr = info.pointee.ai_addr else {
                return .failure(SSRFRejection(message: "无效的网络地址记录"))
            }

            switch Int32(info.pointee.ai_family) {
            case AF_INET:
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                let ipv4 = UInt32(bigEndian: sin.sin_addr.s_addr)
                if isBlockedIPv4(ipv4) {
                    return .failure(SSRFRejection(message: "目标解析到受限 IPv4 地址"))
                }
                if firstApprovedV4 == nil {
                    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                        firstApprovedV4 = .ipv4(String(cString: buf))
                    }
                }
            case AF_INET6:
                var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                if isBlockedIPv6(sin6.sin6_addr) {
                    return .failure(SSRFRejection(message: "目标解析到受限 IPv6 地址"))
                }
                if firstApprovedV6 == nil {
                    var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        firstApprovedV6 = .ipv6(String(cString: buf))
                    }
                }
            default:
                return .failure(SSRFRejection(message: "不支持的网络地址族"))
            }

            cursor = info.pointee.ai_next
        }

        guard sawAddress, let chosen = firstApprovedV4 ?? firstApprovedV6 else {
            return .failure(SSRFRejection(message: "未解析到有效网络地址"))
        }
        return .success(chosen)
    }

    static func isBlockedIPv4(_ ip: UInt32) -> Bool {
        // 0.0.0.0/8 (Unspecified / "this" network)
        if (ip & 0xFF00_0000) == 0x0000_0000 { return true }
        // 10.0.0.0/8 (RFC1918)
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        // 100.64.0.0/10 (CGNAT)
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return true }
        // 127.0.0.0/8 (Loopback)
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return true }
        // 169.254.0.0/16 (Link-local)
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return true }
        // 172.16.0.0/12 (RFC1918)
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        // 192.168.0.0/16 (RFC1918)
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        // 224.0.0.0/4 (Multicast) & 240.0.0.0/4 (Reserved / Broadcast)
        if (ip & 0xE000_0000) == 0xE000_0000 { return true }
        return false
    }

    static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        let bytes = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return true }

        // :: (unspecified) & ::1 (loopback)
        let isFirst15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if isFirst15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }

        // ::/96 (deprecated IPv4-compatible IPv6)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return true
        }

        // ::ffff:0:0/96 (IPv4-mapped IPv6 — 严格全段拒绝)
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return true
        }

        // 64:ff9b::/96 (NAT64 well-known prefix)
        if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy({ $0 == 0 }) {
            return true
        }

        // fc00::/7 (ULA)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF { return true }

        return false
    }
}

// MARK: - Streaming HTTP/1.1 Response Parser (Strict 1 MiB Cap)

private final class StreamingHTTPParser {
    enum StepResult {
        case continueReading
        case finished
        case error(String)
    }

    private let maxHeaderBytes = 32 * 1024
    private let maxBodyBytes: Int

    private var headerBuffer = Data()
    private(set) var headersParsed = false
    private(set) var statusCode = 0
    private var headers: [String: String] = [:]
    private var expectedContentLength: Int?
    private var isChunked = false

    private(set) var bodyData = Data()
    private var chunkBuffer = Data()
    private var chunkedFinished = false

    init(maxBodyBytes: Int) {
        self.maxBodyBytes = maxBodyBytes
    }

    func redirectLocationIfReady() -> String? {
        guard headersParsed else { return nil }
        guard statusCode == 301 || statusCode == 302 || statusCode == 303 || statusCode == 307 || statusCode == 308 else {
            return nil
        }
        return headers["location"]
    }

    func canFinishOnEOF() -> Bool {
        if isChunked {
            return chunkedFinished
        }
        if let expected = expectedContentLength {
            return bodyData.count >= expected
        }
        return true
    }

    func append(_ data: Data) -> StepResult {
        if !headersParsed {
            headerBuffer.append(data)
            let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
            guard let range = headerBuffer.range(of: delimiter) else {
                if headerBuffer.count > maxHeaderBytes {
                    return .error("响应头超过大小限制")
                }
                return .continueReading
            }

            let headData = headerBuffer.subdata(in: 0..<range.lowerBound)
            let remainder = headerBuffer.subdata(in: range.upperBound..<headerBuffer.count)
            headerBuffer.removeAll(keepingCapacity: false)

            guard let headString = String(data: headData, encoding: .utf8) ?? String(data: headData, encoding: .isoLatin1) else {
                return .error("响应头解码失败")
            }

            let lines = headString.components(separatedBy: "\r\n")
            guard let statusLine = lines.first else {
                return .error("无效的 HTTP 响应头")
            }
            let parts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let code = Int(parts[1]) else {
                return .error("无效的 HTTP 状态行")
            }
            statusCode = code

            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }

            if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
                isChunked = true
            } else if let clStr = headers["content-length"], let cl = Int(clStr) {
                if cl < 0 {
                    return .error("无效的 Content-Length")
                }
                if cl > maxBodyBytes {
                    return .error("响应体超过 1 MB 限制")
                }
                expectedContentLength = cl
            }

            headersParsed = true

            // 重定向响应直接交由上层处理，不再缓冲响应体
            if redirectLocationIfReady() != nil {
                return .continueReading
            }

            if !remainder.isEmpty {
                return appendBody(remainder)
            }
            if let expected = expectedContentLength, expected == 0 {
                return .finished
            }
            return .continueReading
        }

        return appendBody(data)
    }

    private func appendBody(_ data: Data) -> StepResult {
        if isChunked {
            return appendChunked(data)
        }

        if bodyData.count + data.count > maxBodyBytes {
            bodyData.removeAll(keepingCapacity: false)
            return .error("响应体超过 1 MB 限制")
        }
        bodyData.append(data)

        if let expected = expectedContentLength, bodyData.count >= expected {
            if bodyData.count > expected {
                bodyData = bodyData.prefix(expected)
            }
            return .finished
        }
        return .continueReading
    }

    private func appendChunked(_ data: Data) -> StepResult {
        chunkBuffer.append(data)
        let crlf = Data([0x0D, 0x0A])

        while true {
            guard let sizeLineEnd = chunkBuffer.range(of: crlf) else {
                if chunkBuffer.count > 1024 {
                    return .error("分块传输头异常")
                }
                return .continueReading
            }
            let sizeLineData = chunkBuffer.subdata(in: 0..<sizeLineEnd.lowerBound)
            guard let sizeLine = String(data: sizeLineData, encoding: .ascii) else {
                return .error("分块大小无效")
            }
            let hexPart = sizeLine.split(separator: ";", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(hexPart, radix: 16), chunkSize >= 0 else {
                return .error("分块大小解析失败")
            }

            let dataStart = sizeLineEnd.upperBound
            if chunkSize == 0 {
                chunkedFinished = true
                chunkBuffer.removeAll(keepingCapacity: false)
                return .finished
            }

            if bodyData.count + chunkSize > maxBodyBytes {
                bodyData.removeAll(keepingCapacity: false)
                chunkBuffer.removeAll(keepingCapacity: false)
                return .error("响应体超过 1 MB 限制")
            }

            let requiredEnd = dataStart + chunkSize + 2
            guard chunkBuffer.count >= requiredEnd else {
                return .continueReading
            }

            let chunkBytes = chunkBuffer.subdata(in: dataStart..<(dataStart + chunkSize))
            bodyData.append(chunkBytes)
            chunkBuffer.removeSubrange(0..<requiredEnd)
        }
    }
}
