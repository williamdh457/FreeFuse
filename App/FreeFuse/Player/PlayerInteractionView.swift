import AppKit
import FuseCore
import SwiftUI

/// Native AppKit interaction layer between `MetalVideoView` and `PlayerOverlay`.
/// Handles video-canvas click/double-click, window drag, scroll-wheel volume/seek,
/// file drag-and-drop, right-click context menu, and cursor tracking.
@MainActor
final class PlayerInteractionView: NSView {
    weak var player: PlayerController?

    private var trackingArea: NSTrackingArea?
    private var pendingClickWork: DispatchWorkItem?
    private var holdWork: DispatchWorkItem?
    private var holdToken: UUID?
    private var consumedHold = false
    private var mouseDownPoint: NSPoint = .zero
    private var didDragWindow = false
    private var scrollSeekAccumulator: Double = 0
    private var lastScrollSeekCommit: TimeInterval = 0
    private var pinchBaseZoom: Double = 1.0

    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        registerForDraggedTypes([.fileURL])
    }

    // MARK: - Cursor Tracking

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        player?.isMouseInsideWindow = true
        player?.flashControls()
    }

    override func mouseMoved(with event: NSEvent) {
        guard let player else { return }
        player.isMouseInsideWindow = true
        if !isPointInSidebar(event.locationInWindow, player: player) {
            player.flashControls()
        }
        if player.isInDiscMenu, let pt = normalizedVideoPoint(for: event) {
            player.discMenuMouseMoved(normalized: pt)
        }
    }

    override func mouseExited(with event: NSEvent) {
        player?.isMouseInsideWindow = false
    }

    // MARK: - Click / Double-Click / Window Drag

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if let window {
            NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: window)
        }
        cancelHold()
        pendingClickWork?.cancel()
        if let newWindow {
            NotificationCenter.default.addObserver(self, selector: #selector(windowLostFocus),
                                                   name: NSWindow.didResignKeyNotification, object: newWindow)
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowLostFocus() {
        cancelHold()
        pendingClickWork?.cancel()
    }

    private func cancelHold() {
        holdWork?.cancel()
        holdWork = nil
        if let holdToken { player?.endHoldSpeed(holdToken) }
        holdToken = nil
    }

    override func mouseDown(with event: NSEvent) {
        cancelHold()
        consumedHold = false
        mouseDownPoint = event.locationInWindow
        didDragWindow = false
        if event.clickCount >= 2 {
            pendingClickWork?.cancel()
            pendingClickWork = nil
            player?.toggleFullScreen()
        } else if let player, player.isPlaying, !player.isInDiscMenu, player.sidebar == .none {
            let epoch = player.playbackEpoch
            let work = DispatchWorkItem { [weak self, weak player] in
                guard let self, let player, player.playbackEpoch == epoch,
                      let token = player.beginHoldSpeed() else { return }
                self.holdToken = token
                self.consumedHold = true
            }
            holdWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let player, !didDragWindow, !consumedHold else { return }
        let dx = event.locationInWindow.x - mouseDownPoint.x
        let dy = event.locationInWindow.y - mouseDownPoint.y
        if hypot(dx, dy) > 4 {
            cancelHold()
            guard !player.isFullScreen else { return }
            didDragWindow = true
            pendingClickWork?.cancel()
            pendingClickWork = nil
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        cancelHold()
        guard !consumedHold, !didDragWindow, event.clickCount < 2 else { return }
        if let player, player.isInDiscMenu, let pt = normalizedVideoPoint(for: event) {
            pendingClickWork?.cancel()
            pendingClickWork = nil
            player.discMenuMouseClicked(normalized: pt)
            return
        }
        pendingClickWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let player = self?.player else { return }
            if player.sidebar != .none {
                withAnimation(.easeInOut(duration: 0.2)) { player.sidebar = .none }
            } else {
                player.togglePlay()
            }
        }
        pendingClickWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
    }

    // MARK: - Scroll Wheel (Volume & Seek)

    private func isPointInSidebar(_ locationInWindow: NSPoint, player: PlayerController) -> Bool {
        guard player.sidebar != .none else { return false }
        if player.isHoveringSidebar { return true }
        let local = convert(locationInWindow, from: nil)
        return local.x >= bounds.width - PlayerOverlayLayout.sidebarWidth
    }

    override func scrollWheel(with event: NSEvent) {
        guard let player else { return }
        // Never hijack scroll wheel events originating inside the right sidebar (including overscroll bounce).
        if isPointInSidebar(event.locationInWindow, player: player) { return }
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        if abs(dy) >= abs(dx), abs(dy) > 0.2 {
            let scale = event.hasPreciseScrollingDeltas ? 0.004 : 0.04
            player.setVolume(player.volume + Double(dy) * scale)
        } else if abs(dx) > abs(dy), abs(dx) > 0.2 {
            let dir = event.isDirectionInvertedFromDevice ? -dx : dx
            let scale = event.hasPreciseScrollingDeltas ? 0.12 : 1.2
            scrollSeekAccumulator += Double(dir) * scale
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastScrollSeekCommit > 0.08 || event.phase == .ended || event.momentumPhase == .ended {
                let target = player.position + scrollSeekAccumulator
                scrollSeekAccumulator = 0
                lastScrollSeekCommit = now
                player.seek(to: target, showOSD: true)
            }
        }
    }

    override func magnify(with event: NSEvent) {
        guard let player else { return }
        if isPointInSidebar(event.locationInWindow, player: player) { return }
        if event.phase == .began {
            pinchBaseZoom = player.zoom
        }
        var next = min(2.5, max(1.0, pinchBaseZoom * (1.0 + Double(event.magnification))))
        if (event.phase == .ended || event.phase == .cancelled), next < 1.04 {
            next = 1.0
        }
        pinchBaseZoom = next
        player.setZoom(next, showOSD: true)
    }

    // MARK: - Drag and Drop

    private func droppedFileURLs(from info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    private func isSupportedDrop(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "xml" || QuickPlayback.subtitleExtensions.contains(ext) || QuickPlayback.videoExtensions.contains(ext)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        droppedFileURLs(from: sender).contains(where: isSupportedDrop) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let player else { return false }
        let urls = droppedFileURLs(from: sender)
        var handled = false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if ext == "xml" {
                player.loadDanmaku(url: url)
                handled = true
            } else if QuickPlayback.subtitleExtensions.contains(ext) {
                player.loadExternalSubtitle(url: url)
                handled = true
            } else if QuickPlayback.videoExtensions.contains(ext) {
                player.open(.url(url), start: nil, queue: [], history: [])
                handled = true
                break
            }
        }
        return handled
    }

    // MARK: - Right-Click Context Menu

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let player else { return nil }
        let menu = NSMenu(title: "播放器菜单")

        menu.addItem(makeItem(player.isPlaying ? "暂停" : "播放") { player.togglePlay() })
        menu.addItem(.separator())

        // Audio Tracks
        let audioItem = NSMenuItem(title: "音轨", action: nil, keyEquivalent: "")
        let audioMenu = NSMenu(title: "音轨")
        if player.audioOptions.isEmpty {
            let empty = NSMenuItem(title: "无可用音轨", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            audioMenu.addItem(empty)
        } else {
            for t in player.audioOptions {
                let title = t.detail.isEmpty ? t.title : "\(t.title)（\(t.detail)）"
                let item = makeItem(title, checked: t.audioIndex == player.selectedAudio) {
                    if let idx = t.audioIndex, idx >= 0 { player.selectAudio(idx) }
                }
                audioMenu.addItem(item)
            }
        }
        audioMenu.addItem(.separator())
        audioMenu.addItem(makeItem("添加外挂音轨…") { player.loadExternalAudio() })
        audioItem.submenu = audioMenu
        menu.addItem(audioItem)

        // Subtitle Tracks
        let subItem = NSMenuItem(title: "字幕", action: nil, keyEquivalent: "")
        let subMenu = NSMenu(title: "字幕")
        subMenu.addItem(makeItem("关", checked: player.selectedSubtitle == nil) { player.selectSubtitle(nil) })
        for t in player.subtitleOptions {
            let title = t.detail.isEmpty ? t.title : "\(t.title)（\(t.detail)）"
            subMenu.addItem(makeItem(title, checked: t.source == player.selectedSubtitle) {
                player.selectSubtitle(t.source)
            })
        }
        subMenu.addItem(.separator())
        subMenu.addItem(makeItem(player.subtitlesVisible ? "隐藏字幕" : "显示字幕") { player.toggleSubtitles() })
        subMenu.addItem(makeItem("从文件载入字幕…") { player.loadExternalSubtitle() })
        subItem.submenu = subMenu
        menu.addItem(subItem)

        // Secondary Subtitle
        let secSubItem = NSMenuItem(title: "第二字幕", action: nil, keyEquivalent: "")
        let secSubMenu = NSMenu(title: "第二字幕")
        secSubMenu.addItem(makeItem("关", checked: !player.secondarySubtitleEnabled || player.selectedSecondarySubtitle == nil) {
            player.setSecondarySubtitleEnabled(false)
        })
        for t in player.subtitleOptions where t.source != player.selectedSubtitle {
            let title = t.detail.isEmpty ? t.title : "\(t.title)（\(t.detail)）"
            secSubMenu.addItem(makeItem(title, checked: player.secondarySubtitleEnabled && t.source == player.selectedSecondarySubtitle) {
                player.selectSecondarySubtitle(t.source)
            })
        }
        secSubMenu.addItem(.separator())
        secSubMenu.addItem(makeItem("顶部显示（默认）", checked: !player.secondarySubtitleAtBottom) {
            player.setSecondarySubtitleLayout(atBottom: false)
        })
        secSubMenu.addItem(makeItem("底部双行显示", checked: player.secondarySubtitleAtBottom) {
            player.setSecondarySubtitleLayout(atBottom: true)
        })
        secSubMenu.addItem(.separator())
        secSubMenu.addItem(makeItem("载入第二外挂字幕…") { player.loadExternalSecondarySubtitle() })
        secSubItem.submenu = secSubMenu
        menu.addItem(secSubItem)

        // Danmaku
        let dmItem = NSMenuItem(title: "弹幕", action: nil, keyEquivalent: "")
        let dmMenu = NSMenu(title: "弹幕")
        dmMenu.addItem(makeItem("载入本地 XML 弹幕…") { player.loadDanmaku() })
        if player.danmakuPath != nil {
            dmMenu.addItem(makeItem(player.danmakuVisible ? "隐藏弹幕" : "显示弹幕", checked: player.danmakuVisible) { player.toggleDanmaku() })
            dmMenu.addItem(makeItem("清除弹幕") { player.clearDanmaku() })
        }
        dmItem.submenu = dmMenu
        menu.addItem(dmItem)

        menu.addItem(.separator())

        // Aspect Ratio
        let aspectItem = NSMenuItem(title: "宽高比", action: nil, keyEquivalent: "")
        let aspectMenu = NSMenu(title: "宽高比")
        for a in AspectOverride.allCases {
            let label = a == .auto ? "自动" : a.rawValue
            aspectMenu.addItem(makeItem(label, checked: player.aspect == a) { player.setAspect(a) })
        }
        aspectItem.submenu = aspectMenu
        menu.addItem(aspectItem)

        // Rotation & Flip
        let rotItem = NSMenuItem(title: "旋转与翻转", action: nil, keyEquivalent: "")
        let rotMenu = NSMenu(title: "旋转与翻转")
        rotMenu.addItem(makeItem("顺时针旋转 90°（当前 \(player.userRotation)°）") { player.rotateVideoClockwise() })
        rotMenu.addItem(makeItem("水平翻转", checked: player.flipHorizontal) { player.toggleFlipHorizontal() })
        rotMenu.addItem(makeItem("垂直翻转", checked: player.flipVertical) { player.toggleFlipVertical() })
        rotMenu.addItem(.separator())
        rotMenu.addItem(makeItem("重置旋转与翻转") { player.resetVideoGeometry() })
        rotItem.submenu = rotMenu
        menu.addItem(rotItem)

        // Window Size
        let sizeItem = NSMenuItem(title: "窗口大小", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu(title: "窗口大小")
        sizeMenu.addItem(makeItem("半倍大小 (50%)") { player.resizeWindow(scale: 0.5) })
        sizeMenu.addItem(makeItem("原始大小 (100%)") { player.resizeWindow(scale: 1.0) })
        sizeMenu.addItem(makeItem("双倍大小 (200%)") { player.resizeWindow(scale: 2.0) })
        sizeMenu.addItem(.separator())
        sizeMenu.addItem(makeItem("适应屏幕") { player.fitWindowToScreen() })
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        menu.addItem(.separator())
        menu.addItem(makeItem("截取画面到桌面") { player.captureSnapshot() })
        menu.addItem(makeItem("复制当前帧") { player.captureSnapshot(copyOnly: true) })
        let abLabel = player.loopA == nil ? "A-B 循环：设起点 A" : (player.loopB == nil ? "A-B 循环：设终点 B" : "取消 A-B 循环")
        menu.addItem(makeItem(abLabel, checked: player.loopA != nil) { player.toggleABLoop() })
        menu.addItem(makeItem("添加当前时间书签") { player.addBookmark() })

        let sleepItem = NSMenuItem(title: "睡眠定时", action: nil, keyEquivalent: "")
        let sleepMenu = NSMenu(title: "睡眠定时")
        sleepMenu.addItem(makeItem("关闭", checked: player.sleepTimer == .off) { player.cancelSleepTimer() })
        sleepMenu.addItem(.separator())
        for m in [15, 30, 45, 60] {
            sleepMenu.addItem(makeItem("\(m) 分钟后暂停") { player.setSleepTimer(minutes: m) })
        }
        sleepMenu.addItem(makeItem("本集结束后暂停", checked: player.sleepTimer == .afterCurrent) { player.setSleepTimer(minutes: nil) })
        sleepItem.submenu = sleepMenu
        menu.addItem(sleepItem)

        menu.addItem(.separator())
        if let dm = player.discMenu, dm.hasInteractiveMenus {
            let dmItem = NSMenuItem(title: "光盘交互菜单", action: nil, keyEquivalent: "")
            let dmMenu = NSMenu(title: "光盘交互菜单")
            dmMenu.addItem(makeItem("主菜单") { player.openDiscTopMenu() })
            dmMenu.addItem(makeItem("弹出菜单") { player.openDiscPopupMenu() })
            dmItem.submenu = dmMenu
            menu.addItem(dmItem)
        }
        let pluginItems = PluginManager.shared.menuItems
        if !pluginItems.isEmpty {
            let pItem = NSMenuItem(title: "插件", action: nil, keyEquivalent: "")
            let pMenu = NSMenu(title: "插件")
            for item in pluginItems {
                pMenu.addItem(makeItem(item.title) { PluginManager.shared.triggerMenuItem(id: item.id, targetPlayer: player) })
            }
            pItem.submenu = pMenu
            menu.addItem(pItem)
        }
        menu.addItem(makeItem("画中画", checked: player.pictureInPictureActive) { player.togglePiP() })
        menu.addItem(makeItem("窗口置顶", checked: player.floatOnTop) { player.toggleFloat() })
        menu.addItem(makeItem(player.isFullScreen ? "退出全屏" : "进入全屏", checked: player.isFullScreen) { player.toggleFullScreen() })
        menu.addItem(makeItem("播放统计", checked: player.showHUD) { player.perform(.hud) })

        return menu
    }

    private func normalizedVideoPoint(for event: NSEvent) -> CGPoint? {
        guard let player else { return nil }
        let p = convert(event.locationInWindow, from: nil)
        let scale = window?.backingScaleFactor ?? 1
        let vr = player.videoView.videoRect
        let rectPts = CGRect(x: vr.minX / scale, y: vr.minY / scale, width: vr.width / scale, height: vr.height / scale)
        guard rectPts.width > 1, rectPts.height > 1, rectPts.contains(p) else { return nil }
        let nx = min(1.0, max(0.0, Double((p.x - rectPts.minX) / rectPts.width)))
        let ny = min(1.0, max(0.0, Double(1.0 - (p.y - rectPts.minY) / rectPts.height)))
        let mapped: (x: Double, y: Double)
        if let overlay = player.discMenu?.overlay {
            mapped = overlay.mapScreenPointToCanvas(normalizedX: nx, normalizedY: ny)
        } else {
            let transform = DiscOverlayTransform(
                rotation: player.userRotation,
                flipH: player.flipHorizontal,
                flipV: player.flipVertical
            )
            mapped = transform.mapNormalizedPoint(x: nx, y: ny)
        }
        return CGPoint(x: mapped.x, y: mapped.y)
    }

    private func makeItem(_ title: String, checked: Bool = false, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = ActionMenuItem(title: title, handler: action)
        item.state = checked ? .on : .off
        return item
    }
}

@MainActor
private final class ActionMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        self.target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func invoke() { handler() }
}
