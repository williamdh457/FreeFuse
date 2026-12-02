import AppKit
import SwiftUI

// MARK: - QWERTY Virtual Keyboard Layout Model

struct TVKeySpec: Identifiable, Hashable {
    let id: String
    let label: String
    let symbol: String?
    let weight: CGFloat
    let action: TVAction

    init(_ label: String, symbol: String? = nil, weight: CGFloat = 1, action: TVAction) {
        self.id = "vk-\(label)-\(symbol ?? "")"
        self.label = label
        self.symbol = symbol
        self.weight = weight
        self.action = action
    }
}

enum TVSearchKeyboard {
    static let rows: [[TVKeySpec]] = [
        "1234567890".map { TVKeySpec(String($0), action: .key(String($0))) },
        "qwertyuiop".map { TVKeySpec(String($0).uppercased(), action: .key(String($0))) },
        "asdfghjkl".map { TVKeySpec(String($0).uppercased(), action: .key(String($0))) },
        "zxcvbnm".map { TVKeySpec(String($0).uppercased(), action: .key(String($0))) },
        [
            TVKeySpec("语音", symbol: "mic.fill", weight: 1.9, action: .voice),
            TVKeySpec("空格", symbol: "space", weight: 3.4, action: .key(" ")),
            TVKeySpec("删除", symbol: "delete.left", weight: 2.1, action: .backspace),
            TVKeySpec("清空", symbol: "xmark", weight: 1.8, action: .clearQuery),
        ],
    ]

    static func key(row: Int, col: Int) -> TVKeySpec? {
        guard rows.indices.contains(row), rows[row].indices.contains(col) else { return nil }
        return rows[row][col]
    }
}

// MARK: - Left QWERTY Keyboard + Right Live Results Search Screen

/// Split-screen TV search matching the iPod aesthetic:
/// Left = Search input (with live hardware keyboard + Chinese IME support) & QWERTY keypad,
/// Right = Live poster grid results with seamless 2D remote navigation across both panes.
struct TVKeyboardSearchScreen: View {
    @EnvironmentObject var tv: TVMode
    @EnvironmentObject var model: AppModel
    let scale: CGFloat

    private var results: [TVItem] { tv.searchResults }

    var body: some View {
        VStack(spacing: 0) {
            TVTopChrome(scale: scale)
                .padding(.top, TVTopChrome.topPadding(scale: scale))

            HStack(alignment: .top, spacing: 46 * scale) {
                // Left 43%: Search field + QWERTY keyboard
                VStack(alignment: .leading, spacing: 22 * scale) {
                    searchInputCard
                    qwertyKeypad
                    Spacer(minLength: 0)
                }
                .frame(width: 710 * scale)

                // Right 57%: Live results poster grid
                resultsPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 74 * scale)
            .padding(.top, 26 * scale)
            .padding(.bottom, 36 * scale)
        }
    }

