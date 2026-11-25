import AppKit
import Combine
import FreeFuseBackend
import MediaLibrary
import SwiftUI

// Apple TV–style ten-foot interface driven by a remote: a borderless full-screen window with
// top tabs, big shelves / grids and an explicit 2D focus engine (macOS SwiftUI has no directional focus).

@MainActor
final class TVMode: ObservableObject {
    static let shared = TVMode()

    @Published var tab: TVTab = .home
    @Published private(set) var stack: [TVScreen] = [.tab(.home)]
    @Published private(set) var rows: [TVRow] = []
    @Published private(set) var header: TVHeader?
    /// row -1 = tab bar.
    @Published var focusRow = 0 { didSet { syncLastInfoItem() } }
    @Published var focusCol = 0 { didSet { syncLastInfoItem() } }
    /// Tab-bar focus is on the top-right "desktop mode" button instead of a tab.
    @Published var desktopButtonFocused = false
    @Published private(set) var isActive = false
    @Published private(set) var isDemo = false
    @Published var loading = false
    @Published var gridColumns: Int = 6
    @Published var sortOrder: LibrarySortOrder = AppModel.shared.prefs.sortOrder
    @Published var sortAscending: Bool = true
    /// True 3D SceneKit Cover Flow controller.
    let coverFlow = TVCoverFlowController()
    @Published var browseStyle: TVBrowseStyle = TVBrowseStyle(rawValue: UserDefaults.standard.string(forKey: "tv.browseStyle") ?? "") ?? .coverFlow {
        didSet { UserDefaults.standard.set(browseStyle.rawValue, forKey: "tv.browseStyle") }
    }
    @Published var coverShape: TVCoverShape = TVCoverShape(rawValue: UserDefaults.standard.string(forKey: "tv.coverShape") ?? "") ?? .poster {
        didSet { UserDefaults.standard.set(coverShape.rawValue, forKey: "tv.coverShape") }
    }
    var pendingCoverIndex: Int?
    /// Search text (on-screen keys, a hardware keyboard or voice).
    @Published private(set) var query = ""
    /// True for a few seconds after the mouse moved: hover may move focus, the cursor is visible.
    @Published private(set) var mouseActive = false
    @Published private(set) var lastInfoItem: TVItem?

    private var mouseMonitor: Any?
    private var mouseIdle: DispatchWorkItem?
    private var searchWork: DispatchWorkItem?
    private var tabReloadWork: DispatchWorkItem?

    private var window: TVWindow?
    private var columnMemory: [String: Int] = [:]
    /// Initial column for a row the first time it is entered (e.g. the selected source pill).
    private var columnHints: [String: Int] = [:]
    private var model: AppModel { AppModel.shared }
    private var loadToken = 0
    private var modelObservers: Set<AnyCancellable> = []

    var screen: TVScreen { stack.last ?? .tab(.home) }
    var visibleTabs: [TVTab] { isDemo ? [.shows] : TVTab.allCases }
    var isTabScreen: Bool { if case .tab = screen { true } else { false } }
    var coverFlowRowIndex: Int? { rows.firstIndex { $0.style == .coverflow } }
    var isCoverFlowScreen: Bool { (screen == .tab(.movies) || screen == .tab(.shows)) && coverFlowRowIndex != nil }
    var isGridTab: Bool {
        if isCoverFlowScreen { return false }
        switch screen {
        case .tab(.movies), .tab(.shows), .tab(.watchlist), .tab(.favorites): return true
        default: return false
        }
    }

    var focusedItem: TVItem? {
        guard rows.indices.contains(focusRow), rows[focusRow].items.indices.contains(focusCol) else { return nil }
        return rows[focusRow].items[focusCol]
    }

    /// What the header, backdrop and info panel describe. On Cover Flow screens this tracks the
    /// centered cover; on `.series` detail screens, focusing an episode dynamically updates the panel;
    /// on the tab bar or source pills, preserve `lastInfoItem`.
    var infoItem: TVItem? {
        if let r = coverFlowRowIndex {
            let items = rows[r].items
            return items.indices.contains(coverFlow.centeredIndex) ? items[coverFlow.centeredIndex] : nil
        }
        if case .series = screen,
           rows.indices.contains(focusRow),
           rows[focusRow].id.hasPrefix("episodes-") {
            return focusedItem
        }
        if focusRow == -1 || rows[safe: focusRow]?.id == "sources" {
            return lastInfoItem
        }
        return focusedItem
    }

    func isKeyWindow(_ w: NSWindow?) -> Bool { w != nil && w === window && isActive }

    // MARK: Window

    func toggle() { isActive ? hide() : show() }

    func showDemo() {
        if !isDemo {
            isDemo = true
            resetNavigation(to: .shows)
        }
        show()
    }

