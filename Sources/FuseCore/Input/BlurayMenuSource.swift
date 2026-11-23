import CFFmpeg
import Foundation

/// Interactive Blu-ray (HDMV IGS + BD-J) source via libbluray.
/// Manages overlay planes (paletted YCrCb PG/IG and ARGB32 BD-J), BD_EVENT processing, and key/mouse routing.
public final class BlurayMenuSource: ByteSource, DiscMenuController, @unchecked Sendable {
    public struct DiscInfoSnapshot: Sendable, Equatable {
        public let blurayDetected: Bool
        public let topMenuSupported: Bool
        public let bdjDetected: Bool
        public let bdjHandled: Bool
        public let libjvmDetected: Bool
    }

    private struct OverlayPlane {
        var width: Int = 0
        var height: Int = 0
        var visible: Bool = false
        /// Premultiplied RGBA8888 buffer (width * height * 4 bytes).
        var rgba: [UInt8] = []
        /// Cached 256-entry premultiplied RGBA palette (`(r, g, b, a)` packed as `[UInt8]` of 1024 bytes).
        var paletteRGBA: [UInt8] = [UInt8](repeating: 0, count: 256 * 4)
    }

    private var bd: OpaquePointer?
    private let lock = NSLock()
    private let planeLock = NSLock()
    private let stillCond = NSCondition()
    private var stillSkipped = false
    private var callbackBox: BlurayCallbackBox?

    private var planes: [Int: OverlayPlane] = [:]
    private var presentationPTS90kHz: Int64 = -1
    private var pendingFlushPTS: Int64?
    private var cancelled = false
    private var currentOffset: Int64 = 0
    private var currentPTS: Int64 = -1
    private var inMenu = false
    private var popupAvailable = false
    private var currentTitle = 0
    private var currentPlaylist = 0
    private var stillTime = 0
    private var currentAudioStream = 0
    private var currentSubtitleStream = 0
    private var menuSupported = false
    private var fallbackTitleMode = false
    private var programChangeHandler: ((DiscNavigationAction) -> Void)?

    public let discInfo: DiscInfoSnapshot
    public let overlay = DiscMenuOverlay()

    public var isInteractiveStream: Bool { true }

