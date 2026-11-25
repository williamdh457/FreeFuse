import CFFmpeg
import Darwin
import Foundation

/// Optical image playback on macOS. libbluray handles Blu-ray UDF directly; DVD images are mounted
/// privately and read-only by DiskImages, then passed through the same checked IFO/VOB reader.
/// Only a mount created beneath our unique private directory is ever detached.
public final class DiscImageSource: ByteSource, @unchecked Sendable {
    private let lock = NSLock()
    private var reader: (any ByteSource)?
    private var mount: ReadOnlyDiscMount?
    public let formatHint: String
    public let chapters: [Chapter]
    public let size: Int64?
    var blurayReader: BluraySource? { lock.withLock { reader as? BluraySource } }

    public init(path: String, cancellation: CancellationToken? = nil) throws {
        if cancellation?.isCancelled == true { throw HTTPSourceError.cancelled }
        if let bluray = try? BluraySource(path: path) {
            reader = bluray; formatHint = "mpegts"; chapters = bluray.mainChapters; size = bluray.size
            return
        }
        let mounted = try ReadOnlyDiscMount(path: path, cancellation: cancellation)
        do {
            var selected: (any ByteSource, String, [Chapter])?
            for root in mounted.volumes {
                switch DiscDetector.detect(root.path) {
                case .dvd(let paths)?:
                    let dvd = try DVDSource(paths: paths); selected = (dvd, "mpeg", dvd.chapters)
                case .bluray(let path)?:
                    let bluray = try BluraySource(path: path); selected = (bluray, "mpegts", bluray.mainChapters)
                default: continue
                }
                if selected != nil { break }
            }
            guard let selected else { throw FFError(code: -1, context: "disc image has no supported VIDEO_TS or BDMV title") }
            reader = selected.0; formatHint = selected.1; chapters = selected.2; size = selected.0.size; mount = mounted
        } catch { mounted.close(); throw error }
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let reader else { throw HTTPSourceError.cancelled }
        return try reader.read(at: offset, count: count)
    }

    public func cancel() {
        lock.lock()
        reader?.cancel(); reader = nil // close file handles before detaching our read-only image
        let mount = self.mount; self.mount = nil
        lock.unlock()
        mount?.close()
    }
    deinit { cancel() }
}

private final class ReadOnlyDiscMount {
    let root: URL
    let volumes: [URL]
    private var device: String?

    init(path: String, cancellation: CancellationToken?) throws {
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("FreeFuseDisc-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let result = try DiscImageCommand.run(["attach", "-readonly", "-nobrowse", "-noautoopen", "-stdinpass", "-plist", "-mountroot", root.path, path], cancellation: cancellation)
            guard let plist = try PropertyListSerialization.propertyList(from: result.output, format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]] else { throw FFError(code: -1, context: "invalid DiskImages response") }
            let prefix = root.resolvingSymlinksInPath().path + "/"
            let mounted = entities.compactMap { $0["mount-point"] as? String }.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() }
            guard !mounted.isEmpty, mounted.allSatisfy({ $0.path.hasPrefix(prefix) }) else {
                // An already attached user volume must not be treated as one of our mounts.
                throw FFError(code: -1, context: "disc image is already mounted outside FreeFuse")
            }
            volumes = mounted
            device = entities.compactMap { $0["dev-entry"] as? String }.first
            guard result.status == 0, device?.hasPrefix("/dev/disk") == true else {
                if let device { _ = try? DiscImageCommand.run(["detach", device], timeout: 8) }
                throw FFError(code: -1, context: "could not mount optical image read-only")
            }
        } catch {
            Self.cleanOwnedMounts(beneath: root)
            // Never recursively remove a directory which might still hold a mounted filesystem.
            if (try? fm.contentsOfDirectory(atPath: root.path).isEmpty) == true { try? fm.removeItem(at: root) }
            throw error
        }
    }

    private static func cleanOwnedMounts(beneath root: URL) {
        guard let result = try? DiscImageCommand.run(["info", "-plist"], timeout: 5),
              let info = try? PropertyListSerialization.propertyList(from: result.output, format: nil) as? [String: Any],
              let images = info["images"] as? [[String: Any]] else { return }
        let prefix = root.resolvingSymlinksInPath().path + "/"
        for image in images {
            guard let entities = image["system-entities"] as? [[String: Any]],
                  entities.contains(where: { ($0["mount-point"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(prefix) } == true }),
                  let device = entities.compactMap({ $0["dev-entry"] as? String }).first,
                  device.hasPrefix("/dev/disk") else { continue }
            _ = try? DiscImageCommand.run(["detach", device], timeout: 8)
        }
    }

    func close() {
        guard let device else { return }
        let detached = try? DiscImageCommand.run(["detach", device], timeout: 8)
        if detached?.status == 0 {
            self.device = nil
            if (try? FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty) == true { try? FileManager.default.removeItem(at: root) }
        }
    }
    deinit { close() }
}

/// Bounded helper output and cancellation. No shell is involved, and stdin is closed so encrypted
/// images / license prompts cannot block waiting for an interactive password or agreement.
enum DiscImageCommand {
    struct Result { let status: Int32; let output: Data }
    static func run(_ arguments: [String], timeout: TimeInterval = 20, cancellation: CancellationToken? = nil) throws -> Result {
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); process.arguments = arguments
        let output = Pipe(); process.standardOutput = output; process.standardError = FileHandle.nullDevice; process.standardInput = FileHandle.nullDevice
        try process.run()
        final class Buffer: @unchecked Sendable {
            let lock = NSLock(); var data = Data(); var exceeded = false
        }
        let buffer = Buffer(), drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defer { drained.signal() }
            while true {
                let chunk = output.fileHandleForReading.readData(ofLength: 8192)
                if chunk.isEmpty { return }
                buffer.lock.lock()
                if buffer.data.count + chunk.count <= 1 << 20 { buffer.data.append(chunk) }
                else { buffer.exceeded = true }
                buffer.lock.unlock()
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var aborted = false
        while process.isRunning {
            buffer.lock.lock(); let oversized = buffer.exceeded; buffer.lock.unlock()
            if Date() >= deadline || cancellation?.isCancelled == true || oversized {
                aborted = true; process.terminate()
                let grace = Date().addingTimeInterval(1)
                while process.isRunning, Date() < grace { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        _ = drained.wait(timeout: .now() + 2)
        buffer.lock.lock(); let data = buffer.data; buffer.lock.unlock()
        if aborted { throw FFError(code: ff_averror(ECANCELED), context: "disc image operation cancelled or exceeded limits") }
        return Result(status: process.terminationStatus, output: data)
    }
}
