import CryptoKit
import Darwin
import Foundation
import XCTest

/// 独立插件沙盒进程（`FreeFusePluginHost`）与 DNS-Pinned `NWConnection` HTTPS 安全测试。
final class PluginSandboxTests: XCTestCase {
    private static let repoRoot: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // FuseCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // freefuse
    }()

    private static var compiledHelperURL: URL?
    private static var compiledHTTPSHarnessURL: URL?
    private static var buildTempDir: URL?

    override class func setUp() {
        super.setUp()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("freefuse-plugin-sandbox-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        buildTempDir = dir
    }

    override class func tearDown() {
        if let dir = buildTempDir {
            try? FileManager.default.removeItem(at: dir)
        }
        compiledHelperURL = nil
        compiledHTTPSHarnessURL = nil
        buildTempDir = nil
        super.tearDown()
    }

    // MARK: - Helper Compilation

    private func ensureProductionHelperBinary() throws -> URL {
        if let existing = Self.compiledHelperURL, FileManager.default.isExecutableFile(atPath: existing.path) {
            return existing
        }
        guard let dir = Self.buildTempDir else {
            throw NSError(domain: "PluginSandboxTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Temp dir missing"])
        }
        let output = dir.appendingPathComponent("FreeFusePluginHost")
        let hostDir = Self.repoRoot.appendingPathComponent("App/FreeFusePluginHost")
        let sources = [
            hostDir.appendingPathComponent("IPCProtocol.swift").path,
            hostDir.appendingPathComponent("PinnedHTTPSClient.swift").path,
            hostDir.appendingPathComponent("main.swift").path
        ]
        try compileSwift(sources: sources, output: output, extraFlags: [])
        Self.compiledHelperURL = output
        return output
    }

    private func ensureHTTPSHarnessBinary() throws -> URL {
        if let existing = Self.compiledHTTPSHarnessURL, FileManager.default.isExecutableFile(atPath: existing.path) {
            return existing
        }
        guard let dir = Self.buildTempDir else {
            throw NSError(domain: "PluginSandboxTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Temp dir missing"])
        }
        let harnessSourceDir = dir.appendingPathComponent("harness-src", isDirectory: true)
        try FileManager.default.createDirectory(at: harnessSourceDir, withIntermediateDirectories: true)
        let harnessSource = harnessSourceDir.appendingPathComponent("main.swift")
        let harnessCode = """
        import Foundation
        import Security

        struct HarnessResult: Codable {
            let ok: Bool
            let status: Int
            let bodyLength: Int
            let error: String?
        }

        let args = CommandLine.arguments
        guard args.count >= 5 else {
            fputs("usage: harness <mode> <certDERPath> <port> <host>\\n", stderr)
            exit(2)
        }
        let mode = args[1]
        let certPath = args[2]
        let port = Int(args[3]) ?? 0
        let host = args[4]

        let certData = try Data(contentsOf: URL(fileURLWithPath: certPath))
        guard let cert = SecCertificateCreateWithData(nil, certData as CFData) else {
            fputs("invalid cert\\n", stderr)
            exit(3)
        }

        let client = PinnedHTTPSClient()
        client.testPinnedHostOverrides = [host: .ipv4("127.0.0.1")]
        client.testAnchorCertificates = [cert]

        let encoder = JSONEncoder()

        func runSingle(urlString: String) -> HarnessResult {
            let sem = DispatchSemaphore(value: 0)
            var out = HarnessResult(ok: false, status: 0, bodyLength: 0, error: "no response")
            client.perform(method: "GET", urlString: urlString, body: nil) { resp in
                out = HarnessResult(ok: resp.ok, status: resp.status, bodyLength: resp.body.utf8.count, error: resp.error)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10)
            return out
        }

        switch mode {
        case "ok":
            let r = runSingle(urlString: "https://\\(host):\\(port)/ok")
            print(String(data: try encoder.encode(r), encoding: .utf8)!)
        case "redirect-private":
            let r = runSingle(urlString: "https://\\(host):\\(port)/redirect-private")
            print(String(data: try encoder.encode(r), encoding: .utf8)!)
        case "redirect-http":
            let r = runSingle(urlString: "https://\\(host):\\(port)/redirect-http")
            print(String(data: try encoder.encode(r), encoding: .utf8)!)
        case "oversize":
            let r = runSingle(urlString: "https://\\(host):\\(port)/oversize")
            print(String(data: try encoder.encode(r), encoding: .utf8)!)
        case "concurrency":
            let group = DispatchGroup()
            let lock = NSLock()
            var results: [HarnessResult] = []
            for i in 0..<6 {
                group.enter()
                client.perform(method: "GET", urlString: "https://\\(host):\\(port)/slow?i=\\(i)", body: nil) { resp in
                    lock.lock()
                    results.append(HarnessResult(ok: resp.ok, status: resp.status, bodyLength: resp.body.utf8.count, error: resp.error))
                    lock.unlock()
                    group.leave()
                }
            }
            _ = group.wait(timeout: .now() + 10)
            print(String(data: try encoder.encode(results), encoding: .utf8)!)
        default:
            exit(4)
        }
        """
        try harnessCode.write(to: harnessSource, atomically: true, encoding: .utf8)

        let output = dir.appendingPathComponent("PinnedHTTPSHarness")
        let hostDir = Self.repoRoot.appendingPathComponent("App/FreeFusePluginHost")
        let sources = [
            hostDir.appendingPathComponent("IPCProtocol.swift").path,
            hostDir.appendingPathComponent("PinnedHTTPSClient.swift").path,
            harnessSource.path
        ]
        try compileSwift(sources: sources, output: output, extraFlags: ["-DFREEFUSE_PLUGIN_HOST_TESTING"])
        Self.compiledHTTPSHarnessURL = output
        return output
    }

    private func compileSwift(sources: [String], output: URL, extraFlags: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/swiftc")
        proc.arguments = [
            "-O",
            "-o", output.path
        ] + extraFlags + sources + [
            "-framework", "Foundation",
            "-framework", "JavaScriptCore",
            "-framework", "Network",
            "-framework", "Security"
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "PluginSandboxTests", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "swiftc failed: \(errText)"
            ])
        }
    }

    // MARK: - 1. Infinite Loop SIGKILL <= 600ms

    func testInfiniteLoopKilledWithSIGKILLWithin600ms() throws {
        let helperURL = try ensureProductionHelperBinary()

        let proc = Process()
        proc.executableURL = helperURL
        proc.environment = [:]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        try proc.run()
        let pid = proc.processIdentifier
        defer {
            if proc.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
        }

        // 构造死循环脚本并通过 stdin JSON 下发
        let scriptBase64 = Data("while (true) {}".utf8).base64EncodedString()
        let initJSON: [String: Any] = [
            "initialize": [
                "_0": [
                    "pluginID": "evil-loop",
                    "instanceID": UUID().uuidString,
                    "entryName": "main.js",
                    "scriptBase64": scriptBase64,
                    "approvedPermissions": ["playback.read"],
                    "initialSnapshot": [
                        "isPlaying": false,
                        "position": 0,
                        "duration": 0,
                        "rate": 1,
                        "volume": 1,
                        "title": "",
                        "audioTracks": [],
                        "subtitleTracks": []
                    ],
                    "initialPreferences": [:]
                ]
            ]
        ]
        var line = try JSONSerialization.data(withJSONObject: initJSON)
        line.append(0x0A)

        let startNs = DispatchTime.now().uptimeNanoseconds
        try inPipe.fileHandleForWriting.write(contentsOf: line)

        // 模拟宿主 500ms 看门狗：terminate() + 50ms SIGKILL
        let watchdogQueue = DispatchQueue(label: "test.watchdog")
        watchdogQueue.asyncAfter(deadline: .now() + .milliseconds(500)) {
            if proc.isRunning {
                proc.terminate()
            }
            watchdogQueue.asyncAfter(deadline: .now() + .milliseconds(50)) {
                if proc.isRunning || Darwin.kill(pid, 0) == 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }

        proc.waitUntilExit()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0

        XCTAssertEqual(proc.terminationReason, .uncaughtSignal, "死循环子进程应由信号强制终止")
        XCTAssertEqual(proc.terminationStatus, SIGKILL, "死循环忽略/阻塞 SIGTERM 时应由 SIGKILL 强杀")
        XCTAssertLessThanOrEqual(elapsedMs, 600.0, "死循环子进程应在 <=600ms 内被 SIGKILL 强杀，实际耗时 \(elapsedMs) ms")
    }

    // MARK: - 2. SSRF Block: 127.0.0.1 & ::ffff:127.0.0.1 & Private Ranges

    func testSSRFBlocksLoopbackAndIPv4MappedIPv6() throws {
        let helperURL = try ensureProductionHelperBinary()

        let script = """
        var targets = [
          "https://127.0.0.1:443/",
          "https://[::ffff:127.0.0.1]:443/",
          "https://10.0.0.1:443/",
          "https://169.254.169.254/latest/meta-data/",
          "https://[fc00::1]:443/"
        ];
        targets.forEach(function(u) {
          ff.http.get(u, function(res) {
            ff.console.log("SSRF_RES|" + u + "|" + res.ok + "|" + res.status + "|" + (res.error || ""));
          });
        });
        """

        let events = try runHelperAndCollectLogs(
            helperURL: helperURL,
            scriptData: Data(script.utf8),
            permissions: ["network"],
            expectedLogCount: 5,
            timeoutSeconds: 5
        )

        let ssrfLogs = events.filter { $0.hasPrefix("SSRF_RES|") }
        XCTAssertEqual(ssrfLogs.count, 5, "应收到全部 5 个 SSRF 拦截回调，实际：\(ssrfLogs)")
        for line in ssrfLogs {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            XCTAssertGreaterThanOrEqual(parts.count, 5)
            XCTAssertEqual(parts[2], "false", "受限目标必须被拦截：\(line)")
            XCTAssertEqual(parts[3], "0", "被拦截请求状态码应为 0：\(line)")
            XCTAssertTrue(parts[4].contains("禁止访问"), "应返回明确 SSRF 拦截信息：\(line)")
        }
    }

    // MARK: - 3. Redirect to Private IP, >1MiB Streaming Truncation, >4 Concurrency Rejection

    func testRedirectToPrivateNetworkAndOversizeAndConcurrency() throws {
        let harnessURL = try ensureHTTPSHarnessBinary()
        let server = try LocalTestTLSServer(hostname: "test-origin.freefuse.invalid")
        defer { server.stop() }

        // 3a. 正常 HTTPS 请求通过（验证 SNI + SecPolicyCreateSSL + Pinned IP 工作正常）
        let okOutput = try runHarness(harnessURL, args: ["ok", server.certDERURL.path, "\(server.port)", server.hostname])
        let okRes = try JSONDecoder().decode(HarnessResult.self, from: okOutput)
        XCTAssertTrue(okRes.ok, "合法 pinned HTTPS 请求应成功，error=\(okRes.error ?? "nil")")
        XCTAssertEqual(okRes.status, 200)

        // 3b. 重定向到私网（127.0.0.1）被拦截
        let redirPrivOut = try runHarness(harnessURL, args: ["redirect-private", server.certDERURL.path, "\(server.port)", server.hostname])
        let redirPrivRes = try JSONDecoder().decode(HarnessResult.self, from: redirPrivOut)
        XCTAssertFalse(redirPrivRes.ok, "重定向到 127.0.0.1 必须被拦截")
        XCTAssertTrue(redirPrivRes.error?.contains("禁止访问") == true, "应明确拦截私网重定向，实际：\(redirPrivRes.error ?? "nil")")

        // 3c. HTTPS 降级重定向到 HTTP 被拦截
        let redirHTTPOut = try runHarness(harnessURL, args: ["redirect-http", server.certDERURL.path, "\(server.port)", server.hostname])
        let redirHTTPRes = try JSONDecoder().decode(HarnessResult.self, from: redirHTTPOut)
        XCTAssertFalse(redirHTTPRes.ok, "降级重定向到 HTTP 必须被拦截")
        XCTAssertTrue(redirHTTPRes.error?.contains("降级") == true, "实际：\(redirHTTPRes.error ?? "nil")")

        // 3d. >1 MiB 流式响应截断并拒绝
        let oversizeOut = try runHarness(harnessURL, args: ["oversize", server.certDERURL.path, "\(server.port)", server.hostname])
        let oversizeRes = try JSONDecoder().decode(HarnessResult.self, from: oversizeOut)
        XCTAssertFalse(oversizeRes.ok, "超过 1 MiB 的响应体必须流式截断并拒绝")
        XCTAssertEqual(oversizeRes.bodyLength, 0, "截断后不应返回超限响应体")
        XCTAssertTrue(oversizeRes.error?.contains("1 MB") == true, "实际：\(oversizeRes.error ?? "nil")")

        // 3e. >4 并发请求拒绝
        let concOut = try runHarness(harnessURL, args: ["concurrency", server.certDERURL.path, "\(server.port)", server.hostname])
        let concRes = try JSONDecoder().decode([HarnessResult].self, from: concOut)
        XCTAssertEqual(concRes.count, 6)
        let rejected = concRes.filter { !$0.ok && ($0.error?.contains("并发网络请求已达上限") == true) }
        let succeeded = concRes.filter { $0.ok && $0.status == 200 }
        XCTAssertEqual(rejected.count, 2, "6 个并发请求中应有 2 个超过上限被立即拒绝，实际：\(concRes)")
        XCTAssertEqual(succeeded.count, 4, "前 4 个并发请求应正常完成，实际：\(concRes)")
    }

    // MARK: - 4. Single-Read Verified Script Bytes (Eliminates TOCTOU) & Independent Screenshot Permission

    func testSingleReadVerifiedScriptBytesAndIndependentScreenshotPermission() throws {
        let helperURL = try ensureProductionHelperBinary()
        guard let dir = Self.buildTempDir else {
            XCTFail("Temp dir missing")
            return
        }

        let scriptURL = dir.appendingPathComponent("toctou-entry.js")
        let originalScript = """
        ff.console.log("VERIFIED_ORIGINAL_BYTES");
        ff.core.snapshot();
        """
        try originalScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        // 宿主一次性读取脚本字节并校验 SHA-256
        let verifiedBytes = try Data(contentsOf: scriptURL)
        let verifiedSHA = SHA256.hash(data: verifiedBytes).map { String(format: "%02x", $0) }.joined()
        XCTAssertFalse(verifiedSHA.isEmpty)

        // 校验完成后立刻篡改并删除磁盘文件（模拟 TOCTOU 攻击）
        try "ff.console.log('TAMPERED_DISK_SCRIPT');".write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(at: scriptURL)

        // 仅授予 playback.control（不授予 screenshot），传入一次性校验字节
        let logs = try runHelperAndCollectLogs(
            helperURL: helperURL,
            scriptData: verifiedBytes,
            permissions: ["playback.read", "playback.control"],
            expectedLogCount: 2,
            timeoutSeconds: 4
        )

        XCTAssertTrue(logs.contains("VERIFIED_ORIGINAL_BYTES"), "子进程必须执行宿主传入的已校验字节，实际日志：\(logs)")
        XCTAssertFalse(logs.contains("TAMPERED_DISK_SCRIPT"), "子进程绝不可二次读盘")
        XCTAssertTrue(
            logs.contains(where: { $0.contains("screenshot") }),
            "仅有 playback.control 时调用 ff.core.snapshot() 必须因缺少独立 screenshot 权限被拒绝，实际日志：\(logs)"
        )
    }

    // MARK: - Test Helpers

    private struct HarnessResult: Codable {
        let ok: Bool
        let status: Int
        let bodyLength: Int
        let error: String?
    }

    private func runHarness(_ harnessURL: URL, args: [String]) throws -> Data {
        let proc = Process()
        proc.executableURL = harnessURL
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        if proc.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "PluginSandboxTests", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "Harness failed: \(errText)"
            ])
        }
        return outData
    }

    private func runHelperAndCollectLogs(
        helperURL: URL,
        scriptData: Data,
        permissions: [String],
        expectedLogCount: Int,
        timeoutSeconds: TimeInterval
    ) throws -> [String] {
        let proc = Process()
        proc.executableURL = helperURL
        proc.environment = [:]
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let lock = NSLock()
        var logs: [String] = []
        var buffer = Data()
        let sem = DispatchSemaphore(value: 0)
        var signaled = false

        outPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            lock.lock()
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<nl)
                buffer.removeSubrange(0...nl)
                if let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                   let logWrap = obj["log"] as? [String: Any],
                   let payload = logWrap["_0"] as? [String: Any],
                   let msg = payload["message"] as? String {
                    logs.append(msg)
                    if logs.count >= expectedLogCount && !signaled {
                        signaled = true
                        sem.signal()
                    }
                }
            }
            lock.unlock()
        }

        try proc.run()
        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if proc.isRunning {
                proc.terminate()
                _ = Darwin.kill(proc.processIdentifier, SIGKILL)
            }
            proc.waitUntilExit()
        }

        let initJSON: [String: Any] = [
            "initialize": [
                "_0": [
                    "pluginID": "test-plugin",
                    "instanceID": UUID().uuidString,
                    "entryName": "main.js",
                    "scriptBase64": scriptData.base64EncodedString(),
                    "approvedPermissions": permissions,
                    "initialSnapshot": [
                        "isPlaying": false,
                        "position": 0,
                        "duration": 0,
                        "rate": 1,
                        "volume": 1,
                        "title": "Test",
                        "audioTracks": [],
                        "subtitleTracks": []
                    ],
                    "initialPreferences": [:]
                ]
            ]
        ]
        var line = try JSONSerialization.data(withJSONObject: initJSON)
        line.append(0x0A)
        try inPipe.fileHandleForWriting.write(contentsOf: line)

        _ = sem.wait(timeout: .now() + timeoutSeconds)
        lock.lock()
        let result = logs
        lock.unlock()
        return result
    }
}

