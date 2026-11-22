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
        player?.isMouseInsideWindow = true
        player?.flashControls()
    }

    override func mouseExited(with event: NSEvent) {
        player?.isMouseInsideWindow = false
    }

    // MARK: - Click / Double-Click / Window Drag

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = event.locationInWindow
        didDragWindow = false
        if event.clickCount >= 2 {
            pendingClickWork?.cancel()
            pendingClickWork = nil
            player?.toggleFullScreen()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let player, !player.isFullScreen, !didDragWindow else { return }
        let dx = event.locationInWindow.x - mouseDownPoint.x
        let dy = event.locationInWindow.y - mouseDownPoint.y
        if hypot(dx, dy) > 4 {
            didDragWindow = true
            pendingClickWork?.cancel()
            pendingClickWork = nil
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !didDragWindow, event.clickCount < 2 else { return }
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

    override func scrollWheel(with event: NSEvent) {
        guard let player else { return }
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
        return QuickPlayback.subtitleExtensions.contains(ext) || QuickPlayback.videoExtensions.contains(ext)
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
            if QuickPlayback.subtitleExtensions.contains(ext) {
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
        menu.addItem(makeItem("画中画", checked: player.pictureInPictureActive) { player.togglePiP() })
        menu.addItem(makeItem("窗口置顶", checked: player.floatOnTop) { player.toggleFloat() })
        menu.addItem(makeItem(player.isFullScreen ? "退出全屏" : "进入全屏", checked: player.isFullScreen) { player.toggleFullScreen() })
        menu.addItem(makeItem("播放统计", checked: player.showHUD) { player.perform(.hud) })

        return menu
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
