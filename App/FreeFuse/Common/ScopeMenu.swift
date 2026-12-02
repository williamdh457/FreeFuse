import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Green / gray dot for a source's reachability.
struct AvailabilityDot: View {
    let state: SourceAvailability?
    var body: some View {
        Circle().fill(color).frame(width: 7, height: 7)
            .help(help)
    }
    private var color: Color {
        switch state {
        case .online: .green
        case .offline: .secondary.opacity(0.6)
        default: .clear
        }
    }
    private var help: String {
        switch state {
        case .online: "在线"
        case .offline(let why): why
        default: ""
        }
    }
}

/// Top-right switcher: aggregated all sources, or one source / server library in user priority order.
struct ScopeMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Menu {
            Button { model.scope = .all } label: { check(.all, "聚合全部来源", "square.stack.3d.up") }
            let ordered = model.sources.filter(\.includedInLibrary)
            if !ordered.isEmpty {
                Divider()
                ForEach(ordered) { s in
                    let libraries = model.scopeEntries
                        .filter { $0.connectionID == s.id && !$0.libraryID.isEmpty }
                        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                    if s.kind.isMediaServer, libraries.count > 1 {
                        Menu {
                            Button { model.scope = .connection(s.id) } label: { check(.connection(s.id), "全部资料库", "square.stack") }
                            Divider()
                            ForEach(libraries) { lib in
                                Button { model.scope = .library(s.id, lib.libraryID) } label: { check(.library(s.id, lib.libraryID), lib.name, "folder") }
                            }
                        } label: { Label(title(s), systemImage: isSelected(s.id) ? "checkmark" : s.symbol) }
                    } else {
                        Button { model.scope = .connection(s.id) } label: { check(.connection(s.id), title(s), s.symbol) }
                    }
                }
            }
            Divider()
            Toggle("隐藏离线影片", isOn: $model.hideOffline)
        } label: {
            Label(model.scopeTitle.isEmpty ? "全部来源" : model.scopeTitle,
                  systemImage: model.scope == .all ? "square.stack.3d.up" : (model.scope.connectionID.flatMap { model.source($0)?.symbol } ?? "line.3.horizontal.decrease.circle.fill"))
                .labelStyle(.titleAndIcon)
        }
        .help("切换当前显示的来源，或选择聚合全部来源")
    }

    private func isSelected(_ connectionID: UUID) -> Bool {
        model.scope.connectionID == connectionID
    }

    private func title(_ s: SourceConfiguration) -> String {
        model.availability[s.id]?.isOffline == true ? "\(s.displayName)（离线）" : s.displayName
    }

    @ViewBuilder private func check(_ scope: LibraryScope, _ text: String, _ symbol: String) -> some View {
        if model.scope == scope { Label(text, systemImage: "checkmark") } else { Label(text, systemImage: symbol) }
    }
}

extension View {
    /// Adds the source switcher to the trailing toolbar.
    func scopeToolbar() -> some View {
        toolbar { ToolbarItem(placement: .primaryAction) { ScopeMenu() } }
    }
}

/// Every copy of a movie / episode across disks and servers, grouped by source (Infuse 版本选择 + 多来源)。
struct VersionPicker: View {
    let versions: [MediaVersion]
    @Binding var selection: Int64?
    var isDownloaded: (MediaVersion) -> Bool = { _ in false }
    @EnvironmentObject var model: AppModel

    private func isUsable(_ v: MediaVersion) -> Bool { v.isPlayable || isDownloaded(v) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "版本与来源")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(versions) { v in card(v) }
                }.padding(.vertical, 2)
            }
        }
    }

    private func card(_ v: MediaVersion) -> some View {
        let usable = isUsable(v)
        let on = (selection ?? versions.first(where: isUsable)?.file.id) == v.file.id
        return Button { if usable { selection = v.file.id } } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: model.symbol(for: v)).foregroundStyle(Theme.accent)
                    Text(model.sourceLabel(for: v)).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                }
                Text(quality(v)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(detail(v)).font(.system(size: 11)).foregroundStyle(usable ? .secondary : .tertiary).lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(minWidth: 170, alignment: .leading)
            .background(Color.primary.opacity(on ? 0.12 : 0.05), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.accent, lineWidth: on ? 2 : 0))
            .opacity(usable ? 1 : 0.5)
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(!usable)
        .help(usable ? v.file.fileName : status(v))
    }

    /// Servers often label a version with the file name; the probed quality ("2160p HDR10") says more.
    private func quality(_ v: MediaVersion) -> String {
        if let label = v.link.versionLabel, label != v.file.fileName, !label.hasPrefix(v.file.fileName) { return label }
        return v.file.derivedVersionLabel ?? v.label
    }

    private func detail(_ v: MediaVersion) -> String {
        var parts: [String] = []
        if isDownloaded(v) && !v.isPlayable { parts.append("已下载（离线可用）") }
        else if !v.isPlayable { parts.append(status(v)) }
        if v.file.size > 0 { parts.append(formatBytes(v.file.size)) }
        if let c = v.file.videoCodec { parts.append(c.uppercased()) }
        return parts.joined(separator: " · ")
    }

    private func status(_ v: MediaVersion) -> String {
        v.file.isMissing ? "已删除" : !v.isSourceEnabled ? "来源已隐藏" : "离线"
    }
}
