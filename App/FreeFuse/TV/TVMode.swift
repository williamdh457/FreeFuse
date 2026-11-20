import AppKit
import Combine
import FreeFuseBackend
import MediaLibrary
import SwiftUI

// Apple TV–style ten-foot interface driven by a remote: a borderless full-screen window with
// top tabs, big shelves and an explicit focus engine (macOS SwiftUI has no directional focus).

enum TVTab: String, CaseIterable, Identifiable {
    case search, home, movies, shows, watchlist, favorites, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .search: "搜索"; case .home: "主页"; case .movies: "电影"; case .shows: "电视节目"
        case .watchlist: "稍后观看"; case .favorites: "收藏"; case .settings: "设置"
        }
    }
    var symbol: String? { self == .search ? "magnifyingglass" : self == .settings ? "gearshape" : nil }
}

enum TVScreen: Hashable {
    case tab(TVTab)
    case movie(Int64)
    case series(Int64)
}

enum TVAction: Hashable {
    case openMovie(Int64)
    case openSeries(Int64)
    case play(MediaItemRef, start: Double?)
    case playEpisode(Int64, start: Double?)
    case season(seriesID: Int64, number: Int)
    case watched(MediaItemRef, Bool)
    case watchlist(MediaItemRef, Bool)
    case favorite(MediaItemRef, Bool)
    case trailer(URL)
    case key(String)
    case backspace, clearQuery, voice
    case setting(String)
    case scope(LibraryScope)
    case exitTV
    case none
}

enum TVRowStyle { case landscape, poster, coverflow, buttons, pills, keys, setting }

struct TVItem: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String? = nil
    var image: ArtworkSource? = nil
    /// Full-screen background while focused.
    var backdrop: ArtworkSource? = nil
    var logo: URL? = nil
    var overview: String? = nil
    var meta: String? = nil
    var progress: Double? = nil
    var symbol: String? = nil      // buttons
    var selected = false           // pills / toggles
    var dimmed = false
    var action: TVAction = .none
}

struct TVRow: Identifiable {
    var id: String
    var title: String?
    var style: TVRowStyle
    var items: [TVItem]
}

/// Header shown on detail screens (and, on shelves, derived from the focused item).
struct TVHeader: Equatable {
    var title: String
    var logo: URL?
    var backdrop: ArtworkSource?
    var heading: String?
    var meta: String?
    var overview: String?
    var ratings: [HeroRating] = []
}

@MainActor
final class TVMode: ObservableObject {
    static let shared = TVMode()

    @Published var tab: TVTab = .home
    @Published private(set) var stack: [TVScreen] = [.tab(.home)]
    @Published private(set) var rows: [TVRow] = []
    @Published private(set) var header: TVHeader?
    /// row -1 = tab bar.
    @Published var focusRow = 0
    @Published var focusCol = 0
    /// Tab-bar focus is on the top-right "desktop mode" button instead of a tab.
    @Published var desktopButtonFocused = false
    @Published private(set) var isActive = false
    @Published var loading = false
    /// Cover flow for the movie wall (iPod-style scrolling).
    let coverFlow = TVCoverFlow()
    /// Portrait posters keep 2:3 artwork intact; square is the literal iPod album look.
    @Published var coverShape: TVCoverShape = TVCoverShape(rawValue: UserDefaults.standard.string(forKey: "tv.coverShape") ?? "") ?? .poster {
        didSet { UserDefaults.standard.set(coverShape.rawValue, forKey: "tv.coverShape") }
    }
    /// Search text (on-screen keys, a hardware keyboard or voice).
    @Published private(set) var query = ""
    /// True for a few seconds after the mouse moved: hover may move focus, the cursor is visible.
    @Published private(set) var mouseActive = false
    private var mouseMonitor: Any?
    private var mouseIdle: DispatchWorkItem?
    private var searchWork: DispatchWorkItem?

    private var window: TVWindow?
    private var columnMemory: [String: Int] = [:]
    private var model: AppModel { AppModel.shared }
    private var loadToken = 0
    private var modelObservers: Set<AnyCancellable> = []

    var screen: TVScreen { stack.last ?? .tab(.home) }
    var isTabScreen: Bool { if case .tab = screen { true } else { false } }

    var focusedItem: TVItem? {
        guard rows.indices.contains(focusRow), rows[focusRow].items.indices.contains(focusCol) else { return nil }
        return rows[focusRow].items[focusCol]
    }

