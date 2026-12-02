import AppKit
import Foundation
import IOKit.hid

/// What a TV-style remote can ask for, independent of how the key arrived.
enum RemoteCommand: String {
    case up, down, left, right, select, back, home, menu, playPause, volumeUp, volumeDown, voice
}

/// Xiaomi Bluetooth voice remote (and any HID remote / keyboard) → `RemoteCommand`.
///
/// The remote is a BLE HID keyboard (VID 0x2717, PID 0x32B8). Arrow / OK keys usually arrive as
/// ordinary key events; Home, Menu, volume and voice may arrive as Consumer-page or vendor
/// (0xFF00) usages that only IOHIDManager sees. IOHIDManager needs the Input Monitoring
/// permission; without it the remote still works through key events.
@MainActor
final class RemoteInput: ObservableObject {
    static let shared = RemoteInput()

    /// Last raw HID usage seen (shown in Settings to help map unknown keys).
    @Published private(set) var lastRaw: String = ""
    @Published private(set) var hidAccess: Bool = false
    /// Receives every command; the TV window or the player decides what to do with it.
    var handler: ((RemoteCommand) -> Void)?

    private var manager: IOHIDManager?
    private var keyMonitor: Any?
    private let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/FreeFuse", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("remote.log")
    }()

    static let vendorID = 0x2717, productID = 0x32B8

    func start() {
        guard keyMonitor == nil else { return }
        // Key events: only consumed while the TV window is key (the player has its own key handling).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self, TVMode.shared.isKeyWindow(e.window) else { return e }
            if e.keyCode == 50 { return nil }   // ` from the voice key: handled through HID (never leak into search box)
            if let textView = e.window?.firstResponder as? NSTextView {
                // When focus is in search results or on the top bar (and no IME session is open),
                // intercept Space so it triggers .select instead of inserting a space into the search box.
                if e.keyCode == 49,
                   e.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   !textView.hasMarkedText(),
                   TVMode.shared.isSearch,
                   (TVMode.shared.searchInResults || TVMode.shared.focusRow == -1) {
                    self.handler?(.select)
                    return nil
                }
                return e
            }
            guard e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return e }
            if TVMode.shared.handleText(e) { return nil }
            guard let cmd = Self.command(forKeyCode: e.keyCode) else { return e }
            self.handler?(cmd)
            return nil
        }
        startHID()
    }

    static func command(forKeyCode code: UInt16) -> RemoteCommand? {
        switch code {
        case 126: .up
        case 125: .down
        case 123: .left
        case 124: .right
        case 36, 76, 49: .select        // return, keypad enter, space
        case 53, 51: .back              // escape, delete
        default: nil
        }
    }

    // MARK: HID

    private func startHID() {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if access != kIOHIDAccessTypeGranted {
            // Asks once; the user grants it in System Settings › Privacy & Security › Input Monitoring.
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matches: [[String: Any]] = [
            [kIOHIDVendorIDKey: Self.vendorID, kIOHIDProductIDKey: Self.productID],
            [kIOHIDDeviceUsagePageKey: 0x0C, kIOHIDDeviceUsageKey: 0x01],
        ]
        IOHIDManagerSetDeviceMatchingMultiple(m, matches as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(m, { ctx, _, _, value in
            guard let ctx else { return }
            let element = IOHIDValueGetElement(value)
            let page = Int(IOHIDElementGetUsagePage(element))
            let usage = Int(IOHIDElementGetUsage(element))
            let v = IOHIDValueGetIntegerValue(value)
            let me = Unmanaged<RemoteInput>.fromOpaque(ctx).takeUnretainedValue()
            DispatchQueue.main.async { me.hid(page: page, usage: usage, value: v) }
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        hidAccess = r == kIOReturnSuccess
        manager = m
    }

    private func hid(page: Int, usage: Int, value: Int) {
        guard value != 0 else { return }   // key down only
        let raw = String(format: "page 0x%02X usage 0x%02X value %d", page, usage, value)
        lastRaw = raw
        // Only unmapped keys are logged, so new remotes can be mapped without the log growing forever.
        guard let cmd = Self.command(page: page, usage: usage) else {
            if usage != 0xFFFFFFFF && usage != -1 { log(raw) }
            return
        }
        // Arrows / OK also arrive as NSEvents while the app is active, so HID only forwards keys that
        // macOS never turns into key events (Back 0xF1, Home 0x4A, Menu 0x65) — plus Home while inactive.
        if page == 0x07, !Self.hidOnlyUsages.contains(usage) { return }
        handler?(cmd)
    }

    /// Keyboard-page usages of the Xiaomi remote that have no NSEvent equivalent.
    static let hidOnlyUsages: Set<Int> = [0xF1, 0x4A, 0x65, 0x35]

    /// HID usage → command. Recorded from the Xiaomi remote (remote.log, 2026-11-08):
    /// arrows 0x4F–0x52, OK 0x28, Back 0xF1, Home 0x4A, Menu 0x65, volume 0x80/0x81 (left to macOS),
    /// voice 0x35. Consumer-page entries cover other HID remotes.
    static func command(page: Int, usage: Int) -> RemoteCommand? {
        switch (page, usage) {
        case (0x07, 0x52): .up
        case (0x07, 0x51): .down
        case (0x07, 0x50): .left
        case (0x07, 0x4F): .right
        case (0x07, 0x28), (0x07, 0x58): .select
        case (0x07, 0x29), (0x07, 0x2A), (0x07, 0xF1): .back
        case (0x07, 0x4A): .home                         // keyboard Home
        case (0x0C, 0x223): .home                        // AC Home
        case (0x0C, 0x224), (0x0C, 0x46): .back          // AC Back
        case (0x0C, 0x40), (0x0C, 0x41), (0x07, 0x65): .menu
        case (0x0C, 0xCD), (0x0C, 0xB0), (0x0C, 0xB1): .playPause
        case (0x0C, 0xE9): .volumeUp
        case (0x0C, 0xEA): .volumeDown
        case (0x0C, 0xCF), (0x0C, 0x221), (0x07, 0x35): .voice
        default: nil
        }
    }

    private func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        guard let data = "\(stamp) \(line)\n".data(using: .utf8) else { return }
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: logURL)
        }
    }
}