    func show() {
        observeModel()
        RemoteInput.shared.start()
        if window == nil {
            let w = TVWindow(contentRect: NSScreen.main?.frame ?? .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            w.backgroundColor = .black
            w.isReleasedWhenClosed = false
            w.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
            w.contentView = NSHostingView(rootView: TVRootView().environmentObject(self).environmentObject(model))
            w.onClose = { [weak self] in self?.hide() }
            w.acceptsMouseMovedEvents = true
            window = w
        }
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .scrollWheel]) { [weak self] e in
                if let self, e.window === self.window { self.mouseMoved() }
                return e
            }
        }
        window?.setFrame(NSScreen.main?.frame ?? .zero, display: true)
        isActive = true
        if AppLaunchPolicy.suppressesForegroundActivation {
            NSApp.presentationOptions = []
            window?.orderBack(nil)
        } else {
            NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        if rows.isEmpty { Task { await reload() } }
    }

    /// Cursor shows while the mouse is used and hides again after 3 s idle (tvOS has no pointer).
    private func mouseMoved() {
        if !mouseActive { mouseActive = true }
        mouseIdle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isActive else { return }
            self.mouseActive = false
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        mouseIdle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Hover focus — only while the mouse is really being used, so content scrolling under a parked
    /// cursor never steals focus from the remote.
    func hover(row: Int, col: Int) {
        guard mouseActive, desktopButtonFocused || row != focusRow || col != focusCol else { return }
        desktopButtonFocused = false
        focusRow = row
        focusCol = col
    }

    // MARK: Search text

    var isSearch: Bool { screen == .tab(.search) }

    /// Hardware keyboard typing on the search screen. Returns true when the event was consumed.
    func handleText(_ e: NSEvent) -> Bool {
        guard isActive, isSearch, e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if e.keyCode == 51 { if query.isEmpty { return false }; setQuery(String(query.dropLast())); return true }
        if e.keyCode == 49 { setQuery(query + " "); return true }
        guard let chars = e.characters, !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
        setQuery(query + chars)
        return true
    }

    func setQuery(_ q: String) {
        query = q
        searchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { await self?.reload(restoreFocus: true) } }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func startVoice() {
        guard !isDemo else { return }
        if !isSearch { select(tab: .search, immediate: true) }
        VoiceDictation.shared.toggle(onPartial: { [weak self] t in self?.setQuery(t) },
                                     onFinish: { [weak self] t in if !t.isEmpty { self?.setQuery(t) } })
    }

    func playerClosed() {
        if AppLaunchPolicy.suppressesForegroundActivation {
            window?.orderBack(nil)
        } else {
            window?.makeKeyAndOrderFront(nil)
        }
        Task { await reload(restoreFocus: true) }
    }

    func hide() {
        isActive = false
        desktopButtonFocused = false
        coverFlow.stop()
        tabReloadWork?.cancel()
        tabReloadWork = nil
        window?.orderOut(nil)
        NSApp.presentationOptions = []
        if isDemo {
            isDemo = false
            resetNavigation(to: .home)
        }
    }

    private func resetNavigation(to tab: TVTab) {
        loadToken += 1
        tabReloadWork?.cancel()
        tabReloadWork = nil
        searchWork?.cancel()
        stack = [.tab(tab)]
        self.tab = tab
        rows = []
        header = nil
        lastInfoItem = nil
        loading = false
        desktopButtonFocused = false
        focusRow = 0
        focusCol = 0
        columnMemory.removeAll()
        columnHints.removeAll()
        savedFocus.removeAll()
        pendingCoverIndex = nil
        coverFlow.stop()
    }

    // MARK: Remote

    func handle(_ cmd: RemoteCommand) {
        if cmd == .home {
            if isActive, isDemo {
                desktopButtonFocused = false
                focusRow = 0
                return
            }
            if let p = model.player { p.close() }
            if !isActive { show() }
            lastInfoItem = nil
            stack = [.tab(.home)]; tab = .home
            Task { await reload() }
            return
        }
        // The player window has priority while it is in front.
        if let p = model.player, p.window.isKeyWindow || !NSApp.isActive {
            switch cmd {
            case .select, .playPause: p.togglePlay()
            case .back: if p.showSettings { p.showSettings = false } else { p.close() }
            case .menu: p.perform(.advancedOptions)
            case .left: p.perform(.skipBack)
            case .right: p.perform(.skipForward)
            case .up, .volumeUp: p.perform(.volumeUp)
            case .down, .volumeDown: p.perform(.volumeDown)
            default: break
            }
            return
        }
        guard isActive else { return }
        if cmd == .voice { startVoice(); return }
        if VoiceDictation.shared.isListening, cmd == .select || cmd == .back { VoiceDictation.shared.stop(); return }
        switch cmd {
        case .up: moveFocus(dRow: -1)
        case .down: moveFocus(dRow: 1)
        case .left: moveFocus(dCol: -1)
        case .right: moveFocus(dCol: 1)
        case .select, .playPause: activate()
        case .back, .menu: back()
        default: break
        }
    }

    func remember() {
        if rows.indices.contains(focusRow) { columnMemory[rows[focusRow].id] = focusCol }
    }

    func memory(_ row: Int) -> Int {
        rows.indices.contains(row) ? (columnMemory[rows[row].id] ?? 0) : 0
    }

    private func activate() {
        if focusRow == -1 {
            if desktopButtonFocused { desktopButtonFocused = false; hide() } else { focusRow = 0 }
            return
        }
        guard let item = focusedItem else { return }
        perform(item.action)
    }

    private func back() {
        if stack.count > 1 {
            lastInfoItem = nil
            stack.removeLast()
            Task { await reload(restoreFocus: true) }
        } else if focusRow >= 0 {
            desktopButtonFocused = false
            focusRow = -1
        } else if focusRow == -1 && tab != .home && !isDemo {
            select(tab: .home, immediate: true)
        } else {
            hide()
        }
    }

    func select(tab: TVTab, immediate: Bool = false) {
        guard !isDemo else { return }
        self.tab = tab
        stack = [.tab(tab)]
        columnMemory = [:]
        lastInfoItem = nil
        // Set the tab-bar focus synchronously: a model-driven reload may win the load-token race and
        // restoreFocus would otherwise keep the default row 0.
        focusRow = -1
        focusCol = 0
        tabReloadWork?.cancel()
        if immediate {
            tabReloadWork = nil
            Task { await reload(keepTabFocus: true) }
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.isActive else { return }
                Task { await self.reload(keepTabFocus: true) }
            }
            tabReloadWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }
    }

    func perform(_ action: TVAction) {
        switch action {
        case .openMovie(let id): push(.movie(id))
        case .openSeries(let id): push(.series(id))
        case .play(let ref, let start): model.play(ref, startOverride: start); enterPlayerFullScreen()
        case .playEpisode(let id, let start):
            Task {
                let rest = await model.followingEpisodes(after: id)
                model.play(.episode(id), startOverride: start, queue: rest); enterPlayerFullScreen()
            }
        case .season(let sid, let n): seasonOverride[sid] = n; Task { await reload(restoreFocus: true) }
        case .watched(let ref, let on):
            model.setWatched(ref, on)
            Task {
                try? await Task.sleep(nanoseconds: 120_000_000)
                await reload(restoreFocus: true)
            }
        case .watchlist(let ref, let on):
            model.setWatchlisted(ref, on)
            Task {
                try? await Task.sleep(nanoseconds: 120_000_000)
                await reload(restoreFocus: true)
            }
        case .favorite(let ref, let on):
            model.setFavorite(ref, on)
            Task {
                try? await Task.sleep(nanoseconds: 120_000_000)
                await reload(restoreFocus: true)
            }
        case .trailer(let url): NSWorkspace.shared.open(url)
        case .key(let k): setQuery(query + k)
        case .backspace: if !query.isEmpty { setQuery(String(query.dropLast())) }
        case .clearQuery: setQuery("")
        case .voice: startVoice()
        case .setting(let id): TVContent.applySetting(id); Task { await reload(restoreFocus: true) }
        case .scope(let scope):
            model.scope = scope
        case .toggleSort:
            let all = LibrarySortOrder.allCases
            sortOrder = all[((all.firstIndex(of: sortOrder) ?? 0) + 1) % all.count]
            Task { await reload(restoreFocus: true) }
        case .toggleSortDirection:
            sortAscending.toggle()
            Task { await reload(restoreFocus: true) }
        case .toggleBrowseStyle:
            browseStyle = browseStyle == .coverFlow ? .grid : .coverFlow
            Task { await reload(restoreFocus: true) }
        case .exitTV: hide()
        case .none: break
        }
    }

    private var seasonOverride: [Int64: Int] = [:]
    private var savedFocus: [Int: (Int, Int)] = [:]

    private func push(_ s: TVScreen) {
        savedFocus[stack.count - 1] = (focusRow, focusCol)
        lastInfoItem = nil
        stack.append(s)
        columnMemory = [:]
        focusRow = 0; focusCol = 0
        Task { await reload() }
    }

    /// The library model changes outside TV mode (first scan, source added, scan finished). Refresh
    /// the visible screen once things settle.
    private func observeModel() {
        guard modelObservers.isEmpty else { return }
        let model = AppModel.shared
        model.$scopeEntries
            .removeDuplicates()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !self.isDemo,
                      self.screen == .tab(.movies) || self.screen == .tab(.shows) else { return }
                Task { await self.reload(restoreFocus: true) }
            }
            .store(in: &modelObservers)
        model.$resolvedScope
            .removeDuplicates()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !self.isDemo else { return }
                Task { await self.reload(restoreFocus: true) }
            }
            .store(in: &modelObservers)
        model.$refreshToken
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !self.isDemo else { return }
                Task { await self.reload(restoreFocus: true) }
            }
            .store(in: &modelObservers)

        let nc = NotificationCenter.default
        nc.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                self.window?.setFrame(NSScreen.main?.frame ?? .zero, display: true)
            }
            .store(in: &modelObservers)
        nc.publisher(for: NSApplication.didResignActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                NSApp.presentationOptions = []
            }
            .store(in: &modelObservers)
        nc.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !AppLaunchPolicy.suppressesForegroundActivation else { return }
                NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
            }
            .store(in: &modelObservers)
    }

    private func enterPlayerFullScreen() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for _ in 0..<20 {
                if let p = self.model.player, p.window.isVisible {
                    p.tvMode = true
                    if !p.isFullScreen { p.toggleFullScreen() }
                    return
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if let p = self.model.player {
                p.tvMode = true
                if !p.isFullScreen { p.toggleFullScreen() }
            }
        }
    }

    // MARK: Loading

    func reload(restoreFocus: Bool = false, keepTabFocus: Bool = false) async {
        loadToken += 1
        let token = loadToken
        loading = true
        let built = if isDemo { TVDemoCatalog.build() } else {
            await TVContent.build(screen, seasonOverride: seasonOverride, query: query)
        }
        guard token == loadToken else { return }
        rows = built.rows
        header = built.header
        columnHints = built.columnHints
        for (k, v) in built.columnHints where columnMemory[k] == nil { columnMemory[k] = v }
        loading = false
        if restoreFocus, let saved = savedFocus[stack.count - 1] {
            focusRow = min(saved.0, rows.count - 1)
            focusCol = max(0, min(saved.1, (rows[safe: focusRow]?.items.count ?? 1) - 1))
            savedFocus[stack.count - 1] = nil
        } else if restoreFocus {
            // -1 means the tab bar; do not clamp it onto the first shelf.
            focusRow = min(max(focusRow, -1), rows.isEmpty ? -1 : rows.count - 1)
            focusCol = max(0, min(focusCol, (rows[safe: focusRow]?.items.count ?? 1) - 1))
        } else if keepTabFocus {
            focusRow = -1; focusCol = 0
        } else {
            focusRow = rows.isEmpty ? -1 : built.initialRow; focusCol = built.initialCol
        }
        syncLastInfoItem()
        if lastInfoItem == nil {
            lastInfoItem = rows.first(where: { $0.id != "sources" && $0.style != .pills && $0.style != .keys && $0.style != .setting })?.items.first
        }
        configureCoverFlow(reset: keepTabFocus)
        if isDemo {
            LaunchMetrics.mark("tv-demo-ready", detail: "shows=\(rows.first?.items.count ?? 0) centered=\(coverFlow.centeredIndex)")
        }
    }

    func openCover(at index: Int) {
        guard let r = coverFlowRowIndex, rows[r].items.indices.contains(index) else { return }
        focusRow = r
        focusCol = index
        coverFlow.jump(to: index)
        perform(rows[r].items[index].action)
    }

    private func configureCoverFlow(reset: Bool) {
        guard let r = coverFlowRowIndex else {
            coverFlow.onCenter = nil
            coverFlow.stop()
            return
        }
        let row = rows[r]
        let pending = pendingCoverIndex
        pendingCoverIndex = nil
        let start = pending ?? (focusRow == r ? focusCol : (columnMemory[row.id] ?? columnHints[row.id] ?? 0))
        coverFlow.onCenter = { [weak self] index in self?.coverFlowCentered(rowID: row.id, index: index) }
        coverFlow.configure(count: row.items.count, start: start, reset: reset || pending != nil)
    }

    private func coverFlowCentered(rowID: String, index: Int) {
        guard let r = rows.firstIndex(where: { $0.id == rowID }),
              let centered = rows[r].items[safe: index] else { return }
        columnMemory[rowID] = index
        if focusRow == r, focusCol != index {
            focusCol = index
        } else if lastInfoItem != centered {
            lastInfoItem = centered
        }
    }

    private func syncLastInfoItem() {
        guard rows.indices.contains(focusRow),
              rows[focusRow].id != "sources",
              rows[focusRow].style != .pills,
              let item = focusedItem else { return }
        lastInfoItem = item
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Borderless windows refuse key status by default.
final class TVWindow: NSWindow {
    var onClose: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) {}   // Esc is handled by RemoteInput
}