    public var onProgramChange: ((DiscNavigationAction) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return programChangeHandler
        }
        set {
            lock.lock()
            programChangeHandler = newValue
            lock.unlock()
        }
    }

    public var isInMenu: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inMenu
    }

    public var hasInteractiveMenus: Bool {
        menuSupported
    }

    public var menuStatusText: String {
        lock.lock()
        defer { lock.unlock() }
        if discInfo.bdjDetected && !discInfo.bdjHandled {
            return "BD-J 菜单 (需 Java 支持，当前不可用)"
        }
        if inMenu {
            return discInfo.bdjDetected ? "BD-J 菜单 (仅键盘导航，不支持鼠标)" : "BD 菜单"
        }
        if fallbackTitleMode {
            return "正片播放 (标题 \(currentTitle + 1))"
        }
        if popupAvailable {
            return "支持弹出菜单"
        }
        return "标题 \(currentTitle) / 播放列表 \(currentPlaylist)"
    }

    public var size: Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard let bd, !inMenu else { return nil }
        let sz = bd_get_title_size(bd)
        return sz > 0 ? Int64(sz) : nil
    }

    public init(path: String, menuLanguage: String = "chi") throws {
        Self.configureJavaHomeIfNeeded()

        guard let handle = bd_open(path, nil) else {
            throw FFError(code: -1, context: "bd_open \(path)")
        }
        self.bd = handle

        let infoPtr = bd_get_disc_info(handle)
        let snapshot: DiscInfoSnapshot
        if let info = infoPtr?.pointee {
            snapshot = DiscInfoSnapshot(
                blurayDetected: info.bluray_detected != 0,
                topMenuSupported: info.top_menu_supported != 0,
                bdjDetected: info.bdj_detected != 0,
                bdjHandled: info.bdj_handled != 0,
                libjvmDetected: info.libjvm_detected != 0
            )
        } else {
            snapshot = DiscInfoSnapshot(
                blurayDetected: false,
                topMenuSupported: false,
                bdjDetected: false,
                bdjHandled: false,
                libjvmDetected: false
            )
        }
        self.discInfo = snapshot
        self.menuSupported = snapshot.topMenuSupported || snapshot.bdjDetected

        if let jdkHome = Self.homebrewJDKHomeIfPresent(),
           ProcessInfo.processInfo.environment["JAVA_HOME"] == nil {
            _ = bd_set_player_setting_str(handle, UInt32(BLURAY_PLAYER_JAVA_HOME.rawValue), jdkHome)
        }

        _ = bd_set_player_setting_str(handle, UInt32(BLURAY_PLAYER_SETTING_MENU_LANG.rawValue), menuLanguage)
        _ = bd_set_player_setting_str(handle, UInt32(BLURAY_PLAYER_SETTING_AUDIO_LANG.rawValue), menuLanguage)
        _ = bd_set_player_setting_str(handle, UInt32(BLURAY_PLAYER_SETTING_PG_LANG.rawValue), menuLanguage)
        _ = bd_set_player_setting(
            handle,
            UInt32(BLURAY_PLAYER_SETTING_DECODE_PG.rawValue),
            UInt32(BLURAY_PG_TEXTST_DECODER_ENABLE)
        )

        let box = BlurayCallbackBox(owner: self)
        self.callbackBox = box
        let boxPtr = Unmanaged.passRetained(box).toOpaque()
        bd_register_overlay_proc(handle, boxPtr, blurayYUVOverlayCallback)
        bd_register_argb_overlay_proc(handle, boxPtr, blurayARGBOverlayCallback, nil)

        let playResult = bd_play(handle)
        if playResult == 0 || !menuSupported {
            var count = bd_get_titles(handle, 0x03 /* TITLES_RELEVANT */, 60)
            if count == 0 { count = bd_get_titles(handle, 0x03, 0) }
            if count > 0 {
                let mainIdx = max(0, Int(bd_get_main_title(handle)))
                let chosen = UInt32(min(mainIdx, Int(count - 1)))
                if bd_select_title(handle, chosen) != 0 {
                    fallbackTitleMode = true
                    currentTitle = Int(chosen)
                }
            } else if playResult == 0 {
                close()
                throw FFError(code: -1, context: "bd_play and no playable titles on disc")
            }
        }
    }

    deinit {
        close()
    }

    public func close() {
        stillCond.lock()
        stillSkipped = true
        stillCond.broadcast()
        stillCond.unlock()

        lock.lock()
        cancelled = true
        let handle = bd
        let box = callbackBox
        bd = nil
        callbackBox = nil
        lock.unlock()

        if let box {
            box.markClosedAndWait()
        }
        if let handle {
            bd_register_overlay_proc(handle, nil, nil)
            bd_register_argb_overlay_proc(handle, nil, nil, nil)
            bd_close(handle)
        }
        if let box {
            Unmanaged.passUnretained(box).release()
        }
    }

    // MARK: - ByteSource

    public func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, count <= Int(Int32.max) else {
            throw FFError(code: -1, context: "invalid disc read")
        }
        if count == 0 { return Data() }

        var buffer = Data(count: count)
        var event = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
        var attempts = 0

        while attempts < 256 {
            attempts += 1
            var pendingActions: [DiscNavigationAction] = []
            var stillSeconds: Int?
            var shouldSleepIdle = false
            var shouldReturnEOF = false
            var readCount: Int32 = 0
            var handlerSnapshot: ((DiscNavigationAction) -> Void)?

            lock.lock()
            guard !cancelled else {
                lock.unlock()
                throw FFError(code: ff_averror(ECANCELED), context: "disc cancelled")
            }
            guard let bd else {
                lock.unlock()
                throw FFError(code: -1, context: "bluray closed")
            }

            if !inMenu, offset != currentOffset {
                let sz = Int64(bd_get_title_size(bd))
                if sz > 0, offset >= sz {
                    lock.unlock()
                    return Data()
                }
                if bd_seek(bd, UInt64(offset)) >= 0 {
                    currentOffset = offset
                }
            }

            readCount = buffer.withUnsafeMutableBytes { raw -> Int32 in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return bd_read_ext(bd, ptr, Int32(count), &event)
            }
            if readCount < 0 {
                lock.unlock()
                throw FFError(code: -1, context: "bd_read_ext failed")
            }

            let finishedTitle = handleEvent(event, actions: &pendingActions)
            handlerSnapshot = programChangeHandler

            if readCount > 0 {
                buffer.count = Int(readCount)
                currentOffset += Int64(readCount)
                lock.unlock()
                if let handlerSnapshot {
                    for action in pendingActions { handlerSnapshot(action) }
                }
                return buffer
            }

            if finishedTitle {
                shouldReturnEOF = true
            } else if event.event == UInt32(BD_EVENT_STILL_TIME.rawValue) {
                stillSeconds = Int(event.param)
            } else if event.event == UInt32(BD_EVENT_IDLE.rawValue) ||
                        (inMenu && event.event == UInt32(BD_EVENT_NONE.rawValue)) {
                shouldSleepIdle = true
            } else if !inMenu && event.event == UInt32(BD_EVENT_NONE.rawValue) {
                shouldReturnEOF = true
            }
            lock.unlock()

            if let handlerSnapshot {
                for action in pendingActions { handlerSnapshot(action) }
            }

            if shouldReturnEOF {
                return Data()
            }

            if let seconds = stillSeconds {
                stillCond.lock()
                stillSkipped = false
                if seconds == 0 {
                    while !stillSkipped {
                        lock.lock()
                        let isCancelled = cancelled
                        lock.unlock()
                        if isCancelled { break }
                        stillCond.wait(until: Date().addingTimeInterval(0.25))
                    }
                } else {
                    let deadline = Date().addingTimeInterval(TimeInterval(seconds))
                    while !stillSkipped && Date() < deadline {
                        lock.lock()
                        let isCancelled = cancelled
                        lock.unlock()
                        if isCancelled { break }
                        stillCond.wait(until: deadline)
                    }
                }
                stillSkipped = false
                stillCond.unlock()

                lock.lock()
                let isCancelled = cancelled
                if !isCancelled, let bd = self.bd {
                    _ = bd_read_skip_still(bd)
                }
                lock.unlock()
                if isCancelled {
                    throw FFError(code: ff_averror(ECANCELED), context: "disc cancelled")
                }
                attempts = 0
            } else if shouldSleepIdle {
                stillCond.lock()
                stillCond.wait(until: Date().addingTimeInterval(0.02))
                stillCond.unlock()
            }
        }
        return Data()
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
        stillCond.lock()
        stillSkipped = true
        stillCond.broadcast()
        stillCond.unlock()
    }

    // MARK: - DiscMenuController

    public func sendKey(_ key: DiscMenuKey) {
        stillCond.lock()
        stillSkipped = true
        stillCond.broadcast()
        stillCond.unlock()

        lock.lock()
        defer { lock.unlock() }
        guard let bd, !cancelled else { return }
        let vk: bd_vk_key_e
        switch key {
        case .up: vk = BD_VK_UP
        case .down: vk = BD_VK_DOWN
        case .left: vk = BD_VK_LEFT
        case .right: vk = BD_VK_RIGHT
        case .activate: vk = BD_VK_ENTER
        case .menu: vk = BD_VK_ROOT_MENU
        case .popupMenu: vk = BD_VK_POPUP
        case .back: vk = BD_VK_ROOT_MENU
        case .digit(let d):
            guard (0...9).contains(d) else { return }
            vk = bd_vk_key_e(rawValue: UInt32(d))
        }
        _ = bd_user_input(bd, currentPTS, UInt32(vk.rawValue))
    }

    public func mouseMoved(normalizedX: Double, normalizedY: Double) {
        guard !discInfo.bdjDetected else { return }
        let (x, y) = clampedCanvasPoint(normalizedX: normalizedX, normalizedY: normalizedY)
        lock.lock()
        defer { lock.unlock() }
        guard let bd, !cancelled else { return }
        _ = bd_mouse_select(bd, currentPTS, x, y)
    }

    public func mouseClicked(normalizedX: Double, normalizedY: Double) {
        stillCond.lock()
        stillSkipped = true
        stillCond.broadcast()
        stillCond.unlock()

        guard !discInfo.bdjDetected else { return }
        let (x, y) = clampedCanvasPoint(normalizedX: normalizedX, normalizedY: normalizedY)
        lock.lock()
        defer { lock.unlock() }
        guard let bd, !cancelled else { return }
        if bd_mouse_select(bd, currentPTS, x, y) > 0 {
            _ = bd_user_input(bd, currentPTS, UInt32(BD_VK_MOUSE_ACTIVATE.rawValue))
        }
    }

    public func openTopMenu() {
        sendKey(.menu)
    }

    public func openPopupMenu() {
        sendKey(.popupMenu)
    }

    public func updatePresentationPTS(_ seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let pts90k = Int64((seconds * 90_000.0).rounded())
        planeLock.lock()
        presentationPTS90kHz = pts90k
        if let pending = pendingFlushPTS, pts90k >= pending {
            pendingFlushPTS = nil
            compositePlanesLocked()
        }
        planeLock.unlock()
    }

    // MARK: - Helpers

    private func clampedCanvasPoint(normalizedX: Double, normalizedY: Double) -> (UInt16, UInt16) {
        let size = overlay.canvasSize
        let w = max(1, size.width > 0 ? size.width : 1920)
        let h = max(1, size.height > 0 ? size.height : 1080)
        let nx = min(max(normalizedX, 0.0), 1.0)
        let ny = min(max(normalizedY, 0.0), 1.0)
        let px = UInt16(min(max(Int((nx * Double(w)).rounded()), 0), w - 1))
        let py = UInt16(min(max(Int((ny * Double(h)).rounded()), 0), h - 1))
        return (px, py)
    }

    /// Processes a single `BD_EVENT`. Returns `true` if `BD_EVENT_END_OF_TITLE` or `BD_EVENT_ERROR` indicates stream end.
    private func handleEvent(_ ev: BD_EVENT, actions: inout [DiscNavigationAction]) -> Bool {
        switch ev.event {
        case UInt32(BD_EVENT_MENU.rawValue):
            inMenu = ev.param != 0
        case UInt32(BD_EVENT_POPUP.rawValue):
            popupAvailable = ev.param != 0
        case UInt32(BD_EVENT_TITLE.rawValue):
            currentTitle = Int(ev.param)
            actions.append(.jumpTitle(Int(ev.param)))
        case UInt32(BD_EVENT_PLAYLIST.rawValue):
            currentPlaylist = Int(ev.param)
            actions.append(.programChanged)
        case UInt32(BD_EVENT_PLAYITEM.rawValue):
            actions.append(.programChanged)
        case UInt32(BD_EVENT_STILL_TIME.rawValue):
            stillTime = Int(ev.param)
        case UInt32(BD_EVENT_AUDIO_STREAM.rawValue):
            currentAudioStream = Int(ev.param)
            actions.append(.selectAudio(Int(ev.param)))
        case UInt32(BD_EVENT_PG_TEXTST_STREAM.rawValue):
            currentSubtitleStream = Int(ev.param)
            actions.append(.selectSubtitle(ev.param == 0xfff ? nil : Int(ev.param)))
        case UInt32(BD_EVENT_END_OF_TITLE.rawValue):
            return !inMenu
        case UInt32(BD_EVENT_PLAYLIST_STOP.rawValue):
            return !inMenu
        case UInt32(BD_EVENT_ERROR.rawValue):
            return true
        case UInt32(BD_EVENT_DISCONTINUITY.rawValue):
            currentPTS = Int64(ev.param) * 2 // 45 kHz -> 90 kHz
            actions.append(.programChanged)
        case UInt32(BD_EVENT_SEEK.rawValue):
            currentPTS = Int64(ev.param) * 2 // 45 kHz -> 90 kHz
        default:
            break
        }
        return false
    }

    private static func homebrewJDKHomeIfPresent() -> String? {
        let path = "/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home"
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private static func configureJavaHomeIfNeeded() {
        guard ProcessInfo.processInfo.environment["JAVA_HOME"] == nil,
              let jdkPath = homebrewJDKHomeIfPresent() else { return }
        setenv("JAVA_HOME", jdkPath, 0)
    }

    // MARK: - Color Conversion (public for unit tests)

    /// Converts limited-range YCrCb (BT.709 by default, or BT.601) + alpha into premultiplied RGBA8888 bytes.
    public static func ycrcbToPremultipliedRGBA(
        y: UInt8,
        cr: UInt8,
        cb: UInt8,
        alpha: UInt8,
        bt709: Bool = true
    ) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        if alpha == 0 {
            return (0, 0, 0, 0)
        }
        let yf = 1.16438356 * (Double(y) - 16.0)
        let uf = Double(cb) - 128.0
        let vf = Double(cr) - 128.0

        let rRaw: Double
        let gRaw: Double
        let bRaw: Double
        if bt709 {
            rRaw = yf + 1.79274107 * vf
            gRaw = yf - 0.21324861 * uf - 0.53290933 * vf
            bRaw = yf + 2.11240179 * uf
        } else {
            rRaw = yf + 1.59602678 * vf
            gRaw = yf - 0.39176229 * uf - 0.81296765 * vf
            bRaw = yf + 2.01723214 * uf
        }

        let r = min(max(rRaw, 0.0), 255.0)
        let g = min(max(gRaw, 0.0), 255.0)
        let b = min(max(bRaw, 0.0), 255.0)

        if alpha == 255 {
            return (UInt8(r.rounded()), UInt8(g.rounded()), UInt8(b.rounded()), 255)
        }
        let af = Double(alpha) / 255.0
        return (
            UInt8((r * af).rounded()),
            UInt8((g * af).rounded()),
            UInt8((b * af).rounded()),
            alpha
        )
    }

    /// Converts an array of `(y, cr, cb, alpha)` palette entries to packed premultiplied RGBA8888 bytes (4 bytes/entry).
    public static func convertPalette(
        _ entries: [(y: UInt8, cr: UInt8, cb: UInt8, alpha: UInt8)],
        bt709: Bool = true
    ) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: entries.count * 4)
        for (i, entry) in entries.enumerated() {
            // Per libbluray overlay.h, entry 0xff is always transparent.
            let a = (i == 0xff) ? 0 : entry.alpha
            let rgba = ycrcbToPremultipliedRGBA(y: entry.y, cr: entry.cr, cb: entry.cb, alpha: a, bt709: bt709)
            let base = i * 4
            out[base] = rgba.r
            out[base + 1] = rgba.g
            out[base + 2] = rgba.b
            out[base + 3] = rgba.a
        }
        return out
    }

    // MARK: - Overlay Callbacks

    fileprivate func handleYUVOverlay(_ ev: BD_OVERLAY) {
        planeLock.lock()
        defer { planeLock.unlock() }

        let planeIdx = Int(ev.plane)
        switch ev.cmd {
        case UInt8(BD_OVERLAY_INIT.rawValue):
            guard ev.x >= 0, ev.y >= 0, ev.w > 0, ev.h > 0 else { return }
            let w = Int(ev.x) + Int(ev.w)
            let h = Int(ev.y) + Int(ev.h)
            guard w <= 4096, h <= 2160 else { return }
            var plane = OverlayPlane()
            plane.width = w
            plane.height = h
            plane.rgba = [UInt8](repeating: 0, count: w * h * 4)
            plane.visible = false
            planes[planeIdx] = plane

        case UInt8(BD_OVERLAY_CLOSE.rawValue):
            planes.removeValue(forKey: planeIdx)
            compositePlanesLocked()

        case UInt8(BD_OVERLAY_CLEAR.rawValue):
            if var plane = planes[planeIdx] {
                _ = plane.rgba.withUnsafeMutableBytes { memset($0.baseAddress, 0, $0.count) }
                plane.visible = false
                planes[planeIdx] = plane
            }

        case UInt8(BD_OVERLAY_HIDE.rawValue):
            if var plane = planes[planeIdx] {
                plane.visible = false
                planes[planeIdx] = plane
            }

        case UInt8(BD_OVERLAY_WIPE.rawValue):
            if var plane = planes[planeIdx] {
                wipeRect(in: &plane, x: Int(ev.x), y: Int(ev.y), w: Int(ev.w), h: Int(ev.h))
                planes[planeIdx] = plane
            }

        case UInt8(BD_OVERLAY_DRAW.rawValue):
            guard var plane = planes[planeIdx], plane.width > 0, plane.height > 0 else { return }
            if let palPtr = ev.palette {
                for i in 0..<256 {
                    let entry = palPtr[i]
                    let a = (i == 0xff) ? 0 : entry.T
                    let c = Self.ycrcbToPremultipliedRGBA(y: entry.Y, cr: entry.Cr, cb: entry.Cb, alpha: a, bt709: true)
                    let base = i * 4
                    plane.paletteRGBA[base] = c.r
                    plane.paletteRGBA[base + 1] = c.g
                    plane.paletteRGBA[base + 2] = c.b
                    plane.paletteRGBA[base + 3] = c.a
                }
            }
            if let imgPtr = ev.img, ev.w > 0, ev.h > 0, ev.x >= 0, ev.y >= 0, ev.w <= 4096, ev.h <= 2160 {
                drawRLE(in: &plane, rle: imgPtr, x0: Int(ev.x), y0: Int(ev.y), w: Int(ev.w), h: Int(ev.h))
            }
            plane.visible = true
            planes[planeIdx] = plane

        case UInt8(BD_OVERLAY_FLUSH.rawValue):
            flushOrDeferLocked(pts: ev.pts)

        default:
            break
        }
    }

    fileprivate func handleARGBOverlay(_ ev: BD_ARGB_OVERLAY) {
        planeLock.lock()
        defer { planeLock.unlock() }

        let planeIdx = Int(ev.plane)
        switch ev.cmd {
        case UInt8(BD_ARGB_OVERLAY_INIT.rawValue):
            guard ev.x >= 0, ev.y >= 0, ev.w > 0, ev.h > 0 else { return }
            let w = Int(ev.x) + Int(ev.w)
            let h = Int(ev.y) + Int(ev.h)
            guard w <= 4096, h <= 2160 else { return }
            var plane = OverlayPlane()
            plane.width = w
            plane.height = h
            plane.rgba = [UInt8](repeating: 0, count: w * h * 4)
            plane.visible = false
            planes[planeIdx] = plane

        case UInt8(BD_ARGB_OVERLAY_CLOSE.rawValue):
            planes.removeValue(forKey: planeIdx)
            compositePlanesLocked()

        case UInt8(BD_ARGB_OVERLAY_DRAW.rawValue):
            guard var plane = planes[planeIdx], let argb = ev.argb,
                  ev.x >= 0, ev.y >= 0, ev.w > 0, ev.h > 0,
                  ev.w <= 4096, ev.h <= 2160 else { return }
            let x0 = Int(ev.x), y0 = Int(ev.y), rw = Int(ev.w), rh = Int(ev.h)
            let stride = Int(ev.stride)
            guard stride >= rw else { return }
            for row in 0..<rh {
                let py = y0 + row
                guard py >= 0, py < plane.height else { continue }
                for col in 0..<rw {
                    let px = x0 + col
                    guard px >= 0, px < plane.width else { continue }
                    let val = argb[row * stride + col]
                    let a = UInt8((val >> 24) & 0xFF)
                    let r = UInt8((val >> 16) & 0xFF)
                    let g = UInt8((val >> 8) & 0xFF)
                    let b = UInt8(val & 0xFF)
                    let dst = (py * plane.width + px) * 4
                    if a == 0 {
                        plane.rgba[dst] = 0
                        plane.rgba[dst + 1] = 0
                        plane.rgba[dst + 2] = 0
                        plane.rgba[dst + 3] = 0
                    } else if a == 255 {
                        plane.rgba[dst] = r
                        plane.rgba[dst + 1] = g
                        plane.rgba[dst + 2] = b
                        plane.rgba[dst + 3] = 255
                    } else {
                        let ai = UInt16(a)
                        plane.rgba[dst] = UInt8((UInt16(r) * ai + 127) / 255)
                        plane.rgba[dst + 1] = UInt8((UInt16(g) * ai + 127) / 255)
                        plane.rgba[dst + 2] = UInt8((UInt16(b) * ai + 127) / 255)
                        plane.rgba[dst + 3] = a
                    }
                }
            }
            plane.visible = true
            planes[planeIdx] = plane

        case UInt8(BD_ARGB_OVERLAY_FLUSH.rawValue):
            flushOrDeferLocked(pts: ev.pts)

        default:
            break
        }
    }

    private func wipeRect(in plane: inout OverlayPlane, x: Int, y: Int, w: Int, h: Int) {
        let xStart = max(0, x)
        let yStart = max(0, y)
        let xEnd = min(plane.width, x + w)
        let yEnd = min(plane.height, y + h)
        guard xStart < xEnd, yStart < yEnd else { return }
        let rowBytes = (xEnd - xStart) * 4
        plane.rgba.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            for py in yStart..<yEnd {
                let offset = (py * plane.width + xStart) * 4
                memset(base.advanced(by: offset), 0, rowBytes)
            }
        }
    }

    private func drawRLE(
        in plane: inout OverlayPlane,
        rle: UnsafePointer<BD_PG_RLE_ELEM>,
        x0: Int,
        y0: Int,
        w: Int,
        h: Int
    ) {
        let total = w * h
        var drawn = 0
        var idx = 0
        while drawn < total {
            let elem = rle[idx]
            idx += 1
            let runLen = Int(elem.len)
            if runLen == 0 { break }
            let colorIdx = Int(elem.color & 0xFF) * 4
            let pr = plane.paletteRGBA[colorIdx]
            let pg = plane.paletteRGBA[colorIdx + 1]
            let pb = plane.paletteRGBA[colorIdx + 2]
            let pa = plane.paletteRGBA[colorIdx + 3]

            let count = min(runLen, total - drawn)
            for _ in 0..<count {
                let lx = drawn % w
                let ly = drawn / w
                let px = x0 + lx
                let py = y0 + ly
                if px >= 0, px < plane.width, py >= 0, py < plane.height {
                    let dst = (py * plane.width + px) * 4
                    plane.rgba[dst] = pr
                    plane.rgba[dst + 1] = pg
                    plane.rgba[dst + 2] = pb
                    plane.rgba[dst + 3] = pa
                }
                drawn += 1
            }
        }
    }

    private func flushOrDeferLocked(pts: Int64) {
        if pts > 0, presentationPTS90kHz >= 0, pts > presentationPTS90kHz + 4500 {
            pendingFlushPTS = pts
            return
        }
        pendingFlushPTS = nil
        compositePlanesLocked()
    }

    private func compositePlanesLocked() {
        // Composite only PG (0) and IG (1) on top of video; BG (2) sits behind video per Blu-ray spec.
        let order = [
            Int(BD_OVERLAY_PG.rawValue),
            Int(BD_OVERLAY_IG.rawValue)
        ]
        let visiblePlanes = order.compactMap { idx -> OverlayPlane? in
            guard let p = planes[idx], p.visible, p.width > 0, p.height > 0 else { return nil }
            return p
        }
        guard !visiblePlanes.isEmpty else {
            overlay.clear()
            return
        }
        let maxW = visiblePlanes.map(\.width).max() ?? 0
        let maxH = visiblePlanes.map(\.height).max() ?? 0
        guard maxW > 0, maxH > 0 else {
            overlay.clear()
            return
        }

        if visiblePlanes.count == 1, let single = visiblePlanes.first, single.width == maxW, single.height == maxH {
            overlay.updateCanvas(width: maxW, height: maxH, rgba: Data(single.rgba))
            return
        }

        var out = [UInt8](repeating: 0, count: maxW * maxH * 4)
        for plane in visiblePlanes {
            for py in 0..<plane.height {
                for px in 0..<plane.width {
                    let sIdx = (py * plane.width + px) * 4
                    let sa = plane.rgba[sIdx + 3]
                    if sa == 0 { continue }
                    let dIdx = (py * maxW + px) * 4
                    if sa == 255 {
                        out[dIdx] = plane.rgba[sIdx]
                        out[dIdx + 1] = plane.rgba[sIdx + 1]
                        out[dIdx + 2] = plane.rgba[sIdx + 2]
                        out[dIdx + 3] = 255
                    } else {
                        let invA = UInt16(255 - sa)
                        out[dIdx] = UInt8(min(255, Int(plane.rgba[sIdx]) + (Int(out[dIdx]) * Int(invA) + 127) / 255))
                        out[dIdx + 1] = UInt8(min(255, Int(plane.rgba[sIdx + 1]) + (Int(out[dIdx + 1]) * Int(invA) + 127) / 255))
                        out[dIdx + 2] = UInt8(min(255, Int(plane.rgba[sIdx + 2]) + (Int(out[dIdx + 2]) * Int(invA) + 127) / 255))
                        out[dIdx + 3] = UInt8(min(255, Int(sa) + (Int(out[dIdx + 3]) * Int(invA) + 127) / 255))
                    }
                }
            }
        }
        overlay.updateCanvas(width: maxW, height: maxH, rgba: Data(out))
    }
}

