import AppKit
import MediaSources
import SwiftUI

enum ShareKind: String, Identifiable, CaseIterable {
    case local, smb, ftp, nfs, webdav, upnp, plex, emby, jellyfin, fnos, zspace
    case googleDrive, dropbox, oneDrive, box, pCloud, yandex, mega, aliyun, baidu, pan115, pan123, quark, tianyi189, guangya
    var id: String { rawValue }
    var title: String {
        switch self {
        case .local: "添加本地文件夹"; case .smb: "添加 SMB"; case .ftp: "添加 FTP"; case .nfs: "添加 NFS"; case .webdav: "添加 WebDAV"; case .upnp: "添加 UPnP/DLNA"
        case .plex: "添加 Plex"; case .emby: "添加 Emby"; case .jellyfin: "添加 Jellyfin"
        case .fnos: "添加飞牛影视 (fnOS)"; case .zspace: "添加极空间 (ZSpace)"
        case .googleDrive: "Google Drive"; case .dropbox: "Dropbox"; case .oneDrive: "OneDrive"; case .box: "Box"; case .pCloud: "pCloud"
        case .yandex: "Yandex.Disk"; case .mega: "MEGA"; case .aliyun: "阿里云盘"; case .baidu: "百度网盘"; case .pan115: "115"; case .pan123: "123 云盘"
        case .quark: "夸克网盘"; case .tianyi189: "天翼云盘"; case .guangya: "光鸭云盘"
        }
    }
    var badge: (String, Color) {
        switch self {
        case .local: ("folder.fill", .green); case .smb: ("server.rack", .indigo); case .ftp: ("arrow.up.arrow.down", .blue)
        case .nfs: ("externaldrive.connected.to.line.below", .teal); case .webdav: ("globe", .purple); case .upnp: ("tv.and.mediabox", .pink)
        case .plex: ("p.square.fill", .orange); case .emby: ("e.square.fill", .green); case .jellyfin: ("j.square.fill", .purple)
        case .fnos: ("f.square.fill", .blue); case .zspace: ("z.square.fill", .cyan)
        default: ("cloud.fill", .gray)
        }
    }
    var cloudProvider: CloudProvider? { CloudProvider(rawValue: rawValue) }
    var supported: Bool { cloudProvider?.isAvailable ?? [.local, .smb, .ftp, .nfs, .webdav, .upnp, .plex, .emby, .jellyfin, .fnos, .zspace].contains(self) }
    static let network: [ShareKind] = [.smb, .ftp, .nfs, .webdav, .upnp]
    static let servers: [ShareKind] = [.plex, .emby, .jellyfin, .fnos, .zspace]
    static let clouds: [ShareKind] = [.googleDrive, .dropbox, .oneDrive, .box, .pCloud, .yandex, .mega, .aliyun, .baidu, .pan115, .pan123, .quark, .tianyi189, .guangya]
}

