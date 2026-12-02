import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

// MARK: - Top-Right Compact Source Dropdown Button & Overlay

/// Compact source dropdown trigger replacing the old sprawling horizontal TVSourceBar.
struct TVSourceDropdownButton: View {
    @EnvironmentObject var tv: TVMode
    @EnvironmentObject var model: AppModel
    let scale: CGFloat

    private var label: String {
        model.scopeTitle.isEmpty ? "全部来源" : model.scopeTitle
    }

    private var symbol: String {
        if model.scope == .all { return "square.stack.3d.up" }
        return model.scope.connectionID.flatMap { model.source($0)?.symbol } ?? "line.3.horizontal.decrease.circle"
    }

    var body: some View {
        let focused = tv.focusRow == -1 && tv.topBarTarget == .sourceDropdown && !tv.showSourceDropdown
        HStack(spacing: 8 * scale) {
            Image(systemName: symbol)
                .font(.system(size: 18 * scale, weight: .semibold))
            Text(label)
                .font(.system(size: 21 * scale, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: 210 * scale, alignment: .leading)
            Image(systemName: tv.showSourceDropdown ? "chevron.up" : "chevron.down")
                .font(.system(size: 14 * scale, weight: .bold))
                .opacity(0.75)
        }
        .foregroundStyle(focused ? .black : .white.opacity(0.9))
        .padding(.horizontal, 20 * scale)
        .padding(.vertical, 11 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(0.13)))
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(focused ? 0 : 0.16), lineWidth: 1))
        .scaleEffect(focused ? 1.06 : 1)
        .animation(.easeOut(duration: 0.18), value: focused)
        .contentShape(Capsule())
        .onTapGesture { tv.toggleSourceDropdown() }
        .help("切换当前显示的来源或视图")
    }
}

/// Frosted glass dropdown sheet for switching sources (in priority order), aggregation, sort and browse style.
struct TVSourceDropdownOverlay: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        let items = tv.dropdownItems
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { tv.closeSourceDropdown() }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("来源与浏览")
                        .font(.system(size: 20 * scale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer()
                    Text("按优先级排序")
                        .font(.system(size: 15 * scale))
                        .foregroundStyle(.white.opacity(0.4))
                }
                .padding(.horizontal, 22 * scale)
                .padding(.top, 18 * scale)
                .padding(.bottom, 12 * scale)

                Rectangle().fill(.white.opacity(0.10)).frame(height: 1)

                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(spacing: 4 * scale) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                if idx == tv.dropdownUtilityStartIndex && idx > 0 {
                                    Rectangle()
                                        .fill(.white.opacity(0.10))
                                        .frame(height: 1)
                                        .padding(.vertical, 6 * scale)
                                        .padding(.horizontal, 8 * scale)
                                }
                                let focused = tv.dropdownFocusIndex == idx
                                HStack(spacing: 12 * scale) {
                                    if let sym = item.symbol {
                                        Image(systemName: sym)
                                            .font(.system(size: 18 * scale, weight: .medium))
                                            .frame(width: 24 * scale)
                                    }
                                    VStack(alignment: .leading, spacing: 2 * scale) {
                                        Text(item.title)
                                            .font(.system(size: 20 * scale, weight: item.selected ? .semibold : .medium))
                                            .lineLimit(1)
                                        if let sub = item.subtitle, !sub.isEmpty {
                                            Text(sub)
                                                .font(.system(size: 14 * scale))
                                                .foregroundStyle(focused ? .black.opacity(0.62) : .white.opacity(0.48))
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if item.selected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 16 * scale, weight: .bold))
                                    }
                                }
                                .foregroundStyle(focused ? .black : (item.selected ? .white : .white.opacity(0.82)))
                                .padding(.horizontal, 16 * scale)
                                .padding(.vertical, 11 * scale)
                                .background(
                                    RoundedRectangle(cornerRadius: 12 * scale, style: .continuous)
                                        .fill(focused ? Color.white : (item.selected ? Color.white.opacity(0.11) : Color.clear))
                                )
                                .id(item.id)
                                .contentShape(RoundedRectangle(cornerRadius: 12 * scale))
                                .onTapGesture {
                                    tv.dropdownFocusIndex = idx
                                    tv.activateDropdownItem()
                                }
                                .onHover { if $0 && tv.mouseActive { tv.dropdownFocusIndex = idx } }
                            }
                        }
                        .padding(.horizontal, 12 * scale)
                        .padding(.vertical, 10 * scale)
                    }
                    .frame(maxHeight: 560 * scale)
                    .onChange(of: tv.dropdownFocusIndex) { _, idx in
                        guard let item = items[safe: idx] else { return }
                        withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(item.id, anchor: .center) }
                    }
                }
            }
            .frame(width: 420 * scale)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22 * scale, style: .continuous))
            .background(RoundedRectangle(cornerRadius: 22 * scale, style: .continuous).fill(Color.black.opacity(0.65)))
            .overlay(RoundedRectangle(cornerRadius: 22 * scale, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: .black.opacity(0.62), radius: 36 * scale, y: 18 * scale)
            .padding(.top, TVTopChrome.bottomEdge(scale: scale) - 6 * scale)
            .padding(.trailing, 210 * scale)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .topTrailing)))
    }
}