    private var searchInputCard: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            HStack(spacing: 14 * scale) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 30 * scale, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.68))

                TVDirectTextInputBridge(
                    text: Binding(
                        get: { tv.query },
                        set: { tv.setQuery($0) }
                    ),
                    clearToken: tv.searchClearToken,
                    placeholder: "搜索电影、剧集（支持直接打字）",
                    fontSize: 32 * scale,
                    isActive: tv.isActive && tv.isSearch && !tv.showSourceDropdown,
                    interceptSpace: tv.searchInResults || tv.focusRow == -1,
                    onUserEditing: {
                        if tv.focusRow == -1 || tv.searchInResults {
                            tv.focusRow = 0
                            tv.searchInResults = false
                        }
                    },
                    onCommand: { cmd in tv.handle(cmd) }
                )
                .frame(height: 46 * scale)

                if !tv.query.isEmpty {
                    Button { tv.setQuery("") } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 24 * scale))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 22 * scale)
            .padding(.vertical, 16 * scale)
            .background(RoundedRectangle(cornerRadius: 18 * scale, style: .continuous).fill(Color.white.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 18 * scale, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 1))

            HStack(spacing: 12 * scale) {
                Label("遥控器点按键盘", systemImage: "dpad")
                Text("·")
                Label("支持实体键盘直打中英文", systemImage: "keyboard")
                Text("·")
                Label("语音", systemImage: "mic.fill")
            }
            .font(.system(size: 15 * scale))
            .foregroundStyle(.white.opacity(0.48))
            .padding(.leading, 6 * scale)
        }
    }

    private var qwertyKeypad: some View {
        let keySpacing = 8 * scale
        let keyHeight = 62 * scale
        return VStack(spacing: 10 * scale) {
            ForEach(Array(TVSearchKeyboard.rows.enumerated()), id: \.offset) { r, keys in
                let rowInset: CGFloat = r == 2 ? 18 * scale : (r == 3 ? 52 * scale : 0)
                let totalWeight = keys.reduce(CGFloat(0)) { $0 + $1.weight }
                GeometryReader { geo in
                    let usableWidth = max(0, geo.size.width - rowInset * 2 - keySpacing * CGFloat(max(0, keys.count - 1)))
                    HStack(spacing: keySpacing) {
                        ForEach(Array(keys.enumerated()), id: \.element.id) { c, key in
                            let focused = tv.focusRow >= 0 && !tv.searchInResults && tv.searchKeyRow == r && tv.searchKeyCol == c
                            let keyWidth = totalWeight > 0 ? usableWidth * (key.weight / totalWeight) : 0
                            keyCap(key, focused: focused, width: keyWidth, height: keyHeight)
                                .contentShape(RoundedRectangle(cornerRadius: 12 * scale))
                                .onHover {
                                    if $0 && tv.mouseActive && !tv.showSourceDropdown {
                                        tv.focusRow = 0
                                        tv.searchInResults = false
                                        tv.searchKeyRow = r
                                        tv.searchKeyCol = c
                                    }
                                }
                                .onTapGesture {
                                    tv.focusRow = 0
                                    tv.searchInResults = false
                                    tv.searchKeyRow = r
                                    tv.searchKeyCol = c
                                    tv.perform(key.action)
                                }
                        }
                    }
                    .padding(.horizontal, rowInset)
                }
                .frame(height: keyHeight)
            }
        }
        .padding(18 * scale)
        .background(RoundedRectangle(cornerRadius: 24 * scale, style: .continuous).fill(Color.white.opacity(0.06)))
        .overlay(RoundedRectangle(cornerRadius: 24 * scale, style: .continuous).stroke(.white.opacity(0.10), lineWidth: 1))
    }

    private func keyCap(_ key: TVKeySpec, focused: Bool, width: CGFloat, height: CGFloat) -> some View {
        HStack(spacing: 6 * scale) {
            if let sym = key.symbol {
                Image(systemName: sym).font(.system(size: 20 * scale, weight: .semibold))
            }
            if key.symbol == nil || key.weight >= 1.8 {
                Text(key.label)
                    .font(.system(size: (key.symbol == nil ? 24 : 18) * scale, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .foregroundStyle(focused ? .black : .white.opacity(0.92))
        .frame(width: width, height: height)
        .background(
            RoundedRectangle(cornerRadius: 12 * scale, style: .continuous)
                .fill(focused ? Color.white : Color.white.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12 * scale, style: .continuous)
                .stroke(.white.opacity(focused ? 0 : 0.08), lineWidth: 1)
        )
        .shadow(color: .black.opacity(focused ? 0.45 : 0.15), radius: focused ? 12 * scale : 4 * scale, y: focused ? 5 * scale : 2 * scale)
        .scaleEffect(focused ? 1.09 : 1)
        .zIndex(focused ? 2 : 0)
        .animation(.easeOut(duration: 0.14), value: focused)
    }

    private var resultsPane: some View {
        GeometryReader { geo in
            let cols = max(2, min(4, Int((geo.size.width + 22 * scale) / (210 * scale + 22 * scale))))
            Group {
                if tv.query.trimmingCharacters(in: .whitespaces).isEmpty {
                    VStack(spacing: 14 * scale) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 56 * scale, weight: .ultraLight))
                            .foregroundStyle(.white.opacity(0.22))
                        Text("输入片名或剧名开始搜索")
                            .font(.system(size: 24 * scale, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.75))
                        Text("当前范围：\(model.scopeTitle.isEmpty ? "全部来源" : model.scopeTitle)")
                            .font(.system(size: 18 * scale))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if results.isEmpty && !tv.loading {
                    VStack(spacing: 12 * scale) {
                        Image(systemName: "film")
                            .font(.system(size: 52 * scale, weight: .ultraLight))
                            .foregroundStyle(.white.opacity(0.22))
                        Text("没有找到“\(tv.query)”")
                            .font(.system(size: 24 * scale, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                        Text("试试更换关键词，或在右上角切换“聚合全部来源”")
                            .font(.system(size: 18 * scale))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 22 * scale), count: cols),
                                spacing: 26 * scale
                            ) {
                                ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                                    let focused = tv.focusRow >= 0 && tv.searchInResults && tv.searchResultIndex == idx
                                    searchResultCard(item, focused: focused)
                                        .id(item.id)
                                        .contentShape(Rectangle())
                                        .onHover {
                                            if $0 && tv.mouseActive && !tv.showSourceDropdown {
                                                tv.focusRow = 0
                                                tv.searchInResults = true
                                                tv.searchResultIndex = idx
                                            }
                                        }
                                        .onTapGesture {
                                            tv.focusRow = 0
                                            tv.searchInResults = true
                                            tv.searchResultIndex = idx
                                            tv.perform(item.action)
                                        }
                                }
                            }
                            .padding(.top, 8 * scale)
                            .padding(.horizontal, 10 * scale)
                            .padding(.bottom, 60 * scale)
                        }
                        .onChange(of: tv.searchResultIndex) { _, idx in
                            guard tv.searchInResults, let item = results[safe: idx] else { return }
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(item.id, anchor: .center) }
                        }
                    }
                }
            }
            .onAppear { if tv.searchResultColumns != cols { tv.searchResultColumns = cols } }
            .onChange(of: cols) { _, c in if tv.searchResultColumns != c { tv.searchResultColumns = c } }
        }
    }

    private func searchResultCard(_ item: TVItem, focused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8 * scale) {
            ArtworkImage(source: item.image ?? .remote(nil), placeholderSymbol: "film")
                .aspectRatio(2 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14 * scale, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14 * scale, style: .continuous)
                        .stroke(.white.opacity(focused ? 0.92 : 0.12), lineWidth: focused ? 3 * scale : 1)
                )
                .shadow(color: .black.opacity(focused ? 0.7 : 0.28), radius: focused ? 20 * scale : 8 * scale, y: focused ? 12 * scale : 4 * scale)
                .scaleEffect(focused ? 1.05 : 1)
            VStack(alignment: .leading, spacing: 2 * scale) {
                Text(item.title)
                    .font(.system(size: 19 * scale, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 26 * scale, maxHeight: 26 * scale, alignment: .leading)
                let secondary = item.distinctOriginalTitle
                    ?? (item.meta?.isEmpty == false ? item.meta : nil)
                    ?? (item.subtitle?.isEmpty == false ? item.subtitle : nil)
                Group {
                    if let secondary {
                        Text(secondary)
                            .font(.system(size: 14 * scale))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 20 * scale, maxHeight: 20 * scale, alignment: .leading)
            }
            .opacity(focused ? 1 : 0.78)
        }
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: focused)
    }
}

