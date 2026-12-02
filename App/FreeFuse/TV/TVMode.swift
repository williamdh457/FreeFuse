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
    private(set) var rowsRevision: Int = 0
    @Published private(set) var header: TVHeader?
    /// row -1 = tab bar.
    @Published var focusRow = 0 { didSet { syncLastInfoItem() } }
    @Published var focusCol = 0 { didSet { syncLastInfoItem() } }
    /// Which top-bar control is focused when `focusRow == -1`.
    @Published var topBarTarget: TVTopBarTarget = .tab
    /// Compact top-right source & browse dropdown state.
    @Published var showSourceDropdown = false
    @Published var dropdownFocusIndex = 0
    @Published private(set) var dropdownItems: [TVItem] = []
    @Published private(set) var dropdownUtilityStartIndex = 0
    /// Active Cover Flow expanded Apple TV+ detail stage (nil when showing covers).
    @Published private(set) var flippedCard: TVFlippedCardState?
    /// Active pushed detail stage when opening a movie/series from Home, Grid, or Search.
    @Published private(set) var detailStage: TVFlippedCardState?
    private var flipDismissWork: DispatchWorkItem?
    /// iPod split-screen Settings source-priority editor state.
    @Published var settingsPriorityFocused = false
    @Published var priorityFocusIndex = 0
    @Published var grabbedSourceID: UUID?
    /// Left QWERTY keyboard + Right poster grid search state.
    @Published var searchInResults = false
    @Published var searchKeyRow = 1
    @Published var searchKeyCol = 0
    @Published var searchResultIndex = 0
    var searchResultColumns = 3

    @Published private(set) var isActive = false
    @Published private(set) var isDemo = false
    @Published var loading = false
    var gridColumns: Int = 6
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
    /// Incremented whenever the query is explicitly cleared externally, so an active IME composition is also cleared.
    @Published private(set) var searchClearToken: Int = 0
    /// True for a few seconds after the mouse moved: hover may move focus, the cursor is visible.
    private(set) var mouseActive = false
    @Published private(set) var lastInfoItem: TVItem?

    private var mouseMonitor: Any?
    private var mouseIdle: DispatchWorkItem?
    private var searchWork: DispatchWorkItem?
    private var tabReloadWork: DispatchWorkItem?

    private var window: TVWindow?
    private var columnMemory: [String: Int] = [:]
    /// Initial column for a row the first time it is entered (e.g. the next episode).
    private var columnHints: [String: Int] = [:]
    private var model: AppModel { AppModel.shared }
    private var loadToken = 0
    private var modelObservers: Set<AnyCancellable> = []

    var screen: TVScreen { stack.last ?? .tab(.home) }
    var visibleTabs: [TVTab] { isDemo ? [.shows] : TVTab.allCases }
    var isTabScreen: Bool { if case .tab = screen { true } else { false } }
    var showsSourceButton: Bool { !isDemo && isTabScreen && tab != .settings }
    var isHomeScreen: Bool { screen == .tab(.home) }
    var isSettingsScreen: Bool { screen == .tab(.settings) }
    var isDetailScreen: Bool {
        switch screen {
        case .movie, .series: true
        case .tab: false
        }
    }
    var searchResults: [TVItem] { isSearch ? (rows.first?.items ?? []) : [] }
    var coverFlowRowIndex: Int? { rows.firstIndex { $0.style == .coverflow } }
    var isCoverFlowScreen: Bool {
        switch screen {
        case .tab(.movies), .tab(.shows), .tab(.favorites), .tab(.watchlist):
            return isDemo || browseStyle == .coverFlow || coverFlowRowIndex != nil
        default:
            return false
        }
    }
    var isGridTab: Bool {
        if isCoverFlowScreen { return false }
        switch screen {
        case .tab(.movies), .tab(.shows), .tab(.watchlist), .tab(.favorites): return true
        default: return false
        }
    }

    var focusedItem: TVItem? {
        if isSearch {
            return searchInResults ? searchResults[safe: searchResultIndex] : nil
        }
        guard rows.indices.contains(focusRow) else { return nil }
        let row = rows[focusRow]
        let col = row.style == .coverflow ? coverFlow.centeredIndex : focusCol
        return row.items[safe: col]
    }

    /// What the header, backdrop and ambient color describe.
    var infoItem: TVItem? {
        if let r = coverFlowRowIndex {
            let items = rows[r].items
            return items.indices.contains(coverFlow.centeredIndex) ? items[coverFlow.centeredIndex] : nil
        }
        if isSearch {
            return searchResults[safe: searchResultIndex] ?? searchResults.first
        }
        if case .series = screen,
           rows.indices.contains(focusRow),
           rows[focusRow].id.hasPrefix("episodes-") {
            return focusedItem
        }
        if focusRow == -1 {
            return lastInfoItem
        }
        return focusedItem
    }

    /// Poster/artwork source used by `TVAmbientColorBackground`.
    var ambientArtworkSource: ArtworkSource? {
        if let item = infoItem {
            return item.image ?? item.wash ?? item.backdrop
        }
        return header?.wash ?? header?.backdrop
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
        if sortOrder != model.prefs.sortOrder {
            sortOrder = model.prefs.sortOrder
        }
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
        let hadRows = !rows.isEmpty
        Task { await reload(restoreFocus: hadRows) }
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
        guard mouseActive, topBarTarget != .tab || row != focusRow || col != focusCol else { return }
        topBarTarget = .tab
        focusRow = row
        focusCol = col
    }

    // MARK: Search text

    var isSearch: Bool { screen == .tab(.search) }

    /// Hardware keyboard typing on the search screen. Returns true when the event was consumed.
    func handleText(_ e: NSEvent) -> Bool {
        guard isActive, isSearch, !showSourceDropdown, flippedCard == nil,
              e.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if e.keyCode == 51 {
            if query.isEmpty { return false }
            if focusRow == -1 || searchInResults {
                focusRow = 0
                searchInResults = false
            }
            setQuery(String(query.dropLast()))
            return true
        }
        if e.keyCode == 49 {
            if searchInResults || focusRow == -1 { return false }
            setQuery(query + " ")
            return true
        }
        guard let chars = e.characters, !chars.isEmpty,
              chars.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return false }
        if focusRow == -1 || searchInResults {
            focusRow = 0
            searchInResults = false
        }
        setQuery(query + chars)
        return true
    }

    func setQuery(_ q: String) {
        query = q
        if q.isEmpty {
            searchClearToken &+= 1
        }
        searchWork?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { await self?.reload(restoreFocus: true) } }
        searchWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func startVoice() {
        guard !isDemo else { return }
        showSourceDropdown = false
        flippedCard = nil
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
        topBarTarget = .tab
        showSourceDropdown = false
        flipDismissWork?.cancel()
        flipDismissWork = nil
        flippedCard = nil
        detailStage = nil
        grabbedSourceID = nil
        settingsPriorityFocused = false
        pendingScopeAnchorID = nil
        coverFlow.stop(layout: true)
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
        rowsRevision &+= 1
        header = nil
        lastInfoItem = nil
        loading = false
        topBarTarget = .tab
        showSourceDropdown = false
        flipDismissWork?.cancel()
        flipDismissWork = nil
        flippedCard = nil
        detailStage = nil
        settingsPriorityFocused = false
        grabbedSourceID = nil
        searchInResults = false
        focusRow = 0
        focusCol = 0
        columnMemory.removeAll()
        columnHints.removeAll()
        savedFocus.removeAll()
        pendingCoverIndex = nil
        pendingScopeAnchorID = nil
        coverFlow.stop(layout: false)
    }

    // MARK: Compact Source Dropdown

    func refreshDropdownItems() {
        let includeBrowse: Bool = switch screen {
        case .tab(.movies), .tab(.shows), .tab(.favorites), .tab(.watchlist): true
        default: false
        }
        let built = TVContent.sourceDropdownItems(includeBrowseOptions: includeBrowse)
        dropdownItems = built.items
        dropdownUtilityStartIndex = built.utilityStartIndex
        if dropdownFocusIndex >= dropdownItems.count {
            dropdownFocusIndex = max(0, dropdownItems.count - 1)
        }
    }

    func toggleSourceDropdown() {
        guard showsSourceButton else { return }
        if showSourceDropdown {
            closeSourceDropdown()
        } else {
            refreshDropdownItems()
            dropdownFocusIndex = dropdownItems.firstIndex(where: \.selected) ?? 0
            withAnimation(.easeOut(duration: 0.18)) { showSourceDropdown = true }
        }
    }

    func closeSourceDropdown() {
        guard showSourceDropdown else { return }
        withAnimation(.easeOut(duration: 0.16)) { showSourceDropdown = false }
    }

    func activateDropdownItem() {
        guard let item = dropdownItems[safe: dropdownFocusIndex] else { return }
        perform(item.action)
        switch item.action {
        case .scope, .toggleBrowseStyle:
            closeSourceDropdown()
        default:
            refreshDropdownItems()
        }
    }

    // MARK: Apple TV+ Detail Stage (Cover Flow Expansion & Unified Detail Screen)

    func openCoverFlip(at index: Int) {
        guard !isDemo, let r = coverFlowRowIndex, let item = rows[r].items[safe: index] else { return }
        flipDismissWork?.cancel()
        flipDismissWork = nil
        columnMemory[rows[r].id] = index
        focusRow = r
        focusCol = index
        coverFlow.jump(to: index)
        let kind: TVFlippedCardState.Kind
        switch item.action {
        case .openSeries(let id): kind = .series(id)
        case .openMovie(let id): kind = .movie(id)
        default:
            perform(item.action)
            return
        }
        let state = TVFlippedCardState(item: item, kind: kind)
        flippedCard = state
        Task { await state.load() }
    }

    func closeCoverFlip(immediate: Bool = false) {
        guard let card = flippedCard else { return }
        flipDismissWork?.cancel()
        flipDismissWork = nil
        if immediate {
            card.isPresented = false
            flippedCard = nil
        } else {
            card.isPresented = false
            let work = DispatchWorkItem { [weak self, weak card] in
                guard let self, let card, self.flippedCard === card else { return }
                self.flippedCard = nil
                self.flipDismissWork = nil
            }
            flipDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
        }
    }

    // MARK: Settings Helpers

    func toggleGrabSource() {
        guard let src = model.sources[safe: priorityFocusIndex] else { return }
        if grabbedSourceID == src.id {
            grabbedSourceID = nil
        } else {
            grabbedSourceID = src.id
        }
    }

    // MARK: Remote

    func handle(_ cmd: RemoteCommand) {
        if cmd == .home {
            if isActive, isDemo {
                topBarTarget = .tab
                focusRow = 0
                return
            }
            if let p = model.player { p.close() }
            if !isActive { show() }
            loadToken += 1
            tabReloadWork?.cancel()
            tabReloadWork = nil
            showSourceDropdown = false
            flipDismissWork?.cancel()
            flipDismissWork = nil
            flippedCard = nil
            detailStage = nil
            grabbedSourceID = nil
            settingsPriorityFocused = false
            topBarTarget = .tab
            lastInfoItem = nil
            rows = []
            rowsRevision &+= 1
            header = nil
            loading = true
            searchInResults = false
            searchResultIndex = 0
            coverFlow.onCenter = nil
            coverFlow.onSettled = nil
            coverFlow.stop()
            coverFlow.configure(count: 0, start: 0, reset: true, notifyStep: false)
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

        // 1) Compact source dropdown has highest modal priority.
        if showSourceDropdown {
            handleDropdownCommand(cmd)
            return
        }

        // 2) Expanded Apple TV+ detail stage (Cover Flow overlay or pushed detail screen).
        if let card = flippedCard {
            card.handle(cmd, tv: self) { [weak self] in self?.closeCoverFlip() }
            return
        }
        if isDetailScreen, let stage = detailStage {
            stage.handle(cmd, tv: self) { [weak self] in self?.back() }
            return
        }

        // 3) Specialized screens when focus is below the top bar.
        if focusRow >= 0 {
            if isSettingsScreen {
                handleSettingsCommand(cmd)
                return
            }
            if isSearch {
                handleSearchCommand(cmd)
                return
            }
        }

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

    private func handleDropdownCommand(_ cmd: RemoteCommand) {
        switch cmd {
        case .up:
            if dropdownFocusIndex > 0 { dropdownFocusIndex -= 1 }
        case .down:
            if dropdownFocusIndex + 1 < dropdownItems.count { dropdownFocusIndex += 1 }
        case .select, .playPause:
            activateDropdownItem()
        case .back, .menu, .left, .right:
            closeSourceDropdown()
        default:
            break
        }
    }

    private func handleSettingsCommand(_ cmd: RemoteCommand) {
        if settingsPriorityFocused {
            let count = model.sources.count
            switch cmd {
            case .up:
                guard count > 0, priorityFocusIndex > 0 else { return }
                if let grabbed = grabbedSourceID {
                    priorityFocusIndex -= 1
                    Task { await model.moveSource(grabbed, delta: -1) }
                } else {
                    priorityFocusIndex -= 1
                }
            case .down:
                guard count > 0, priorityFocusIndex + 1 < count else { return }
                if let grabbed = grabbedSourceID {
                    priorityFocusIndex += 1
                    Task { await model.moveSource(grabbed, delta: 1) }
                } else {
                    priorityFocusIndex += 1
                }
            case .left:
                if grabbedSourceID == nil {
                    settingsPriorityFocused = false
                }
            case .select, .playPause:
                toggleGrabSource()
            case .back, .menu:
                if grabbedSourceID != nil {
                    grabbedSourceID = nil
                } else {
                    settingsPriorityFocused = false
                }
            default:
                break
            }
            return
        }

        switch cmd {
        case .up:
            if focusRow > 0 {
                focusRow -= 1
            } else {
                focusRow = -1
                topBarTarget = .tab
            }
        case .down:
            if focusRow + 1 < rows.count { focusRow += 1 }
        case .right:
            if rows[safe: focusRow]?.items.first?.id == "sourcePriority", !model.sources.isEmpty {
                settingsPriorityFocused = true
                priorityFocusIndex = min(priorityFocusIndex, model.sources.count - 1)
            }
        case .select, .playPause:
            if let item = rows[safe: focusRow]?.items.first { perform(item.action) }
        case .back, .menu:
            back()
        default:
            break
        }
    }

    private func handleSearchCommand(_ cmd: RemoteCommand) {
        let keyRows = TVSearchKeyboard.rows
        let results = searchResults
        let cols = max(1, searchResultColumns)

        if searchInResults {
            switch cmd {
            case .up:
                if searchResultIndex >= cols {
                    searchResultIndex -= cols
                } else {
                    focusRow = -1
                    topBarTarget = .tab
                }
            case .down:
                if searchResultIndex + cols < results.count {
                    searchResultIndex += cols
                } else if searchResultIndex / cols < (max(0, results.count - 1)) / cols {
                    searchResultIndex = results.count - 1
                }
            case .left:
                if searchResultIndex % cols == 0 {
                    searchInResults = false
                    searchKeyRow = min(searchKeyRow, keyRows.count - 1)
                    searchKeyCol = keyRows[searchKeyRow].count - 1
                } else {
                    searchResultIndex -= 1
                }
            case .right:
                if searchResultIndex + 1 < results.count { searchResultIndex += 1 }
            case .select, .playPause:
                if let item = results[safe: searchResultIndex] { perform(item.action) }
            case .back, .menu:
                searchInResults = false
            default:
                break
            }
            return
        }

        switch cmd {
        case .up:
            if searchKeyRow > 0 {
                let ratio = Double(searchKeyCol) / Double(max(1, keyRows[searchKeyRow].count - 1))
                searchKeyRow -= 1
                searchKeyCol = min(keyRows[searchKeyRow].count - 1, Int((ratio * Double(keyRows[searchKeyRow].count - 1)).rounded()))
            } else {
                focusRow = -1
                topBarTarget = .tab
            }
        case .down:
            if searchKeyRow + 1 < keyRows.count {
                let ratio = Double(searchKeyCol) / Double(max(1, keyRows[searchKeyRow].count - 1))
                searchKeyRow += 1
                searchKeyCol = min(keyRows[searchKeyRow].count - 1, Int((ratio * Double(keyRows[searchKeyRow].count - 1)).rounded()))
            }
        case .left:
            if searchKeyCol > 0 { searchKeyCol -= 1 }
        case .right:
            if searchKeyCol + 1 < keyRows[searchKeyRow].count {
                searchKeyCol += 1
            } else if !results.isEmpty {
                searchInResults = true
                searchResultIndex = min(searchResultIndex, results.count - 1)
            }
        case .select, .playPause:
            if let spec = TVSearchKeyboard.key(row: searchKeyRow, col: searchKeyCol) {
                perform(spec.action)
            }
        case .back, .menu:
            back()
        default:
            break
        }
    }

    func remember() {
        guard rows.indices.contains(focusRow) else { return }
        let row = rows[focusRow]
        columnMemory[row.id] = row.style == .coverflow ? coverFlow.centeredIndex : focusCol
    }

    func memory(_ row: Int) -> Int {
        rows.indices.contains(row) ? (columnMemory[rows[row].id] ?? 0) : 0
    }

    private func activate() {
        if focusRow == -1 {
            switch topBarTarget {
            case .desktopButton:
                topBarTarget = .tab
                hide()
            case .sourceDropdown:
                toggleSourceDropdown()
            case .tab:
                if isSearch {
                    focusRow = 0
                } else if let firstNonEmpty = rows.firstIndex(where: { !$0.items.isEmpty }) {
                    focusRow = firstNonEmpty
                    focusCol = min(memory(firstNonEmpty), rows[firstNonEmpty].items.count - 1)
                } else {
                    focusRow = -1
                }
            }
            return
        }
        if isCoverFlowScreen, let r = coverFlowRowIndex, focusRow == r {
            openCoverFlip(at: coverFlow.centeredIndex)
            return
        }
        guard let item = focusedItem else { return }
        perform(item.action)
    }

    func back() {
        if stack.count > 1 {
            lastInfoItem = nil
            stack.removeLast()
            if !isDetailScreen {
                detailStage = nil
            }
            Task { await reload(restoreFocus: true) }
        } else if focusRow >= 0 {
            topBarTarget = .tab
            focusRow = -1
        } else if focusRow == -1 && tab != .home && !isDemo {
            select(tab: .home, immediate: true)
        } else {
            hide()
        }
    }

    func select(tab: TVTab, immediate: Bool = false) {
        guard !isDemo else { return }
        loadToken += 1
        self.tab = tab
        stack = [.tab(tab)]
        rows = []
        rowsRevision &+= 1
        header = nil
        loading = (tab != .search || !query.trimmingCharacters(in: .whitespaces).isEmpty)
        columnMemory = [:]
        lastInfoItem = nil
        flipDismissWork?.cancel()
        flipDismissWork = nil
        flippedCard = nil
        detailStage = nil
        showSourceDropdown = false
        settingsPriorityFocused = false
        grabbedSourceID = nil
        searchInResults = false
        searchResultIndex = 0
        topBarTarget = .tab
        pendingScopeAnchorID = nil
        coverFlow.onCenter = nil
        coverFlow.onSettled = nil
        coverFlow.stop(layout: false)
        coverFlow.configure(count: 0, start: 0, reset: true, notifyStep: false)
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
            if model.scope != scope {
                pendingScopeAnchorID = currentAnchorItemID()
            }
            model.scope = scope
        case .toggleSort:
            let all = LibrarySortOrder.allCases
            let next = all[((all.firstIndex(of: sortOrder) ?? 0) + 1) % all.count]
            sortOrder = next
            model.prefs.sortOrder = next
            Task { await reload(restoreFocus: true) }
        case .toggleSortDirection:
            sortAscending.toggle()
            Task { await reload(restoreFocus: true) }
        case .toggleBrowseStyle:
            if let r = coverFlowRowIndex {
                let idx = coverFlow.centeredIndex
                columnMemory[rows[r].id] = idx
                if focusRow == r { focusCol = idx }
            } else {
                remember()
            }
            browseStyle = browseStyle == .coverFlow ? .grid : .coverFlow
            Task { await reload(restoreFocus: true) }
        case .openSourcePriority:
            if !model.sources.isEmpty {
                settingsPriorityFocused = true
                priorityFocusIndex = min(priorityFocusIndex, model.sources.count - 1)
            }
        case .exitTV: hide()
        case .none: break
        }
    }

    private var seasonOverride: [Int64: Int] = [:]
    private var savedFocus: [Int: (Int, Int)] = [:]
    private var pendingScopeAnchorID: String?

    private func currentAnchorItemID() -> String? {
        if let r = coverFlowRowIndex, let item = rows[r].items[safe: coverFlow.centeredIndex] {
            return item.id
        }
        if let item = focusedItem {
            return item.id
        }
        if let r = rows.firstIndex(where: { $0.style == .grid }),
           let item = rows[r].items[safe: memory(r)] {
            return item.id
        }
        return lastInfoItem?.id
    }

    private func push(_ s: TVScreen) {
        let seedItem = focusedItem ?? lastInfoItem
        let savedCol = (rows[safe: focusRow]?.style == .coverflow) ? coverFlow.centeredIndex : focusCol
        savedFocus[stack.count - 1] = (focusRow, savedCol)
        lastInfoItem = nil
        stack.append(s)
        columnMemory = [:]
        focusRow = 0; focusCol = 0

        switch s {
        case .movie(let id):
            let matchedSeed = (seedItem?.action == .openMovie(id) || seedItem?.detailAction == .openMovie(id)) ? seedItem : nil
            let item = matchedSeed ?? TVItem(id: "m\(id)", title: "", action: .openMovie(id))
            let stage = TVFlippedCardState(item: item, kind: .movie(id))
            detailStage = stage
            loading = false
            Task { await stage.load() }
        case .series(let id):
            let matchedSeed = (seedItem?.action == .openSeries(id) || seedItem?.detailAction == .openSeries(id)) ? seedItem : nil
            let item = matchedSeed ?? TVItem(id: "s\(id)", title: "", action: .openSeries(id))
            let stage = TVFlippedCardState(item: item, kind: .series(id))
            detailStage = stage
            loading = false
            Task { await stage.load(seasonOverride: seasonOverride[id]) }
        case .tab:
            detailStage = nil
            Task { await reload() }
        }
    }

    /// The library model changes outside TV mode (first scan, source added, scan finished). Refresh
    /// the visible screen once things settle.
    private func observeModel() {
        guard modelObservers.isEmpty else { return }
        let model = AppModel.shared
        model.$sources
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] sources in
                guard let self else { return }
                if sources.isEmpty {
                    self.priorityFocusIndex = 0
                    self.settingsPriorityFocused = false
                    self.grabbedSourceID = nil
                } else if let grabbed = self.grabbedSourceID {
                    if let idx = sources.firstIndex(where: { $0.id == grabbed }) {
                        self.priorityFocusIndex = idx
                    } else {
                        self.grabbedSourceID = nil
                        self.priorityFocusIndex = min(max(0, self.priorityFocusIndex), sources.count - 1)
                    }
                } else {
                    self.priorityFocusIndex = min(max(0, self.priorityFocusIndex), sources.count - 1)
                }
                guard self.isActive, !self.isDemo else { return }
                if self.showSourceDropdown { self.refreshDropdownItems() }
                if self.isSettingsScreen { Task { await self.reload(restoreFocus: true) } }
            }
            .store(in: &modelObservers)
        model.$prefs
            .map(\.sortOrder)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newOrder in
                guard let self else { return }
                if self.sortOrder != newOrder {
                    self.sortOrder = newOrder
                    if self.isActive, !self.isDemo {
                        Task { await self.reload(restoreFocus: true) }
                    }
                }
            }
            .store(in: &modelObservers)
        model.$scopeEntries
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !self.isDemo else { return }
                if self.showSourceDropdown { self.refreshDropdownItems() }
            }
            .store(in: &modelObservers)
        model.$resolvedScope
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, !self.isDemo else { return }
                let anchorID = self.pendingScopeAnchorID ?? self.currentAnchorItemID()
                self.pendingScopeAnchorID = nil
                Task { await self.reload(restoreFocus: true, scopeChanged: true, scopeAnchorID: anchorID) }
            }
            .store(in: &modelObservers)
        model.$refreshToken
            .removeDuplicates()
            .dropFirst()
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

    func reload(restoreFocus: Bool = false,
                keepTabFocus: Bool = false,
                scopeChanged: Bool = false,
                scopeAnchorID: String? = nil) async {
        if isDetailScreen {
            loading = false
            if let activeStage = detailStage {
                await activeStage.refreshActionsSilently()
            } else {
                switch screen {
                case .movie(let id):
                    let stage = TVFlippedCardState(item: TVItem(id: "m\(id)", title: "", action: .openMovie(id)), kind: .movie(id))
                    detailStage = stage
                    await stage.load()
                case .series(let id):
                    let stage = TVFlippedCardState(item: TVItem(id: "s\(id)", title: "", action: .openSeries(id)), kind: .series(id))
                    detailStage = stage
                    await stage.load(seasonOverride: seasonOverride[id])
                case .tab:
                    break
                }
            }
            return
        }
        loadToken += 1
        let token = loadToken
        loading = true
        let built = if isDemo { TVDemoCatalog.build() } else {
            await TVContent.build(screen, seasonOverride: seasonOverride, query: query)
        }
        guard token == loadToken else { return }
        rows = built.rows
        rowsRevision &+= 1
        header = built.header
        columnHints = built.columnHints
        for (k, v) in built.columnHints where columnMemory[k] == nil { columnMemory[k] = v }
        loading = false
        if scopeChanged {
            // Re-anchor focus to the same item ID in the new scope; if absent, reset to 0 instead of clamping to the tail.
            if let r = coverFlowRowIndex {
                let row = rows[r]
                let matchIdx = scopeAnchorID.flatMap { id in row.items.firstIndex(where: { $0.id == id }) } ?? 0
                columnMemory[row.id] = matchIdx
                pendingCoverIndex = matchIdx
                if focusRow >= 0 {
                    focusRow = r
                    focusCol = matchIdx
                }
            } else if let r = rows.firstIndex(where: { $0.style == .grid }) {
                let row = rows[r]
                let matchIdx = scopeAnchorID.flatMap { id in row.items.firstIndex(where: { $0.id == id }) } ?? 0
                columnMemory[row.id] = matchIdx
                if focusRow >= 0 {
                    focusRow = r
                    focusCol = matchIdx
                }
            } else if rows.indices.contains(focusRow) {
                let row = rows[focusRow]
                let matchIdx = scopeAnchorID.flatMap { id in row.items.firstIndex(where: { $0.id == id }) } ?? 0
                columnMemory[row.id] = matchIdx
                focusCol = matchIdx
            } else if focusRow >= 0 {
                focusRow = rows.isEmpty ? -1 : min(focusRow, rows.count - 1)
                focusCol = 0
            }
        } else if restoreFocus, let saved = savedFocus[stack.count - 1] {
            focusRow = min(saved.0, rows.count - 1)
            focusCol = max(0, min(saved.1, (rows[safe: focusRow]?.items.count ?? 1) - 1))
            if rows.indices.contains(focusRow) {
                columnMemory[rows[focusRow].id] = focusCol
            }
            savedFocus[stack.count - 1] = nil
        } else if restoreFocus {
            // -1 means the tab bar; do not clamp it onto the first shelf.
            focusRow = min(max(focusRow, -1), rows.isEmpty ? -1 : rows.count - 1)
            if rows.indices.contains(focusRow) {
                let row = rows[focusRow]
                let preferred = row.style == .coverflow ? (columnMemory[row.id] ?? focusCol) : focusCol
                focusCol = max(0, min(preferred, max(0, row.items.count - 1)))
            } else {
                focusCol = 0
            }
        } else if keepTabFocus && focusRow == -1 {
            focusRow = -1; focusCol = 0
        } else if isSearch {
            focusRow = 0
            focusCol = 0
        } else if rows.contains(where: { !$0.items.isEmpty }) {
            let targetRow = rows.indices.contains(built.initialRow) && !rows[built.initialRow].items.isEmpty
                ? built.initialRow
                : (rows.firstIndex(where: { !$0.items.isEmpty }) ?? -1)
            focusRow = targetRow
            focusCol = targetRow >= 0 ? max(0, min(built.initialCol, rows[targetRow].items.count - 1)) : 0
        } else {
            focusRow = -1
            focusCol = 0
        }
        if isSearch {
            if scopeChanged {
                searchResultIndex = scopeAnchorID.flatMap { id in searchResults.firstIndex(where: { $0.id == id }) } ?? 0
            } else {
                searchResultIndex = min(searchResultIndex, max(0, searchResults.count - 1))
            }
            if searchResults.isEmpty { searchInResults = false }
        }
        if let flipped = flippedCard {
            if isCoverFlowScreen, let r = coverFlowRowIndex,
               let matchIdx = rows[r].items.firstIndex(where: { $0.id == flipped.item.id }) {
                columnMemory[rows[r].id] = matchIdx
                pendingCoverIndex = matchIdx
                focusRow = r
                focusCol = matchIdx
            } else {
                flippedCard = nil
            }
        }
        if showSourceDropdown { refreshDropdownItems() }
        configureCoverFlow(reset: keepTabFocus, notifyStep: false)
        syncLastInfoItem()
        if lastInfoItem == nil {
            lastInfoItem = rows.first(where: { $0.id != "sources" && $0.style != .pills && $0.style != .keys && $0.style != .setting })?.items.first
        }
        if let activeFlip = flippedCard {
            Task { @MainActor [weak self] in
                guard let self, self.flippedCard === activeFlip else { return }
                await activeFlip.refreshActionsSilently()
            }
        }
        if isDemo {
            LaunchMetrics.mark("tv-demo-ready", detail: "shows=\(rows.first?.items.count ?? 0) centered=\(coverFlow.centeredIndex)")
        }
    }

    func openCover(at index: Int) {
        if isDemo {
            coverFlow.jumpAnimated(to: index)
            return
        }
        openCoverFlip(at: index)
    }

    private func configureCoverFlow(reset: Bool, notifyStep: Bool = true) {
        guard let r = coverFlowRowIndex else {
            coverFlow.onCenter = nil
            coverFlow.onSettled = nil
            coverFlow.stop(layout: false)
            return
        }
        let row = rows[r]
        let pending = pendingCoverIndex
        pendingCoverIndex = nil
        let start = pending ?? (columnMemory[row.id] ?? (focusRow == r ? focusCol : (columnHints[row.id] ?? 0)))
        coverFlow.onCenter = { [weak self] index in self?.coverFlowCentered(rowID: row.id, index: index) }
        coverFlow.onSettled = { [weak self] index in self?.coverFlowSettled(rowID: row.id, index: index) }
        coverFlow.configure(count: row.items.count, start: start, reset: reset || pending != nil, notifyStep: notifyStep)
    }

    private func coverFlowCentered(rowID: String, index: Int) {
        // Keep gliding/scrubbing free of @Published mutations on TVMode so TVRootView, TVTopChrome,
        // and TVCoverFlow3DView do not rebuild on every cover crossed.
        guard let r = rows.firstIndex(where: { $0.id == rowID }),
              rows[r].items.indices.contains(index) else { return }
        columnMemory[rowID] = index
    }

    private func coverFlowSettled(rowID: String, index: Int) {
        // Cover Flow screens drive their ambient backdrop and caption directly from `coverFlow`,
        // so settling must not mutate `@Published lastInfoItem` and force a full `TVRootView` redraw.
        guard let r = rows.firstIndex(where: { $0.id == rowID }),
              rows[r].items.indices.contains(index) else { return }
        columnMemory[rowID] = index
    }

    private func syncLastInfoItem() {
        guard rows.indices.contains(focusRow),
              rows[focusRow].id != "sources",
              rows[focusRow].style != .pills,
              let item = focusedItem else { return }
        if lastInfoItem != item {
            lastInfoItem = item
        }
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