final class BlurayCallbackBox: @unchecked Sendable {
    let condition = NSCondition()
    var closed = false
    var inFlightCount = 0
    weak var owner: BlurayMenuSource?

    init(owner: BlurayMenuSource?) {
        self.owner = owner
    }

    func markClosedAndWait() {
        condition.lock()
        closed = true
        while inFlightCount > 0 {
            condition.wait()
        }
        owner = nil
        condition.unlock()
    }

    func perform(_ body: (BlurayMenuSource?) -> Void) {
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        inFlightCount += 1
        let target = owner
        condition.unlock()

        defer {
            condition.lock()
            inFlightCount -= 1
            if inFlightCount == 0 {
                condition.broadcast()
            }
            condition.unlock()
        }

        body(target)
    }
}

private func blurayYUVOverlayCallback(handle: UnsafeMutableRawPointer?, event: UnsafePointer<BD_OVERLAY>?) {
    guard let handle, let event else { return }
    let box = Unmanaged<BlurayCallbackBox>.fromOpaque(handle).takeUnretainedValue()
    box.perform { $0?.handleYUVOverlay(event.pointee) }
}

private func blurayARGBOverlayCallback(handle: UnsafeMutableRawPointer?, event: UnsafePointer<BD_ARGB_OVERLAY>?) {
    guard let handle, let event else { return }
    let box = Unmanaged<BlurayCallbackBox>.fromOpaque(handle).takeUnretainedValue()
    box.perform { $0?.handleARGBOverlay(event.pointee) }
}