/// 仅供单元测试使用的本地自签 TLS 服务器（Python 3 标准库实现，仅监听 127.0.0.1 随机端口）。
private final class LocalTestTLSServer {
    let hostname: String
    let port: Int
    let certDERURL: URL
    private let tempDir: URL
    private let process: Process

    init(hostname: String) throws {
        self.hostname = hostname
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("freefuse-tls-server-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDir = dir

        let keyURL = dir.appendingPathComponent("server.key")
        let certPEMURL = dir.appendingPathComponent("server.crt")
        let certDERURL = dir.appendingPathComponent("server.der")
        self.certDERURL = certDERURL

        // 使用 openssl 生成包含 SAN=DNS:<hostname> 与 serverAuth EKU 的自签证书
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        gen.arguments = [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path,
            "-out", certPEMURL.path,
            "-days", "1",
            "-subj", "/CN=\(hostname)",
            "-addext", "basicConstraints=critical,CA:TRUE",
            "-addext", "keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign",
            "-addext", "extendedKeyUsage=serverAuth",
            "-addext", "subjectAltName=DNS:\(hostname)"
        ]
        gen.standardError = Pipe()
        try gen.run()
        gen.waitUntilExit()
        guard gen.terminationStatus == 0 else {
            throw NSError(domain: "LocalTestTLSServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "openssl cert gen failed"])
        }

        let conv = Process()
        conv.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        conv.arguments = ["x509", "-in", certPEMURL.path, "-outform", "DER", "-out", certDERURL.path]
        conv.standardError = Pipe()
        try conv.run()
        conv.waitUntilExit()
        guard conv.terminationStatus == 0 else {
            throw NSError(domain: "LocalTestTLSServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "openssl DER conversion failed"])
        }

        let serverPy = dir.appendingPathComponent("server.py")
        let pyScript = """
        import http.server, socketserver, ssl, sys, time

        cert_path = sys.argv[1]
        key_path = sys.argv[2]

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, format, *args):
                pass
            def do_GET(self):
                if self.path.startswith("/ok"):
                    body = b'{"ok":true}'
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith("/redirect-private"):
                    self.send_response(302)
                    self.send_header("Location", f"https://127.0.0.1:{self.server.server_port}/ok")
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                elif self.path.startswith("/redirect-http"):
                    self.send_response(302)
                    self.send_header("Location", f"http://example.com/ok")
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()
                elif self.path.startswith("/oversize"):
                    # 使用无 Content-Length 的流式发送 >1.2 MiB，验证客户端流式截断
                    self.send_response(200)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    chunk = b"A" * 32768
                    try:
                        for _ in range(40):
                            self.wfile.write(chunk)
                            self.wfile.flush()
                    except Exception:
                        pass
                elif self.path.startswith("/slow"):
                    time.sleep(0.35)
                    body = b'{"slow":true}'
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.send_header("Connection", "close")
                    self.end_headers()

        class ThreadingHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
            daemon_threads = True

        httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
        print(httpd.server_port, flush=True)
        httpd.serve_forever()
        """
        try pyScript.write(to: serverPy, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [serverPy.path, certPEMURL.path, keyURL.path]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        self.process = proc

        // 读取服务器输出的绑定端口
        var portLine = Data()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let chunk = outPipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            portLine.append(chunk)
            if portLine.contains(0x0A) { break }
        }
        let portStr = String(data: portLine, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let parsedPort = Int(portStr), parsedPort > 0 else {
            proc.terminate()
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw NSError(domain: "LocalTestTLSServer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to start TLS server: \(errText)"])
        }
        self.port = parsedPort
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            _ = Darwin.kill(process.processIdentifier, SIGKILL)
        }
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: tempDir)
    }
}