// MARK: - Hardware Keyboard + Chinese IME Bridge

/// Native AppKit text input embedded inside the TV search bar.
/// Accepts direct hardware typing including CJK IME composition (`markedText`), while forwarding
/// navigation keys (arrows, Return, Escape) back to `TVMode` whenever no IME candidate session is active.
struct TVDirectTextInputBridge: NSViewRepresentable {
    @Binding var text: String
    let clearToken: Int
    let placeholder: String
    let fontSize: CGFloat
    let isActive: Bool
    let interceptSpace: Bool
    let onUserEditing: () -> Void
    let onCommand: (RemoteCommand) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> TVSearchNSTextField {
        let field = TVSearchNSTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.textColor = .white
        field.font = .systemFont(ofSize: fontSize, weight: .bold)
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingHead
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.35),
                .font: NSFont.systemFont(ofSize: fontSize * 0.78, weight: .semibold)
            ]
        )
        field.delegate = context.coordinator
        field.stringValue = text
        let coordinator = context.coordinator
        field.onUserClick = { [weak coordinator] in
            coordinator?.parent.onUserEditing()
        }
        field.onWindowAttached = { [weak field, weak coordinator] in
            DispatchQueue.main.async {
                guard let field, let coordinator,
                      coordinator.parent.isActive,
                      field.window?.isKeyWindow == true,
                      field.currentEditor() == nil else { return }
                field.window?.makeFirstResponder(field)
                if let ed = field.currentEditor() as? NSTextView {
                    ed.insertionPointColor = NSColor(Theme.accent)
                    ed.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
                }
            }
        }
        return field
    }

    func updateNSView(_ nsView: TVSearchNSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if nsView.font?.pointSize != fontSize {
            nsView.font = .systemFont(ofSize: fontSize, weight: .bold)
        }
        let editor = nsView.currentEditor() as? NSTextView
        let composing = editor?.hasMarkedText() == true
        let clearedExternally = text.isEmpty && (!coordinator.lastSyncedText.isEmpty || clearToken != coordinator.lastClearToken)
        if clearedExternally {
            if composing {
                editor?.unmarkText()
            }
            editor?.string = ""
            nsView.stringValue = ""
            editor?.selectedRange = NSRange(location: 0, length: 0)
        } else if !composing && nsView.stringValue != text {
            nsView.stringValue = text
            editor?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
        coordinator.lastSyncedText = text
        coordinator.lastClearToken = clearToken

        if isActive, let window = nsView.window, window.isKeyWindow, editor == nil {
            DispatchQueue.main.async { [weak nsView, weak coordinator] in
                guard let nsView, let coordinator,
                      coordinator.parent.isActive,
                      nsView.window?.isKeyWindow == true,
                      nsView.currentEditor() == nil else { return }
                nsView.window?.makeFirstResponder(nsView)
                if let ed = nsView.currentEditor() as? NSTextView {
                    ed.insertionPointColor = NSColor(Theme.accent)
                    ed.selectedRange = NSRange(location: (nsView.stringValue as NSString).length, length: 0)
                }
            }
        } else if !isActive, editor != nil {
            DispatchQueue.main.async { [weak nsView, weak coordinator] in
                guard let nsView, let coordinator,
                      !coordinator.parent.isActive,
                      nsView.currentEditor() != nil else { return }
                nsView.window?.makeFirstResponder(nil)
            }
        }
    }

    final class TVSearchNSTextField: NSTextField {
        var onWindowAttached: (() -> Void)?
        var onUserClick: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                onWindowAttached?()
            }
        }

        override func mouseDown(with event: NSEvent) {
            onUserClick?()
            super.mouseDown(with: event)
        }

        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok, let ed = currentEditor() as? NSTextView {
                ed.insertionPointColor = NSColor(Theme.accent)
                ed.selectedRange = NSRange(location: (stringValue as NSString).length, length: 0)
            }
            return ok
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: TVDirectTextInputBridge
        var lastSyncedText: String
        var lastClearToken: Int

        init(parent: TVDirectTextInputBridge) {
            self.parent = parent
            self.lastSyncedText = parent.text
            self.lastClearToken = parent.clearToken
        }

        func controlTextDidChange(_ obj: Notification) {
            parent.onUserEditing()
            guard let field = obj.object as? NSTextField else { return }
            let editor = field.currentEditor() as? NSTextView
            if editor?.hasMarkedText() == true { return }
            let newText = field.stringValue
            lastSyncedText = newText
            if parent.text != newText {
                parent.text = newText
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            // While a CJK IME composition window is open, let the input method handle arrows/Return/Escape/Backspace.
            if textView.hasMarkedText() { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                parent.onCommand(.up); return true
            case #selector(NSResponder.moveDown(_:)):
                parent.onCommand(.down); return true
            case #selector(NSResponder.moveLeft(_:)):
                parent.onCommand(.left); return true
            case #selector(NSResponder.moveRight(_:)):
                parent.onCommand(.right); return true
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.onCommand(.select); return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCommand(.back); return true
            case #selector(NSResponder.deleteBackward(_:)):
                if textView.string.isEmpty && parent.text.isEmpty {
                    parent.onCommand(.back)
                    return true
                }
                return false
            case #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertBacktab(_:)):
                return true
            default:
                if parent.interceptSpace,
                   let ev = NSApp.currentEvent,
                   ev.type == .keyDown,
                   ev.keyCode == 49 {
                    parent.onCommand(.select)
                    return true
                }
                return false
            }
        }
    }
}
