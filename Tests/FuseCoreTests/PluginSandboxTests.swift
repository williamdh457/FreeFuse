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
        compiledIPCGuardHarnessURL = nil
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
        case "binary":
            let sem = DispatchSemaphore(value: 0)
            client.perform(method: "GET", urlString: "https://\\(host):\\(port)/binary", body: nil,
                           headers: ["X-FreeFuse-Test": "binary-fixture"]) { response in
                if response.ok && response.status == 200, let data = response.rawBody {
                    print(data.base64EncodedString())
                }
                sem.signal()
            }
            guard sem.wait(timeout: .now() + 10) == .success else { exit(4) }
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
        case "dns-quota":
            let shortClient = PinnedHTTPSClient(
                maxConcurrentRequests: 4,
                maxConcurrentDNSLookups: 4,
                requestTimeoutSeconds: 0.15
            )
            shortClient.testAnchorCertificates = [cert]
            let releaseDNS = DispatchSemaphore(value: 0)
            let gateLock = NSLock()
            var shouldBlock = true
            shortClient.testDNSResolverOverride = { _ in
                gateLock.lock()
                let block = shouldBlock
                gateLock.unlock()
                if block {
                    _ = releaseDNS.wait(timeout: .now() + 3)
                }
                return .success(.ipv4("127.0.0.1"))
            }

            let timeoutGroup = DispatchGroup()
            let lock = NSLock()
            var timedOutCount = 0
            for i in 0..<4 {
                timeoutGroup.enter()
                shortClient.perform(method: "GET", urlString: "https://\\(host):\\(port)/ok?i=\\(i)", body: nil) { resp in
                    lock.lock()
                    if !resp.ok && (resp.error?.contains("超时") == true) {
                        timedOutCount += 1
                    }
                    lock.unlock()
                    timeoutGroup.leave()
                }
            }
            _ = timeoutGroup.wait(timeout: .now() + 5)

            // 此时 4 个 HTTP 请求均已超时释放 activeRequests，但 4 个同步 DNS 块仍在阻塞中
            let fifthSem = DispatchSemaphore(value: 0)
            var fifthResult = HarnessResult(ok: false, status: 0, bodyLength: 0, error: "no response")
            shortClient.perform(method: "GET", urlString: "https://\\(host):\\(port)/ok?i=5", body: nil) { resp in
                fifthResult = HarnessResult(ok: resp.ok, status: resp.status, bodyLength: resp.body.utf8.count, error: resp.error)
                fifthSem.signal()
            }
            _ = fifthSem.wait(timeout: .now() + 3)

            // 放行前 4 个阻塞的 DNS 工作块，等待其退出并释放 dnsSemaphore
            gateLock.lock()
            shouldBlock = false
            gateLock.unlock()
            for _ in 0..<4 { releaseDNS.signal() }
            Thread.sleep(forTimeInterval: 0.15)

            // 释放后第 6 个请求应能成功获取 DNS 槽并完成请求
            let sixthSem = DispatchSemaphore(value: 0)
            var sixthResult = HarnessResult(ok: false, status: 0, bodyLength: 0, error: "no response")
            shortClient.perform(method: "GET", urlString: "https://\\(host):\\(port)/ok?i=6", body: nil) { resp in
                sixthResult = HarnessResult(ok: resp.ok, status: resp.status, bodyLength: resp.body.utf8.count, error: resp.error)
                sixthSem.signal()
            }
            _ = sixthSem.wait(timeout: .now() + 5)

            struct DNSQuotaReport: Codable {
                let timedOutCount: Int
                let fifth: HarnessResult
                let sixth: HarnessResult
            }
            let report = DNSQuotaReport(timedOutCount: timedOutCount, fifth: fifthResult, sixth: sixthResult)
            print(String(data: try encoder.encode(report), encoding: .utf8)!)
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

        // 模拟宿主 500ms 看门狗：terminationHandler 置 hasExited + terminate() + 50ms 仅检查 !hasExited && isRunning
        let exitLock = NSLock()
        var hasExited = false
        proc.terminationHandler = { _ in
            exitLock.lock()
            hasExited = true
            exitLock.unlock()
        }
        let watchdogQueue = DispatchQueue(label: "test.watchdog")
        watchdogQueue.asyncAfter(deadline: .now() + .milliseconds(500)) {
            if proc.isRunning {
                proc.terminate()
            }
            watchdogQueue.asyncAfter(deadline: .now() + .milliseconds(50)) {
                exitLock.lock()
                let exited = hasExited
                exitLock.unlock()
                if !exited && proc.isRunning {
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

    func testCustomHTTPSHeaderAndBinaryResponse() throws {
        let harnessURL = try ensureHTTPSHarnessBinary()
        let server = try LocalTestTLSServer(hostname: "test-origin.freefuse.invalid")
        defer { server.stop() }
        let output = try runHarness(harnessURL, args: ["binary", server.certDERURL.path, "\(server.port)", server.hostname])
        let base64 = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(Data(base64Encoded: base64), Data([0x00, 0xff, 0x89]))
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

    // MARK: - 5. PlaybackEpoch Rejects Stale Movie Control Commands (Same-Window Switch)

    func testPlaybackEpochRejectsStaleMovieControlCommand() throws {
        let helperURL = try ensureProductionHelperBinary()
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()

        let sessionID = UUID()
        let epochMovieA = UUID()
        let epochMovieB = UUID()
        let instanceID = UUID().uuidString

        let script = """
        ff.event.on("fileLoaded", function(info) {
          if (info && info.movie === "A") {
            setTimeout(function() {
              ff.core.seek(42);
            }, 90);
          } else if (info && info.movie === "B") {
            ff.core.setRate(1.5);
          }
        });
        """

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
        var controlPayloads: [[String: Any]] = []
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
                   let ctrlWrap = obj["control"] as? [String: Any],
                   let payload = ctrlWrap["_0"] as? [String: Any] {
                    controlPayloads.append(payload)
                    if controlPayloads.count >= 2 && !signaled {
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

        func sendJSON(_ obj: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: obj)
            line.append(0x0A)
            try inPipe.fileHandleForWriting.write(contentsOf: line)
        }

        // 1. 初始化并加载影片 A（sessionID + epochMovieA）
        try sendJSON([
            "initialize": [
                "_0": [
                    "pluginID": "epoch-test",
                    "instanceID": instanceID,
                    "entryName": "main.js",
                    "scriptBase64": Data(script.utf8).base64EncodedString(),
                    "approvedPermissions": ["playback.read", "playback.control"],
                    "initialSnapshot": [
                        "isPlaying": true,
                        "position": 0,
                        "duration": 100,
                        "rate": 1,
                        "volume": 1,
                        "title": "Movie A",
                        "playbackEpoch": epochMovieA.uuidString,
                        "audioTracks": [],
                        "subtitleTracks": []
                    ],
                    "initialSessionID": sessionID.uuidString,
                    "initialPlaybackEpoch": epochMovieA.uuidString,
                    "initialWindowID": 101,
                    "initialPreferences": [:]
                ]
            ]
        ])

        try sendJSON([
            "dispatchEvent": [
                "_0": [
                    "seq": 1,
                    "name": "fileLoaded",
                    "sessionID": sessionID.uuidString,
                    "playbackEpoch": epochMovieA.uuidString,
                    "windowID": 101,
                    "payload": ["movie": "A"]
                ]
            ]
        ])

        // 2. 同窗口立即切换至影片 B（同一 sessionID，新 playbackEpoch = epochMovieB）
        Thread.sleep(forTimeInterval: 0.02)
        try sendJSON([
            "updateSnapshot": [
                "_0": [
                    "sessionID": sessionID.uuidString,
                    "playbackEpoch": epochMovieB.uuidString,
                    "windowID": 101,
                    "snapshot": [
                        "isPlaying": true,
                        "position": 0,
                        "duration": 200,
                        "rate": 1,
                        "volume": 1,
                        "title": "Movie B",
                        "playbackEpoch": epochMovieB.uuidString,
                        "audioTracks": [],
                        "subtitleTracks": []
                    ]
                ]
            ]
        ])

        // 3. 触发影片 B 的 fileLoaded（应产生携带 epochMovieB 的 setRate(1.5)）
        try sendJSON([
            "dispatchEvent": [
                "_0": [
                    "seq": 2,
                    "name": "fileLoaded",
                    "sessionID": sessionID.uuidString,
                    "playbackEpoch": epochMovieB.uuidString,
                    "windowID": 101,
                    "payload": ["movie": "B"]
                ]
            ]
        ])

        _ = sem.wait(timeout: .now() + 4)

        lock.lock()
        let captured = controlPayloads
        lock.unlock()

        XCTAssertEqual(captured.count, 2, "应收到影片 B 的 setRate 与影片 A 延迟定时器发出的 seek，实际：\(captured)")

        let seekCmd = captured.first { ($0["action"] as? [String: Any])?["seek"] != nil }
        let rateCmd = captured.first { ($0["action"] as? [String: Any])?["setRate"] != nil }
        XCTAssertNotNil(seekCmd, "影片 A 的延迟定时器应发出 seek 命令")
        XCTAssertNotNil(rateCmd, "影片 B 应发出 setRate 命令")

        // 验证 Helper 回传的 playbackEpoch 严格保留了各自触发时的代次
        let seekEpoch = seekCmd?["playbackEpoch"] as? String
        let rateEpoch = rateCmd?["playbackEpoch"] as? String
        XCTAssertEqual(seekEpoch, epochMovieA.uuidString, "旧影片 A 定时器命令必须携带旧代次 epochMovieA")
        XCTAssertEqual(rateEpoch, epochMovieB.uuidString, "新影片 B 命令必须携带新代次 epochMovieB")

        // 通过共享生产门控 PluginPlaybackSessionGate 校验：当前活跃代次为 epochMovieB
        let staleOut = try runHarness(gateHarnessURL, args: ["epoch", seekEpoch ?? "nil", epochMovieB.uuidString])
        let staleDecision = String(data: staleOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(staleDecision, "rejectStaleEpoch", "旧影片 A 的控制命令在换片后必须被宿主拒绝且不执行")

        let freshOut = try runHarness(gateHarnessURL, args: ["epoch", rateEpoch ?? "nil", epochMovieB.uuidString])
        let freshDecision = String(data: freshOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(freshDecision, "allow", "当前影片 B 的控制命令应被宿主放行")

        let closedOut = try runHarness(gateHarnessURL, args: ["epoch", rateEpoch ?? "nil", "nil"])
        let closedDecision = String(data: closedOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(closedDecision, "rejectSessionNotFound", "窗口关闭后会话不存在时必须拒绝控制命令")
    }

    // MARK: - 6. Helper-Side IPC Rate Limiting (Logs / Controls / Preferences)

    func testHelperIPCSenderThrottlingForLogsAndControls() throws {
        let helperURL = try ensureProductionHelperBinary()

        let script = """
        for (var i = 0; i < 150; i++) {
          ff.console.log("spam-log-" + i);
          ff.core.setRate(1.25);
          ff.preferences.set("k" + i, i);
        }
        """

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
        var logMessages: [String] = []
        var controlCount = 0
        var prefCount = 0
        var initialized = false
        var buffer = Data()
        let initSem = DispatchSemaphore(value: 0)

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
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                if let logWrap = obj["log"] as? [String: Any],
                   let payload = logWrap["_0"] as? [String: Any],
                   let msg = payload["message"] as? String {
                    logMessages.append(msg)
                } else if obj["control"] != nil {
                    controlCount += 1
                } else if obj["setPreference"] != nil {
                    prefCount += 1
                } else if obj["initialized"] != nil && !initialized {
                    initialized = true
                    initSem.signal()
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
                    "pluginID": "flood-test",
                    "instanceID": UUID().uuidString,
                    "entryName": "main.js",
                    "scriptBase64": Data(script.utf8).base64EncodedString(),
                    "approvedPermissions": ["playback.read", "playback.control", "preferences"],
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
                    "initialSessionID": UUID().uuidString,
                    "initialPlaybackEpoch": UUID().uuidString,
                    "initialWindowID": 1,
                    "initialPreferences": [:]
                ]
            ]
        ]
        var line = try JSONSerialization.data(withJSONObject: initJSON)
        line.append(0x0A)
        try inPipe.fileHandleForWriting.write(contentsOf: line)

        XCTAssertEqual(initSem.wait(timeout: .now() + 4), .success, "刷屏脚本仍应正常完成初始化且不丢弃 initialized 事件")
        Thread.sleep(forTimeInterval: 0.05)

        lock.lock()
        let finalLogs = logMessages
        let finalControls = controlCount
        let finalPrefs = prefCount
        lock.unlock()

        XCTAssertLessThanOrEqual(finalLogs.count, 35, "150 条高频日志必须被 Helper 发送端令牌桶限流，实际发出 \(finalLogs.count) 条")
        XCTAssertLessThanOrEqual(finalControls, 25, "150 条高频控制命令必须被 Helper 发送端令牌桶限流，实际发出 \(finalControls) 条")
        XCTAssertLessThanOrEqual(finalPrefs, 25, "150 条高频偏好写入必须被 Helper 发送端令牌桶限流，实际发出 \(finalPrefs) 条")
        XCTAssertTrue(finalLogs.contains(where: { $0.contains("日志输出过快") }), "应发出日志限流告警")
        XCTAssertTrue(finalLogs.contains(where: { $0.contains("控制命令发送过快") }), "应发出控制命令限流告警")
        XCTAssertTrue(finalLogs.contains(where: { $0.contains("偏好写入过快") }), "应发出偏好写入限流告警")
    }

    // MARK: - 7. hasExited Safe Force-Kill (No kill(pid, 0) PID Reuse Risk)

    func testHasExitedPreventsDelayedSIGKILLAfterProcessExit() throws {
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()

        // 7a. 已正常退出子进程：hasExited == true，延迟分支绝不发送 SIGKILL（避免误杀复用 PID 的其他进程）
        let exitedOut = try runHarness(gateHarnessURL, args: ["exit-guard-exited"])
        let exitedResult = String(data: exitedOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(exitedResult, "killCount=0,hasExited=true", "子进程退出后绝不可触发延迟 SIGKILL，实际：\(exitedResult ?? "nil")")

        // 7b. 忽略 SIGTERM 的活跃子进程：!hasExited && isRunning，延迟分支正确触发 SIGKILL
        let stuckOut = try runHarness(gateHarnessURL, args: ["exit-guard-stuck"])
        let stuckResult = String(data: stuckOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(stuckResult, "killCount=1,sigkill=true,hasExited=true", "忽略 SIGTERM 的子进程应被安全 SIGKILL，实际：\(stuckResult ?? "nil")")
    }

    // MARK: - 8. Independent DNS Quota Does Not Leak on HTTP Timeout

    func testIndependentDNSQuotaDoesNotLeakOnHTTPTimeout() throws {
        let harnessURL = try ensureHTTPSHarnessBinary()
        let server = try LocalTestTLSServer(hostname: "test-origin.freefuse.invalid")
        defer { server.stop() }

        let out = try runHarness(harnessURL, args: ["dns-quota", server.certDERURL.path, "\(server.port)", server.hostname])
        struct DNSQuotaReport: Codable {
            let timedOutCount: Int
            let fifth: HarnessResult
            let sixth: HarnessResult
        }
        let report = try JSONDecoder().decode(DNSQuotaReport.self, from: out)
        XCTAssertEqual(report.timedOutCount, 4, "前 4 个阻塞 DNS 的请求应因 HTTP 超时结束")
        XCTAssertFalse(report.fifth.ok, "在 4 个同步 DNS 工作块尚未真正退出前，第 5 个请求必须被独立 DNS 配额拒绝")
        XCTAssertTrue(
            report.fifth.error?.contains("DNS 解析并发已达上限") == true,
            "第 5 个请求应返回 DNS 配额上限错误，实际：\(report.fifth.error ?? "nil")"
        )
        XCTAssertTrue(report.sixth.ok && report.sixth.status == 200, "前 4 个 DNS 工作块退出并释放信号量后，第 6 个请求应恢复成功，实际：\(report.sixth)")
    }

    // MARK: - 9. Stale expectedEpoch Event Emission Dropped

    func testStaleExpectedEpochEventIsDropped() throws {
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()
        let epochA = UUID().uuidString
        let epochB = UUID().uuidString

        // 9a. 当前活跃会话且 expectedEpoch == player.playbackEpoch -> 放行
        let matchOut = try runHarness(gateHarnessURL, args: ["emit-gate", epochB, epochB, epochB, "true"])
        let matchDecision = String(data: matchOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(matchDecision, "emit", "匹配当前活跃代次的事件应放行")

        // 9b. 换片后旧异步任务携带旧 expectedEpoch(epochA) != player.playbackEpoch(epochB) -> 丢弃
        let staleOut = try runHarness(gateHarnessURL, args: ["emit-gate", epochA, epochB, epochB, "true"])
        let staleDecision = String(data: staleOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(staleDecision, "drop", "过时 expectedEpoch 事件必须在生产端直接丢弃")

        // 9c. 会话已关闭/注销（isSessionActive == false）-> 丢弃
        let closedOut = try runHarness(gateHarnessURL, args: ["emit-gate", epochB, epochB, "nil", "false"])
        let closedDecision = String(data: closedOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(closedDecision, "drop", "非活跃会话的带 expectedEpoch 事件必须直接丢弃")

        // 9d. 注册会话代次与 expectedEpoch 不一致 -> 丢弃
        let mismatchRegOut = try runHarness(gateHarnessURL, args: ["emit-gate", epochA, epochA, epochB, "true"])
        let mismatchRegDecision = String(data: mismatchRegOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(mismatchRegDecision, "drop", "注册会话代次不一致的事件必须直接丢弃")

        // 9e. 兼容旧调用（expectedEpoch == nil）-> 放行
        let legacyOut = try runHarness(gateHarnessURL, args: ["emit-gate", "nil", epochB, epochB, "true"])
        let legacyDecision = String(data: legacyOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(legacyDecision, "emit", "未指定 expectedEpoch 的兼容调用应正常放行")
    }

    // MARK: - 10. Cross-Event Low-Frequency Sliding Window Circuit Breaker

    func testCrossEventSlidingWindowCircuitBreaker() throws {
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()
        let out = try runHarness(gateHarnessURL, args: ["loop-breaker"])
        struct LoopBreakerReport: Codable {
            let firstFiveTripped: [Bool]
            let sixthWithin3sTripped: Bool
            let afterWindowSlideTripped: Bool
            let seekIsPlaybackControl: Bool
            let osdIsPlaybackControl: Bool
            let screenshotIsPlaybackControl: Bool
        }
        let report = try JSONDecoder().decode(LoopBreakerReport.self, from: out)
        XCTAssertEqual(report.firstFiveTripped, [false, false, false, false, false], "3 秒滑动窗口内前 5 次 seek/播放控制不应触发熔断")
        XCTAssertTrue(report.sixthWithin3sTripped, "3 秒滑动窗口内第 6 次低频 seek/播放控制必须触发自动熔断")
        XCTAssertFalse(report.afterWindowSlideTripped, "窗口滑出超过 3 秒后新的正常播放控制不应误触发熔断")
        XCTAssertTrue(report.seekIsPlaybackControl, "seek 必须计入播放控制回路抑制")
        XCTAssertFalse(report.osdIsPlaybackControl, "showOSD 不应计入播放控制回路抑制")
        XCTAssertFalse(report.screenshotIsPlaybackControl, "screenshot 不应计入播放控制回路抑制")
    }

    // MARK: - 11. Log instanceID Isolation

    func testLogInstanceIDIsolation() throws {
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()
        let instanceA = UUID().uuidString
        let instanceB = UUID().uuidString

        // 11a. 当前活跃实例 instanceA 上报日志 -> 接受
        let activeAOut = try runHarness(gateHarnessURL, args: ["log-isolation", instanceA, instanceA])
        let activeADecision = String(data: activeAOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(activeADecision, "accept", "当前活跃实例的日志应允许入库")

        // 11b. 重载切换为 instanceB 后，旧实例 instanceA 延迟到达的日志 -> 拒绝
        let staleAOut = try runHarness(gateHarnessURL, args: ["log-isolation", instanceB, instanceA])
        let staleADecision = String(data: staleAOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(staleADecision, "reject", "旧实例延迟日志不得污染新实例日志流")

        // 11c. 新实例 instanceB 上报日志 -> 接受
        let activeBOut = try runHarness(gateHarnessURL, args: ["log-isolation", instanceB, instanceB])
        let activeBDecision = String(data: activeBOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(activeBDecision, "accept", "新实例日志应正常入库")

        // 11d. 插件已停用（无活跃 runtime）后旧实例延迟日志 -> 拒绝
        let disabledOut = try runHarness(gateHarnessURL, args: ["log-isolation", "nil", instanceB])
        let disabledDecision = String(data: disabledOut, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(disabledDecision, "reject", "插件停用后任何旧实例延迟日志都必须丢弃")
    }

    // MARK: - 12. Helper Menu Update Coalescing & Token-Bucket Throttling

    func testHelperMenuUpdateCoalescingAndThrottling() throws {
        let helperURL = try ensureProductionHelperBinary()

        // 触发 1 次初始化后，先在事件回调里同步连续修改菜单 16 次（验证短时间合并），
        // 再通过高频定时器反复重建菜单（验证 PluginIPCTokenBucket 限流与告警）。
        let script = """
        ff.event.on("fileLoaded", function() {
          for (var i = 0; i < 16; i++) {
            ff.menu.clearItems();
            ff.menu.addItem("burst-" + i, "Burst " + i, function() {});
          }
        });
        """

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
        var menuUpdatedCount = 0
        var lastMenuTitles: [String] = []
        var buffer = Data()
        let menuSem = DispatchSemaphore(value: 0)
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
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                if let menuWrap = obj["menuUpdated"] as? [String: Any],
                   let items = menuWrap["_0"] as? [[String: Any]] {
                    menuUpdatedCount += 1
                    lastMenuTitles = items.compactMap { $0["title"] as? String }
                    if !signaled {
                        signaled = true
                        menuSem.signal()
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

        func sendJSON(_ obj: [String: Any]) throws {
            var line = try JSONSerialization.data(withJSONObject: obj)
            line.append(0x0A)
            try inPipe.fileHandleForWriting.write(contentsOf: line)
        }

        try sendJSON([
            "initialize": [
                "_0": [
                    "pluginID": "menu-coalesce",
                    "instanceID": UUID().uuidString,
                    "entryName": "main.js",
                    "scriptBase64": Data(script.utf8).base64EncodedString(),
                    "approvedPermissions": ["playback.read", "ui"],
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
        ])

        try sendJSON([
            "dispatchEvent": [
                "_0": [
                    "seq": 1,
                    "name": "fileLoaded",
                    "payload": [:]
                ]
            ]
        ])

        XCTAssertEqual(menuSem.wait(timeout: .now() + 3), .success, "合并后的 menuUpdated 应在窗口结束后发送")
        Thread.sleep(forTimeInterval: 0.12)

        lock.lock()
        let count = menuUpdatedCount
        let titles = lastMenuTitles
        lock.unlock()

        XCTAssertEqual(count, 1, "同批 32 次 clearItems/addItem 必须合并为 1 次 menuUpdated IPC，实际：\(count)")
        XCTAssertEqual(titles, ["Burst 15"], "合并后应保留最新一次菜单快照")
    }

    // MARK: - 13. Menu Throttling Trailing Flush Delivers Latest Snapshot

    func testHelperMenuThrottlingTrailingFlushDeliversLatestSnapshot() throws {
        let helperURL = try ensureProductionHelperBinary()

        // 每 60ms 修改一次菜单，连续 18 次后停止（约 1.08 秒）：
        // 超过 menuIPCMaxBurst=10 + 窗口内补充令牌（5/s），必然触发令牌桶限流，
        // 并验证限流后 trailing flush 会在令牌补充后补发最终快照 ["Step 18"]。
        let script = """
        var step = 0;
        var timer = setInterval(function() {
          step += 1;
          ff.menu.clearItems();
          ff.menu.addItem("step-" + step, "Step " + step, function() {});
          if (step >= 18) {
            clearInterval(timer);
          }
        }, 60);
        """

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
        var menuEvents: [[String]] = []
        var logMessages: [String] = []
        var buffer = Data()
        let finalSem = DispatchSemaphore(value: 0)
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
                guard let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                if let menuWrap = obj["menuUpdated"] as? [String: Any],
                   let items = menuWrap["_0"] as? [[String: Any]] {
                    let titles = items.compactMap { $0["title"] as? String }
                    menuEvents.append(titles)
                    if titles == ["Step 18"] && !signaled {
                        signaled = true
                        finalSem.signal()
                    }
                } else if let logWrap = obj["log"] as? [String: Any],
                          let payload = logWrap["_0"] as? [String: Any],
                          let msg = payload["message"] as? String {
                    logMessages.append(msg)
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
                    "pluginID": "menu-trailing-flush",
                    "instanceID": UUID().uuidString,
                    "entryName": "main.js",
                    "scriptBase64": Data(script.utf8).base64EncodedString(),
                    "approvedPermissions": ["ui"],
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
        try inPipe.fileHandleForWriting.write(contentsOf: line)

        XCTAssertEqual(finalSem.wait(timeout: .now() + 5), .success, "菜单更新被令牌桶限流后，trailing flush 必须在令牌补充后补发最终快照 Step 18")

        lock.lock()
        let capturedMenus = menuEvents
        let capturedLogs = logMessages
        lock.unlock()

        XCTAssertTrue(
            capturedLogs.contains(where: { $0.contains("菜单更新过快") }),
            "高频菜单更新应触发令牌桶限流告警，实际日志：\(capturedLogs)"
        )
        XCTAssertLessThan(capturedMenus.count, 18, "18 次高频菜单更新应被限流压缩，实际收到 \(capturedMenus.count) 次")
        XCTAssertEqual(capturedMenus.last, ["Step 18"], "trailing flush 补发的最终菜单快照必须为 Step 18，实际：\(capturedMenus.last ?? [])")
    }

    // MARK: - 14. Rejected Stale Epoch & Deduplicated Commands Do Not Trip 3s Circuit Breaker

    func testRejectedStaleEpochCommandsDoNotTripCircuitBreaker() throws {
        let gateHarnessURL = try ensureIPCGuardHarnessBinary()
        let out = try runHarness(gateHarnessURL, args: ["dispatch-gate-stale-epoch"])
        struct StaleEpochBreakerReport: Codable {
            let staleRejectedCount: Int
            let missingRejectedCount: Int
            let dedupCount: Int
            let validFiveAllowed: [Bool]
            let sixthValidTripped: Bool
        }
        let report = try JSONDecoder().decode(StaleEpochBreakerReport.self, from: out)
        XCTAssertEqual(report.staleRejectedCount, 10, "10 条过期 epoch 控制指令应全部被拒绝而不触发熔断")
        XCTAssertEqual(report.missingRejectedCount, 10, "10 条缺失 epoch 控制指令应全部被拒绝而不触发熔断")
        XCTAssertEqual(report.dedupCount, 8, "同代次 100ms 去重窗口内的 8 条重复 seek 应被去重而不计入熔断")
        XCTAssertEqual(report.validFiveAllowed, [true, true, true, true, true], "被拒过期指令与去重指令绝不得消耗 3 秒熔断配额，前 5 条有效指令均应放行")
        XCTAssertTrue(report.sixthValidTripped, "3 秒窗口内第 6 条有效播放控制指令应准确触发熔断")
    }

    // MARK: - Test Helpers

    private static var compiledIPCGuardHarnessURL: URL?

    private func ensureIPCGuardHarnessBinary() throws -> URL {
        if let existing = Self.compiledIPCGuardHarnessURL, FileManager.default.isExecutableFile(atPath: existing.path) {
            return existing
        }
        guard let dir = Self.buildTempDir else {
            throw NSError(domain: "PluginSandboxTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Temp dir missing"])
        }
        let srcDir = dir.appendingPathComponent("ipc-guard-harness-src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let srcFile = srcDir.appendingPathComponent("main.swift")
        let code = """
        import Darwin
        import Foundation

        let args = CommandLine.arguments
        guard args.count >= 2 else { exit(2) }

        switch args[1] {
        case "epoch":
            guard args.count >= 4 else { exit(2) }
            let cmdEpoch = args[2] == "nil" ? nil : UUID(uuidString: args[2])
            let activeEpoch = args[3] == "nil" ? nil : UUID(uuidString: args[3])
            switch PluginPlaybackSessionGate.validate(commandEpoch: cmdEpoch, activeSessionEpoch: activeEpoch) {
            case .allow: print("allow")
            case .rejectMissingEpoch: print("rejectMissingEpoch")
            case .rejectSessionNotFound: print("rejectSessionNotFound")
            case .rejectStaleEpoch: print("rejectStaleEpoch")
            }

        case "exit-guard-exited":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            let exitFlag = PluginProcessExitFlag()
            let exitSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in
                exitFlag.markExited()
                exitSem.signal()
            }
            try proc.run()
            let pid = proc.processIdentifier
            _ = exitSem.wait(timeout: .now() + 2)
            proc.waitUntilExit()

            let countLock = NSLock()
            var killCount = 0
            let q = DispatchQueue(label: "test.exit.guard.exited")
            PluginProcessTermination.terminateAndForceKill(
                proc,
                pid: pid,
                exitFlag: exitFlag,
                on: q,
                graceMs: 30
            ) { _, _ in
                countLock.lock()
                killCount += 1
                countLock.unlock()
                return 0
            }
            Thread.sleep(forTimeInterval: 0.12)
            countLock.lock()
            let c = killCount
            countLock.unlock()
            print("killCount=\\(c),hasExited=\\(exitFlag.hasExited)")

        case "exit-guard-stuck":
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "trap '' TERM; sleep 5"]
            let exitFlag = PluginProcessExitFlag()
            let exitSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in
                exitFlag.markExited()
                exitSem.signal()
            }
            try proc.run()
            let pid = proc.processIdentifier
            Thread.sleep(forTimeInterval: 0.05)

            let countLock = NSLock()
            var killCount = 0
            let q = DispatchQueue(label: "test.exit.guard.stuck")
            PluginProcessTermination.terminateAndForceKill(
                proc,
                pid: pid,
                exitFlag: exitFlag,
                on: q,
                graceMs: 40
            ) { targetPID, sig in
                countLock.lock()
                killCount += 1
                countLock.unlock()
                return Darwin.kill(targetPID, sig)
            }
            _ = exitSem.wait(timeout: .now() + 2)
            proc.waitUntilExit()
            countLock.lock()
            let c = killCount
            countLock.unlock()
            let isSigkill = (proc.terminationReason == .uncaughtSignal && proc.terminationStatus == SIGKILL)
            print("killCount=\\(c),sigkill=\\(isSigkill),hasExited=\\(exitFlag.hasExited)")

        case "emit-gate":
            guard args.count >= 6 else { exit(2) }
            let expectedEpoch = args[2] == "nil" ? nil : UUID(uuidString: args[2])
            let playerEpoch = args[3] == "nil" ? nil : UUID(uuidString: args[3])
            let registeredEpoch = args[4] == "nil" ? nil : UUID(uuidString: args[4])
            let isActive = (args[5] == "true")
            let allowed = PluginEventEmissionGate.shouldEmit(
                expectedEpoch: expectedEpoch,
                playerEpoch: playerEpoch,
                registeredSessionEpoch: registeredEpoch,
                isSessionActive: isActive
            )
            print(allowed ? "emit" : "drop")

        case "loop-breaker":
            var breaker = PluginControlLoopBreaker()
            let baseNs: UInt64 = 10_000_000_000
            var firstFive: [Bool] = []
            // 每 500ms 触发一次（低频：2 次/秒，绕过 100ms 去重与 25 次/秒高频检测）
            for i in 0..<5 {
                let ts = baseNs + UInt64(i) * 500_000_000
                firstFive.append(breaker.recordAndCheckTripped(nowNs: ts))
            }
            // 第 2.5 秒时触发第 6 次 -> 超过 3 秒窗口 5 次上限，必须熔断
            let sixthTripped = breaker.recordAndCheckTripped(nowNs: baseNs + 2_500_000_000)

            // 模拟重新计数后，经过 >3 秒窗口滑动，旧记录过期，新命令不应熔断
            var slidingBreaker = PluginControlLoopBreaker()
            for i in 0..<5 {
                _ = slidingBreaker.recordAndCheckTripped(nowNs: baseNs + UInt64(i) * 200_000_000)
            }
            let afterSlideTripped = slidingBreaker.recordAndCheckTripped(nowNs: baseNs + 3_500_000_000)

            struct LoopBreakerReport: Codable {
                let firstFiveTripped: [Bool]
                let sixthWithin3sTripped: Bool
                let afterWindowSlideTripped: Bool
                let seekIsPlaybackControl: Bool
                let osdIsPlaybackControl: Bool
                let screenshotIsPlaybackControl: Bool
            }
            let report = LoopBreakerReport(
                firstFiveTripped: firstFive,
                sixthWithin3sTripped: sixthTripped,
                afterWindowSlideTripped: afterSlideTripped,
                seekIsPlaybackControl: PluginControlAction.seek(seconds: 12).isPlaybackControl,
                osdIsPlaybackControl: PluginControlAction.showOSD(symbol: "info", text: "hi").isPlaybackControl,
                screenshotIsPlaybackControl: PluginControlAction.screenshot.isPlaybackControl
            )
            let data = try JSONEncoder().encode(report)
            print(String(data: data, encoding: .utf8)!)

        case "log-isolation":
            guard args.count >= 4 else { exit(2) }
            let activeID = args[2] == "nil" ? nil : UUID(uuidString: args[2])
            guard let senderID = UUID(uuidString: args[3]) else { exit(2) }
            let accepted = PluginInstanceLogGate.shouldAccept(
                activeInstanceID: activeID,
                senderInstanceID: senderID
            )
            print(accepted ? "accept" : "reject")

        case "dispatch-gate-stale-epoch":
            let epochOld = UUID()
            let epochCurrent = UUID()
            var breaker = PluginControlLoopBreaker()
            var dedupMap: [String: UInt64] = [:]
            let dedupWindowNs: UInt64 = 100_000_000
            var nowNs: UInt64 = 10_000_000_000

            var staleRejectedCount = 0
            for _ in 0..<10 {
                let d = PluginControlDispatchGate.evaluate(
                    action: .seek(seconds: 10),
                    commandEpoch: epochOld,
                    activeSessionEpoch: epochCurrent,
                    dedupKey: "p|s|\\(epochOld.uuidString)|seek",
                    dedupWindowNs: dedupWindowNs,
                    lastActionUptimeByKey: &dedupMap,
                    loopBreaker: &breaker,
                    nowNs: nowNs
                )
                if case .rejectEpoch(.rejectStaleEpoch) = d {
                    staleRejectedCount += 1
                }
                nowNs += 150_000_000
            }

            var missingRejectedCount = 0
            for _ in 0..<10 {
                let d = PluginControlDispatchGate.evaluate(
                    action: .seek(seconds: 12),
                    commandEpoch: nil,
                    activeSessionEpoch: epochCurrent,
                    dedupKey: "p|s|none|seek",
                    dedupWindowNs: dedupWindowNs,
                    lastActionUptimeByKey: &dedupMap,
                    loopBreaker: &breaker,
                    nowNs: nowNs
                )
                if case .rejectEpoch(.rejectMissingEpoch) = d {
                    missingRejectedCount += 1
                }
                nowNs += 150_000_000
            }

            let activeDedupKey = "p|s|\\(epochCurrent.uuidString)|seek"
            var validFiveAllowed: [Bool] = []
            // 第 1 条有效指令
            let first = PluginControlDispatchGate.evaluate(
                action: .seek(seconds: 20),
                commandEpoch: epochCurrent,
                activeSessionEpoch: epochCurrent,
                dedupKey: activeDedupKey,
                dedupWindowNs: dedupWindowNs,
                lastActionUptimeByKey: &dedupMap,
                loopBreaker: &breaker,
                nowNs: nowNs
            )
            validFiveAllowed.append(first == .allow)

            // 100ms 去重窗口内连发 8 条重复 seek（间隔 10ms）
            var dedupCount = 0
            for _ in 0..<8 {
                nowNs += 10_000_000
                let d = PluginControlDispatchGate.evaluate(
                    action: .seek(seconds: 21),
                    commandEpoch: epochCurrent,
                    activeSessionEpoch: epochCurrent,
                    dedupKey: activeDedupKey,
                    dedupWindowNs: dedupWindowNs,
                    lastActionUptimeByKey: &dedupMap,
                    loopBreaker: &breaker,
                    nowNs: nowNs
                )
                if d == .deduplicated {
                    dedupCount += 1
                }
            }

            // 之后再以合法间隔（200ms）发送第 2..5 条有效指令
            for i in 2...5 {
                nowNs += 200_000_000
                let d = PluginControlDispatchGate.evaluate(
                    action: .seek(seconds: Double(20 + i)),
                    commandEpoch: epochCurrent,
                    activeSessionEpoch: epochCurrent,
                    dedupKey: activeDedupKey,
                    dedupWindowNs: dedupWindowNs,
                    lastActionUptimeByKey: &dedupMap,
                    loopBreaker: &breaker,
                    nowNs: nowNs
                )
                validFiveAllowed.append(d == .allow)
            }

            // 3 秒窗口内第 6 条有效指令应触发熔断
            nowNs += 200_000_000
            let sixth = PluginControlDispatchGate.evaluate(
                action: .seek(seconds: 30),
                commandEpoch: epochCurrent,
                activeSessionEpoch: epochCurrent,
                dedupKey: activeDedupKey,
                dedupWindowNs: dedupWindowNs,
                lastActionUptimeByKey: &dedupMap,
                loopBreaker: &breaker,
                nowNs: nowNs
            )

            struct StaleEpochBreakerReport: Codable {
                let staleRejectedCount: Int
                let missingRejectedCount: Int
                let dedupCount: Int
                let validFiveAllowed: [Bool]
                let sixthValidTripped: Bool
            }
            let report = StaleEpochBreakerReport(
                staleRejectedCount: staleRejectedCount,
                missingRejectedCount: missingRejectedCount,
                dedupCount: dedupCount,
                validFiveAllowed: validFiveAllowed,
                sixthValidTripped: (sixth == .circuitTripped)
            )
            let data = try JSONEncoder().encode(report)
            print(String(data: data, encoding: .utf8)!)

        default:
            exit(3)
        }
        """
        try code.write(to: srcFile, atomically: true, encoding: .utf8)

        let output = dir.appendingPathComponent("IPCGuardHarness")
        let hostDir = Self.repoRoot.appendingPathComponent("App/FreeFusePluginHost")
        let sources = [
            hostDir.appendingPathComponent("IPCProtocol.swift").path,
            srcFile.path
        ]
        try compileSwift(sources: sources, output: output, extraFlags: [])
        Self.compiledIPCGuardHarnessURL = output
        return output
    }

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
                elif self.path == "/binary":
                    allowed = self.headers.get("X-FreeFuse-Test") == "binary-fixture"
                    body = bytes([0, 255, 137]) if allowed else b""
                    self.send_response(200 if allowed else 400)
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