/// Infuse "Add Share" sheet: left = Direct URL / Downloads / saved shares, right = protocol list → form.
struct AddShareSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var kind: ShareKind?
    @State private var discovered: [DiscoveredService] = []

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                HStack { Button { dismiss() } label: { Image(systemName: "xmark").padding(8).background(.quaternary, in: Circle()) }.buttonStyle(.plain).keyboardShortcut(.cancelAction); Spacer() }
                    .padding(.bottom, 12)
                Button { directURL() } label: { Label("通过直接 URL", systemImage: "network") }.buttonStyle(.plain).padding(.vertical, 5)
                Button { model.route = .downloads; dismiss() } label: { Label("下载", systemImage: "icloud.and.arrow.down") }.buttonStyle(.plain).padding(.vertical, 5)
                Text("已保存的共享").font(.caption).foregroundStyle(.secondary).padding(.top, 14)
                Button { kind = nil } label: { Label("添加…", systemImage: "plus") }.buttonStyle(.plain).padding(.vertical, 5)
                    .foregroundStyle(kind == nil ? Theme.accent : .primary)
                ForEach(model.sources) { s in
                    Button { model.route = .source(s.id); dismiss() } label: { Label(s.displayName, systemImage: s.symbol).lineLimit(1) }
                        .buttonStyle(.plain).padding(.vertical, 5)
                }
                Spacer()
                DiskSpaceView()
            }
            .padding(18).frame(width: 240).background(Color.secondary.opacity(0.06))
            Divider()
            Group {
                if let kind, let provider = kind.cloudProvider {
                    CloudShareForm(provider: provider, back: { self.kind = nil }, done: { dismiss() })
                }
                else if let kind { ShareForm(kind: kind, back: { self.kind = nil }, done: { dismiss() }) }
                else { chooser }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 820, height: 600)
        .task {
            async let bonjour = Discovery.browseOnce(duration: .seconds(2))
            async let jf = Discovery.jellyfin(timeout: 1.5)
            async let dlna = Discovery.upnp(timeout: 2)
            discovered = await bonjour + jf + dlna
        }
    }

    private var chooser: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("添加共享").font(.headline).frame(maxWidth: .infinity)
                group("本地共享", [.local])
                group("网络共享", ShareKind.network)
                group("媒体服务器", ShareKind.servers)
                if !discovered.isEmpty {
                    Text("在局域网中发现").font(.caption).foregroundStyle(.secondary)
                    CardGroup {
                        ForEach(discovered) { d in
                            Button {
                                switch d.kind {
                                case .smb: kind = .smb
                                case .webdav: kind = .webdav
                                case .upnp: kind = .upnp
                                case .ftp: kind = .ftp
                                case .nfs: kind = .nfs
                                case .emby: kind = .emby
                                case .plex: kind = .plex
                                case .jellyfin: kind = .jellyfin
                                default: kind = .jellyfin
                                }
                                ShareForm.prefill = d
                            } label: {
                                HStack {
                                    Label(d.name, systemImage: "wifi")
                                    if d.kind == .upnp, d.serverID?.localizedCaseInsensitiveContains("plex") == true {
                                        Text("Plex 的 DLNA 功能有限，建议改用 Plex 来源").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer(); Text(d.kind == .upnp ? "DLNA" : d.kind.rawValue.uppercased()).foregroundStyle(.secondary)
                                }
                                    .padding(10).contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
                group("云服务", ShareKind.clouds)
                Text("云盘使用你自己的开发者应用凭据；首次添加时配置并授权。MEGA 与光鸭尚未接入。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(24)
        }
    }

    private func group(_ title: String, _ kinds: [ShareKind]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            CardGroup {
                ForEach(Array(kinds.enumerated()), id: \.1) { i, k in
                    Button { if k == .local { addLocal() } else { kind = k } } label: {
                        HStack(spacing: 10) {
                            RoundedRectangle(cornerRadius: 6).fill(k.badge.1).frame(width: 26, height: 26)
                                .overlay(Image(systemName: k.badge.0).font(.system(size: 13)).foregroundStyle(.white))
                            Text(k.title).fontWeight(.semibold)
                            if !k.supported { Text("暂不支持").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }.padding(.horizontal, 12).padding(.vertical, 9).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(!k.supported).opacity(k.supported ? 1 : 0.5)
                    if i < kinds.count - 1 { Divider().padding(.leading, 48) }
                }
            }
        }
    }

    /// 与文件页共用同一个 Finder 选择界面（`AppModel.pickLocalFolders`），选完就收起这个面板。
    private func addLocal() {
        dismiss()
        // 等面板收起后再弹 NSOpenPanel，避免两个模态窗口叠在一起。
        DispatchQueue.main.async { [model] in model.pickLocalFolders() }
    }

    private func directURL() {
        guard let s = promptText("通过直接 URL 播放", message: "http(s) 视频地址、m3u8 或 STRM 中的链接"), let url = URL(string: s) else { return }
        dismiss(); model.playURL(url)
    }
}

struct DiskSpaceView: View {
    var body: some View {
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let free = values?.volumeAvailableCapacityForImportantUsage ?? 0
        let total = Int64(values?.volumeTotalCapacity ?? 1)
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(formatBytes(free)) 可用").font(.caption)
            ProgressView(value: Double(total - free), total: Double(max(total, 1))).tint(Theme.accent)
        }.padding(10).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Connection form: Name / Address / Username / Password (+ Advanced), as in Infuse "Add SMB".
struct ShareForm: View {
    let kind: ShareKind
    let back: () -> Void
    let done: () -> Void
    @MainActor static var prefill: DiscoveredService?
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var address = ""
    @State private var share = ""
    @State private var username = ""
    @State private var password = ""
    @State private var token = ""
    @State private var port = ""
    @State private var auth: WebDAVSource.AuthScheme = .automatic
    @State private var ftpSecurity: FTPSource.Security = .none
    @State private var allowInvalidCertificates = false
    @State private var libraryMode = false
    @State private var showInLibrary = true
    @State private var showInAll = true
    @State private var allowInsecureHTTP = false
    @State private var advanced = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text(kind.title).font(.headline)
                HStack { Button(action: back) { Image(systemName: "chevron.left").padding(8).background(.quaternary, in: Circle()) }.buttonStyle(.plain); Spacer() }
            }.padding(18)
            Form {
                TextField("名称", text: $name, prompt: Text(defaultName))
                TextField("地址", text: $address, prompt: Text(addressPrompt))
                if kind == .smb { TextField("共享名", text: $share, prompt: Text("media")) }
                if kind == .nfs { TextField("导出路径", text: $share, prompt: Text("/volume1/video")) }
                if kind == .plex {
                    SecureField("X-Plex-Token", text: $token)
                } else if kind == .nfs {
                    Text("NFS 按主机授权，无需用户名和密码；需在 NAS 上允许本机 IP 访问该导出。").font(.caption).foregroundStyle(.secondary)
                } else if kind == .upnp {
                    Text("DLNA 服务器无需登录。地址填写设备描述地址（局域网中发现的设备会自动填好）。").font(.caption).foregroundStyle(.secondary)
                } else {
                    TextField("用户名", text: $username, prompt: Text(kind == .smb ? "guest" : "username"))
                    SecureField("密码", text: $password)
                }
                if isExplicitPlaintextNAS {
                    Text("安全提示：明文 HTTP 会以未加密方式传输账号密码和会话令牌，仅建议在受信任的局域网内使用。")
                        .font(.caption).foregroundStyle(.orange)
                    Toggle("允许局域网明文 HTTP 连接", isOn: $allowInsecureHTTP)
                }
                DisclosureGroup("高级", isExpanded: $advanced) {
                    if kind == .smb { TextField("端口", text: $port, prompt: Text("445")) }
                    if kind == .ftp {
                        TextField("端口", text: $port, prompt: Text(ftpSecurity == .implicit ? "990" : "21"))
                        Picker("加密", selection: $ftpSecurity) {
                            Text("无（FTP）").tag(FTPSource.Security.none); Text("显式 TLS（FTPES）").tag(FTPSource.Security.explicit)
                            Text("隐式 TLS（FTPS）").tag(FTPSource.Security.implicit)
                        }
                        if ftpSecurity != .none { Toggle("允许自签名证书", isOn: $allowInvalidCertificates) }
                    }
                    if kind == .webdav {
                        Picker("认证", selection: $auth) {
                            Text("自动").tag(WebDAVSource.AuthScheme.automatic); Text("Basic").tag(WebDAVSource.AuthScheme.basic)
                            Text("Digest").tag(WebDAVSource.AuthScheme.digest); Text("无").tag(WebDAVSource.AuthScheme.none)
                        }
                    }
                    if [.plex, .emby, .jellyfin, .fnos, .zspace].contains(kind) {
                        Toggle("在“全部”中显示（同步标题、版本和封面，不缓存视频）", isOn: $showInAll)
                        Toggle("资料库模式（按本地规则刮削元数据，可只选部分资料库）", isOn: $libraryMode)
                        Text("开启“在全部中显示”后，同一部影片在本地硬盘和各服务器上的副本会合并为一项，点开即可选择从哪里播放。").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Toggle("在资料库中显示（扫描并识别海报元数据）", isOn: $showInLibrary)
                        Text("关闭后只在“文件”中按文件夹浏览，不会自动扫描海报和剧集信息到资料库。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button { add() } label: { (busy ? Text("正在连接…") : Text("添加")).frame(width: 110) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(busy || address.isEmpty).keyboardShortcut(.defaultAction)
                Spacer()
            }.padding(.bottom, 22)
        }
        .onAppear {
            if let p = Self.prefill {
                name = p.name
                if let h = p.host { address = h + (p.port.map { ":\($0)" } ?? "") }
                if let u = p.url { address = u.absoluteString }
                Self.prefill = nil
            }
        }
    }

    private var defaultName: String {
        switch kind { case .smb: "我的 SMB"; case .ftp: "我的 FTP"; case .upnp: "我的 DLNA"; case .nfs: "我的 NFS"; case .webdav: "我的 WebDAV"; case .plex: "我的 Plex"; case .emby: "我的 Emby"; case .jellyfin: "我的 Jellyfin"; case .fnos: "我的飞牛影视"; case .zspace: "我的极空间"; default: "" }
    }
    private var addressPrompt: String {
        switch kind {
        case .smb: "nas.local 或 192.168.1.2"
        case .webdav: "https://example.com/dav/"
        case .ftp: "nas.local 或 ftp://192.168.1.2/media"
        case .upnp: "http://192.168.1.2:8200/rootDesc.xml"
        case .nfs: "nas.local 或 nfs://192.168.1.2/volume1/video"
        case .plex: "http://192.168.1.2:32400"
        case .emby, .jellyfin: "http://192.168.1.2:8096"
        case .fnos: "https://192.168.1.2:5666"
        case .zspace: "https://192.168.1.2:5055"
        default: ""
        }
    }

    private var isExplicitPlaintextNAS: Bool {
        (kind == .fnos || kind == .zspace)
            && address.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://")
    }

    private func normalizedURL() -> URL? {
        var s = address.trimmingCharacters(in: .whitespaces)
        if !s.contains("://") {
            let prefix = (kind == .fnos || kind == .zspace) ? "https://" : "http://"
            s = prefix + s
        }
        return URL(string: s)
    }

    private func add() {
        busy = true; error = nil
        let displayName = name.isEmpty ? defaultName : name
        Task {
            defer { busy = false }
            do {
                var config: SourceConfiguration
                var pw: String? = password.isEmpty ? nil : password
                var tk: String?
                switch kind {
                case .smb:
                    var host = address.replacingOccurrences(of: "smb://", with: "")
                    var p = Int(port)
                    if let i = host.lastIndex(of: ":"), let pp = Int(host[host.index(after: i)...]) { p = pp; host = String(host[..<i]) }
                    if host.contains("/") { let parts = host.split(separator: "/", maxSplits: 1); host = String(parts[0]); if share.isEmpty { share = String(parts[1]) } }
                    guard !share.isEmpty else { throw FormError("请填写共享名") }
                    config = .smb(host: host, port: p, share: share, username: username.isEmpty ? nil : username, name: displayName)
                case .ftp:
                    var s = address.trimmingCharacters(in: .whitespaces)
                    if !s.contains("://") { s = (ftpSecurity == .implicit ? "ftps://" : "ftp://") + s }
                    guard var c = URLComponents(string: s), c.host?.isEmpty == false, ["ftp", "ftps"].contains(c.scheme?.lowercased() ?? "") else { throw FormError("地址无效") }
                    if let p = Int(port) { c.port = p }
                    c.user = nil; c.password = nil
                    guard let u = c.url else { throw FormError("地址无效") }
                    config = .ftp(u, username: username.isEmpty ? nil : username, security: ftpSecurity,
                                  allowInvalidCertificates: allowInvalidCertificates, name: displayName)
                case .nfs:
                    var host = address.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "nfs://", with: "")
                    var export = share
                    if let slash = host.firstIndex(of: "/") { if export.isEmpty { export = String(host[slash...]) }; host = String(host[..<slash]) }
                    if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
                    guard !host.isEmpty else { throw FormError("地址无效") }
                    guard !export.isEmpty else { throw FormError("请填写导出路径") }
                    config = .nfs(host: host, export: export.hasPrefix("/") ? export : "/" + export, name: displayName); pw = nil
                case .upnp:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    config = .upnp(u, name: displayName); pw = nil
                case .webdav:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    config = .webdav(u, username: username.isEmpty ? nil : username, auth: auth, name: displayName)
                case .emby, .jellyfin:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .jellyfin(u, username: username, emby: kind == .emby, name: displayName)
                case .fnos:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    if u.scheme?.lowercased() == "http" && !allowInsecureHTTP {
                        throw FormError("使用明文 HTTP 连接前，请先开启“允许局域网明文 HTTP 连接”")
                    }
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .fnos(u, username: username, name: displayName, allowInsecureHTTP: allowInsecureHTTP)
                case .zspace:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    if u.scheme?.lowercased() == "http" && !allowInsecureHTTP {
                        throw FormError("使用明文 HTTP 连接前，请先开启“允许局域网明文 HTTP 连接”")
                    }
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .zspace(u, username: username, name: displayName, allowInsecureHTTP: allowInsecureHTTP)
                case .plex:
                    guard let u = normalizedURL() else { throw FormError("地址无效") }
                    config = .plex(u, name: displayName); pw = nil; tk = token.isEmpty ? nil : token
                default: throw FormError("暂不支持")
                }
                try await model.addSource(config, password: pw, token: tk, libraryMode: [.plex, .emby, .jellyfin, .fnos, .zspace].contains(kind) ? libraryMode : showInLibrary,
                                          showInAll: showInAll || libraryMode)
                model.route = .source(config.id)
                done()
            } catch { self.error = "连接失败：\(AppModel.describe(error))" }
        }
    }
}

struct FormError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