    var coverFlowRowIndex: Int? { rows.firstIndex { $0.style == .coverflow } }
    var isMoviesCoverFlow: Bool { screen == .tab(.movies) && coverFlowRowIndex != nil }

    /// What the header, backdrop and info panel describe. On the movie wall this stays on the centered
    /// cover even while the source pills or the tab bar have focus.
    var infoItem: TVItem? {
        if let r = coverFlowRowIndex {
            let items = rows[r].items
            return items.indices.contains(coverFlow.centered) ? items[coverFlow.centered] : nil
        }
        return focusedItem
    }

    func isKeyWindow(_ w: NSWindow?) -> Bool { w != nil && w === window && isActive }

    // MARK: Window

    func toggle() { isActive ? hide() : show() }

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
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        NSCursor.setHiddenUntilMouseMoves(true)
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
        guard mouseActive, row != focusRow || col != focusCol else { return }
        focusRow = row; focusCol = col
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
        if !isSearch { select(tab: .search) }
        VoiceDictation.shared.toggle(onPartial: { [weak self] t in self?.setQuery(t) },
                                     onFinish: { [weak self] t in if !t.isEmpty { self?.setQuery(t) } })
    }

    func playerClosed() {
        window?.makeKeyAndOrderFront(nil)
        Task { await reload(restoreFocus: true) }
    }

    func hide() {
        isActive = false
        desktopButtonFocused = false
        coverFlow.stop()
        window?.orderOut(nil)
        NSApp.presentationOptions = []
    }

    // MARK: Remote

    func handle(_ cmd: RemoteCommand) {
        if cmd == .home {
            if let p = model.player { p.close() }
            if !isActive { show() }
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
        case .up: move(dRow: -1)
        case .down: move(dRow: 1)
        case .left: move(dCol: -1)
        case .right: move(dCol: 1)
        case .select, .playPause: activate()
        case .back, .menu: back()
        default: break
        }
    }

    private func move(dRow: Int = 0, dCol: Int = 0) {
        if focusRow == -1 {
            // Tab bar.
            if dRow > 0, !rows.isEmpty { desktopButtonFocused = false; focusRow = 0; focusCol = memory(0) }
            else if desktopButtonFocused { if dCol < 0 { desktopButtonFocused = false } }
            else if dCol != 0, let i = TVTab.allCases.firstIndex(of: tab) {
                let n = i + dCol
                if n >= TVTab.allCases.count { desktopButtonFocused = true }
                else if n >= 0 { select(tab: TVTab.allCases[n]) }
            }
            return
        }
        desktopButtonFocused = false
        if dRow != 0 {
            let target = focusRow + dRow
            if target < 0 { if isTabScreen { focusRow = -1 }; return }
            guard rows.indices.contains(target) else { return }
            remember()
            focusRow = target
            focusCol = rows[target].items.isEmpty ? 0 : min(memory(target), rows[target].items.count - 1)
            if rows[target].style == .coverflow { coverFlow.jump(to: focusCol) }
        } else if dCol != 0, rows.indices.contains(focusRow) {
            if rows[focusRow].style == .coverflow {
                coverFlow.press(dCol)
            } else {
                let n = min(max(0, focusCol + dCol), rows[focusRow].items.count - 1)
                focusCol = n
            }
        }
        // Season pills switch as soon as they are focused (tvOS behaviour).
        if let item = focusedItem, case .season = item.action, rows[focusRow].style == .pills, !item.selected { perform(item.action) }
    }

    private func remember() { if rows.indices.contains(focusRow) { columnMemory[rows[focusRow].id] = focusCol } }
    private func memory(_ row: Int) -> Int { rows.indices.contains(row) ? (columnMemory[rows[row].id] ?? 0) : 0 }

    private func activate() {
        if focusRow == -1 {
            if desktopButtonFocused { desktopButtonFocused = false; hide() } else { focusRow = 0 }
            return
        }
        guard let item = focusedItem else { return }
        perform(item.action)
    }

    private func back() {
        if focusRow == -1 || (isTabScreen && stack.count == 1 && focusRow == 0 && focusCol == 0) {
            hide(); return
        }
        if stack.count > 1 {
            stack.removeLast()
            Task { await reload(restoreFocus: true) }
        } else {
            focusRow = -1
        }
    }

    func select(tab: TVTab) {
        self.tab = tab
        stack = [.tab(tab)]
        columnMemory = [:]
        Task { await reload(keepTabFocus: true) }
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
        case .watched(let ref, let on): Task { try? await model.store.setWatched(ref, watched: on); await reload(restoreFocus: true) }
        case .watchlist(let ref, let on): Task { try? await model.store.setWatchlisted(ref, on); await reload(restoreFocus: true) }
        case .favorite(let ref, let on): Task { try? await model.store.setFavorite(ref, on); await reload(restoreFocus: true) }
        case .trailer(let url): NSWorkspace.shared.open(url)
        case .key(let k): setQuery(query + k)
        case .backspace: if !query.isEmpty { setQuery(String(query.dropLast())) }
        case .clearQuery: setQuery("")
        case .voice: startVoice()
        case .setting(let id): TVContent.applySetting(id); Task { await reload(restoreFocus: true) }
        case .scope(let scope):
            model.scope = scope
            Task {
                await model.resolveScope()
                await reload(restoreFocus: true, resetCoverFlow: true)
            }
        case .exitTV: hide()
        case .none: break
        }
    }

    private var seasonOverride: [Int64: Int] = [:]
    private var savedFocus: [Int: (Int, Int)] = [:]

    private func push(_ s: TVScreen) {
        savedFocus[stack.count - 1] = (focusRow, focusCol)
        stack.append(s)
        columnMemory = [:]
        focusRow = 0; focusCol = 0
        Task { await reload() }
    }

    /// The library model changes outside TV mode (first scan, source added, scan finished). Refresh
    /// the visible screen once things settle; the cover flow keeps its centered item.
    private func observeModel() {
        guard modelObservers.isEmpty else { return }
        let model = AppModel.shared
        model.$scopeEntries
            .removeDuplicates()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive, self.screen == .tab(.movies) else { return }
                Task { await self.reload(restoreFocus: true) }
            }
            .store(in: &modelObservers)
        model.$refreshToken
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.isActive else { return }
                Task { await self.reload(restoreFocus: true) }
            }
            .store(in: &modelObservers)
    }

    /// Mouse click on a cover: center it and run its action (open the movie detail).
    func openCover(at index: Int) {
        guard let r = coverFlowRowIndex, rows[r].items.indices.contains(index) else { return }
        focusRow = r
        focusCol = index
        coverFlow.jump(to: index)
        perform(rows[r].items[index].action)
    }

    private func enterPlayerFullScreen() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let p = self.model.player else { return }
            p.tvMode = true
            if !p.isFullScreen { p.toggleFullScreen() }
        }
    }

    // MARK: Loading

    func reload(restoreFocus: Bool = false, keepTabFocus: Bool = false, resetCoverFlow: Bool = false) async {
        loadToken += 1
        let token = loadToken
        loading = true
        let built = await TVContent.build(screen, seasonOverride: seasonOverride, query: query)
        guard token == loadToken else { return }
        rows = built.rows
        header = built.header
        for (k, v) in built.columnHints where columnMemory[k] == nil { columnMemory[k] = v }
        loading = false
        if restoreFocus, let saved = savedFocus[stack.count - 1] {
            focusRow = min(saved.0, rows.count - 1); focusCol = max(0, min(saved.1, (rows[safe: focusRow]?.items.count ?? 1) - 1))
            savedFocus[stack.count - 1] = nil
        } else if restoreFocus {
            focusRow = min(max(focusRow, rows.isEmpty ? -1 : 0), rows.count - 1)
            focusCol = max(0, min(focusCol, (rows[safe: focusRow]?.items.count ?? 1) - 1))
        } else if keepTabFocus {
            focusRow = -1; focusCol = 0
        } else {
            focusRow = rows.isEmpty ? -1 : built.initialRow; focusCol = built.initialCol
        }
        configureCoverFlow(reset: resetCoverFlow || keepTabFocus)
    }

    /// Point the physics engine at the cover-flow row (if this screen has one) and keep the focus
    /// column in sync as covers pass the center.
    private func configureCoverFlow(reset: Bool) {
        guard let r = coverFlowRowIndex else {
            coverFlow.onCenter = nil
            coverFlow.stop()
            return
        }
        let row = rows[r]
        let start = focusRow == r ? focusCol : (columnMemory[row.id] ?? 0)
        coverFlow.onCenter = { [weak self] index in self?.coverFlowCentered(rowID: row.id, index: index) }
        coverFlow.configure(count: row.items.count, start: start, reset: reset)
    }

    private func coverFlowCentered(rowID: String, index: Int) {
        guard let r = rows.firstIndex(where: { $0.id == rowID }) else { return }
        columnMemory[rowID] = index
        if focusRow == r, focusCol != index {
            focusCol = min(index, rows[r].items.count - 1)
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
