import AppKit
import Darwin
import Foundation
import SceneKit

/// Launch timing probe: milliseconds since the process was created (kernel start time, so it includes dyld and
/// everything before `main`). Written to ~/Library/Logs/FreeFuse/launch.log, one line per mark, so cold-open
/// measurements can be compared across builds without a debugger.
enum LaunchMetrics {
    private static let processStart: Double = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return Date().timeIntervalSince1970 }
        let tv = info.kp_proc.p_un.__p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }()
    private static var marked: Set<String> = []
    private static let lock = NSLock()

    static var elapsedMS: Int { Int((Date().timeIntervalSince1970 - processStart) * 1000) }

    /// Records `name` once per process (later calls with the same name are ignored).
    static func mark(_ name: String, once: Bool = true, detail: String = "") {
        lock.lock()
        let first = marked.insert(name).inserted
        lock.unlock()
        guard first || !once else { return }
        let line = "\(ISO8601DateFormatter().string(from: Date())) pid=\(getpid()) +\(elapsedMS)ms \(name)\(detail.isEmpty ? "" : " " + detail)\n"
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FreeFuse", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("launch.log")
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: url) }
    }

    #if DEBUG
    /// Debug-only layout check without screen-recording permission: FREEFUSE_SNAPSHOT_DIR=/path makes the app
    /// write a PNG of every visible window (frame view incl. toolbar; Metal video stays black) 5 s after launch.
    /// FREEFUSE_SNAPSHOT_INTERVAL=<seconds> keeps taking numbered snapshots, which is how pages that need a
    /// click (Files, settings) can be checked without screen recording.
    @MainActor static func scheduleSnapshotsIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["FREEFUSE_SNAPSHOT_DIR"], !dir.isEmpty else { return }
        let interval = env["FREEFUSE_SNAPSHOT_INTERVAL"].flatMap(Double.init) ?? 0
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            if interval > 0 {
                var round = 0
                let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
                    Task { @MainActor in
                        round += 1
                        capture(to: dir, prefix: "r\(round)")
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            } else {
                capture(to: dir, prefix: "")
            }
        }
    }

    @MainActor private static func capture(to dir: String, prefix: String) {
        for (i, w) in NSApp.windows.enumerated() where w.isVisible {
            guard let view = w.contentView?.superview ?? w.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            func findSCNViews(_ v: NSView) -> [SCNView] {
                let selfList = (v as? SCNView).map { [$0] } ?? []
                return selfList + v.subviews.flatMap(findSCNViews)
            }
            let scnViews = findSCNViews(view).filter { !$0.isHidden && $0.bounds.width > 0 && $0.bounds.height > 0 }
            if !scnViews.isEmpty, let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = ctx
                for scn in scnViews {
                    let rect = scn.convert(scn.bounds, to: view)
                    scn.snapshot().draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? [] + v.subviews.flatMap(tables) }
            let rows = tables(view).map { "\($0.numberOfRows)rows@\(Int($0.frame.width))x\(Int($0.frame.height))" }
            mark("snapshot-\(prefix)\(i)", detail: "title=\(w.title) frame=\(w.frame) tables=\(rows)")
            let name = "\(prefix)\(i)-\(w.title.isEmpty ? "untitled" : w.title).png".replacingOccurrences(of: "/", with: "_")
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
    }
    #endif
}