// MARK: - Split-Screen Settings (with Remote Source Priority Reorder)

/// Classic iPod Classic split-screen settings:
/// Left = crisp menu list, Right = large visual status card OR interactive source-priority reorder panel.
struct TViPodSettingsScreen: View {
    @EnvironmentObject var tv: TVMode
    @EnvironmentObject var model: AppModel
    let scale: CGFloat

    private var focusedSetting: TVItem? {
        tv.rows[safe: max(0, tv.focusRow)]?.items.first
    }

    var body: some View {
        VStack(spacing: 0) {
            TVTopChrome(scale: scale)
                .padding(.top, TVTopChrome.topPadding(scale: scale))

            HStack(spacing: 56 * scale) {
                // Left column: Settings menu
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 6 * scale) {
                            ForEach(Array(tv.rows.enumerated()), id: \.element.id) { r, row in
                                if let item = row.items.first {
                                    let focused = !tv.settingsPriorityFocused && tv.focusRow == r
                                    let interactive = item.action != .none
                                    HStack(spacing: 14 * scale) {
                                        if let sym = item.symbol {
                                            Image(systemName: sym)
                                                .font(.system(size: 20 * scale, weight: .medium))
                                                .frame(width: 28 * scale)
                                                .foregroundStyle(focused ? .black : Theme.accent)
                                        }
                                        Text(item.title)
                                            .font(.system(size: 23 * scale, weight: interactive ? .semibold : .regular))
                                            .lineLimit(1)
                                        Spacer(minLength: 12)
                                        if let val = item.subtitle, !val.isEmpty {
                                            Text(val)
                                                .font(.system(size: 20 * scale))
                                                .foregroundStyle(focused ? .black.opacity(0.68) : .white.opacity(0.58))
                                                .lineLimit(1)
                                        }
                                        if item.id == "sourcePriority" {
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 15 * scale, weight: .bold))
                                                .opacity(0.65)
                                        }
                                    }
                                    .foregroundStyle(interactive ? (focused ? .black : .white) : .white.opacity(0.62))
                                    .padding(.horizontal, 24 * scale)
                                    .padding(.vertical, 16 * scale)
                                    .background(
                                        RoundedRectangle(cornerRadius: 15 * scale, style: .continuous)
                                            .fill(focused ? Color.white : Color.white.opacity(interactive ? 0.07 : 0.03))
                                    )
                                    .scaleEffect(focused ? 1.02 : 1)
                                    .animation(.easeOut(duration: 0.15), value: focused)
                                    .id(row.id)
                                    .contentShape(RoundedRectangle(cornerRadius: 15 * scale))
                                    .onHover {
                                        if $0 && tv.mouseActive {
                                            tv.grabbedSourceID = nil
                                            tv.settingsPriorityFocused = false
                                            tv.focusRow = r
                                            tv.focusCol = 0
                                        }
                                    }
                                    .onTapGesture {
                                        tv.grabbedSourceID = nil
                                        tv.settingsPriorityFocused = false
                                        tv.focusRow = r
                                        tv.focusCol = 0
                                        tv.perform(item.action)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 12 * scale)
                        .padding(.vertical, 10 * scale)
                    }
                    .onChange(of: tv.focusRow) { _, r in
                        if let row = tv.rows[safe: r] {
                            withAnimation(.easeOut(duration: 0.18)) { proxy.scrollTo(row.id, anchor: .center) }
                        }
                    }
                }
                .frame(maxWidth: .infinity)

                // Right column: Interactive Source Priority Reorder OR visual inspector card
                rightInspectorPanel
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 88 * scale)
            .padding(.top, 26 * scale)
            .padding(.bottom, 48 * scale)
        }
    }

    @ViewBuilder private var rightInspectorPanel: some View {
        if tv.settingsPriorityFocused || focusedSetting?.id == "sourcePriority" {
            sourcePriorityPanel
        } else {
            VStack(spacing: 22 * scale) {
                Spacer(minLength: 0)
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 156 * scale, height: 156 * scale)
                    Image(systemName: focusedSetting?.symbol ?? "gearshape")
                        .font(.system(size: 66 * scale, weight: .light))
                        .foregroundStyle(.white.opacity(0.9))
                }
                Text(focusedSetting?.title ?? "设置")
                    .font(.system(size: 34 * scale, weight: .bold))
                    .foregroundStyle(.white)
                if let sub = focusedSetting?.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 24 * scale, weight: .medium))
                        .foregroundStyle(Theme.accent)
                }
                if let desc = focusedSetting?.overview, !desc.isEmpty {
                    Text(desc)
                        .font(.system(size: 20 * scale))
                        .foregroundStyle(.white.opacity(0.65))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520 * scale)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 26 * scale, style: .continuous).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 26 * scale, style: .continuous).stroke(.white.opacity(0.10), lineWidth: 1))
        }
    }

    private var sourcePriorityPanel: some View {
        VStack(alignment: .leading, spacing: 14 * scale) {
            HStack {
                VStack(alignment: .leading, spacing: 4 * scale) {
                    Text("来源优先级排序")
                        .font(.system(size: 28 * scale, weight: .bold))
                        .foregroundStyle(.white)
                    Text(tv.grabbedSourceID != nil
                         ? "上下方向键移动位置，按 OK 放下"
                         : "第 1 位为默认首选来源；按 OK 抓取并调整顺序")
                        .font(.system(size: 17 * scale))
                        .foregroundStyle(tv.grabbedSourceID != nil ? Theme.accent : .white.opacity(0.58))
                }
                Spacer()
            }

            if model.sources.isEmpty {
                Spacer()
                Text("还没有配置任何媒体来源")
                    .font(.system(size: 22 * scale))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity)
                Spacer()
            } else {
                let firstLibID = model.sources.first(where: \.includedInLibrary)?.id
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 8 * scale) {
                            ForEach(Array(model.sources.enumerated()), id: \.element.id) { idx, src in
                                let focused = tv.settingsPriorityFocused && tv.priorityFocusIndex == idx
                                let grabbed = tv.grabbedSourceID == src.id
                                let highlighted = focused || grabbed
                                let isPreferred = src.id == firstLibID
                                let offline = model.availability[src.id]?.isOffline == true
                                HStack(spacing: 14 * scale) {
                                    Text("\(idx + 1)")
                                        .font(.system(size: 18 * scale, weight: .bold, design: .rounded))
                                        .foregroundStyle(highlighted ? .black : (isPreferred ? Theme.accent : .white.opacity(0.5)))
                                        .frame(width: 28 * scale)
                                    Image(systemName: src.symbol)
                                        .font(.system(size: 20 * scale))
                                        .foregroundStyle(highlighted ? .black : .white.opacity(0.85))
                                        .frame(width: 26 * scale)
                                    VStack(alignment: .leading, spacing: 2 * scale) {
                                        Text(src.displayName + (offline ? "（离线）" : ""))
                                            .font(.system(size: 21 * scale, weight: .semibold))
                                            .lineLimit(1)
                                        if isPreferred {
                                            Text("默认打开首选")
                                                .font(.system(size: 14 * scale, weight: .medium))
                                                .foregroundStyle(highlighted ? .black.opacity(0.65) : Theme.accent)
                                        }
                                    }
                                    Spacer()
                                    if grabbed {
                                        Image(systemName: "arrow.up.arrow.down.circle.fill")
                                            .font(.system(size: 22 * scale))
                                            .foregroundStyle(Theme.accent)
                                    } else {
                                        HStack(spacing: 6 * scale) {
                                            Button {
                                                let target = max(0, idx - 1)
                                                tv.settingsPriorityFocused = true
                                                tv.grabbedSourceID = nil
                                                tv.priorityFocusIndex = target
                                                Task { await model.moveSource(src.id, delta: -1) }
                                            } label: {
                                                Image(systemName: "chevron.up")
                                                    .font(.system(size: 15 * scale, weight: .bold))
                                                    .frame(width: 30 * scale, height: 30 * scale)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == 0)
                                            .opacity(idx == 0 ? 0.25 : 0.8)

                                            Button {
                                                let target = min(model.sources.count - 1, idx + 1)
                                                tv.settingsPriorityFocused = true
                                                tv.grabbedSourceID = nil
                                                tv.priorityFocusIndex = target
                                                Task { await model.moveSource(src.id, delta: 1) }
                                            } label: {
                                                Image(systemName: "chevron.down")
                                                    .font(.system(size: 15 * scale, weight: .bold))
                                                    .frame(width: 30 * scale, height: 30 * scale)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx >= model.sources.count - 1)
                                            .opacity(idx >= model.sources.count - 1 ? 0.25 : 0.8)
                                        }
                                    }
                                }
                                .foregroundStyle(highlighted ? .black : .white)
                                .padding(.horizontal, 18 * scale)
                                .padding(.vertical, 14 * scale)
                                .background(
                                    RoundedRectangle(cornerRadius: 14 * scale, style: .continuous)
                                        .fill(highlighted ? Color.white : Color.white.opacity(0.07))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14 * scale, style: .continuous)
                                        .stroke(grabbed ? Theme.accent : .clear, lineWidth: 2.5)
                                )
                                .scaleEffect(grabbed ? 1.03 : (focused ? 1.01 : 1.0))
                                .animation(.easeOut(duration: 0.16), value: focused)
                                .animation(.easeOut(duration: 0.16), value: grabbed)
                                .id(src.id)
                                .contentShape(RoundedRectangle(cornerRadius: 14 * scale))
                                .onHover {
                                    if $0 && tv.mouseActive && tv.grabbedSourceID == nil {
                                        tv.settingsPriorityFocused = true
                                        tv.priorityFocusIndex = idx
                                    }
                                }
                                .onTapGesture {
                                    tv.settingsPriorityFocused = true
                                    tv.priorityFocusIndex = idx
                                    tv.toggleGrabSource()
                                }
                            }
                        }
                        .padding(.horizontal, 12 * scale)
                        .padding(.vertical, 10 * scale)
                    }
                    .onChange(of: tv.priorityFocusIndex) { _, idx in
                        guard let src = model.sources[safe: idx] else { return }
                        withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(src.id, anchor: .center) }
                    }
                }
            }
        }
        .padding(28 * scale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 26 * scale, style: .continuous).fill(Color.white.opacity(0.05)))
        .overlay(
            RoundedRectangle(cornerRadius: 26 * scale, style: .continuous)
                .stroke(tv.settingsPriorityFocused ? Color.white.opacity(0.28) : Color.white.opacity(0.10), lineWidth: 1.2)
        )
    }
}
