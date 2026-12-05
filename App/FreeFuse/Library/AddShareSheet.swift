import AppKit
import MediaSources
import SwiftUI

enum ShareKind: String, Identifiable, CaseIterable {
    case local, smb, ftp, sftp, alist, nfs, webdav, upnp, plex, emby, jellyfin, fnos, zspace
    case googleDrive, dropbox, oneDrive, box, pCloud, yandex, mega, aliyun, baidu, pan115, pan123, quark, tianyi189, guangya, pikpak
    var id: String { rawValue }
    var title: String {
        switch self {
        case .local: "添加本地文件夹"; case .smb: "添加 SMB"; case .ftp: "添加 FTP"; case .nfs: "添加 NFS"; case .webdav: "添加 WebDAV"; case .upnp: "添加 UPnP/DLNA"
        case .sftp: "添加 SFTP"
        case .alist: "添加 AList / OpenList"
        case .plex: "添加 Plex"; case .emby: "添加 Emby"; case .jellyfin: "添加 Jellyfin"
        case .fnos: "添加飞牛影视 (fnOS)"; case .zspace: "添加极空间 (ZSpace)"
        case .googleDrive: "Google Drive"; case .dropbox: "Dropbox"; case .oneDrive: "OneDrive"; case .box: "Box"; case .pCloud: "pCloud"
        case .yandex: "Yandex.Disk"; case .mega: "MEGA"; case .aliyun: "阿里云盘"; case .baidu: "百度网盘"; case .pan115: "115"; case .pan123: "123 云盘"
        case .quark: "夸克网盘"; case .tianyi189: "天翼云盘"; case .guangya: "光鸭云盘"; case .pikpak: "PikPak（WebDAV）"
        }
    }
    var badge: (String, Color) {
        switch self {
        case .local: ("folder.fill", .green); case .smb: ("server.rack", .indigo); case .ftp: ("arrow.up.arrow.down", .blue)
        case .sftp: ("lock.shield", .indigo)
        case .alist: ("list.bullet.rectangle", .teal)
        case .nfs: ("externaldrive.connected.to.line.below", .teal); case .webdav: ("globe", .purple); case .upnp: ("tv.and.mediabox", .pink)
        case .plex: ("p.square.fill", .orange); case .emby: ("e.square.fill", .green); case .jellyfin: ("j.square.fill", .purple)
        case .fnos: ("f.square.fill", .blue); case .zspace: ("z.square.fill", .cyan)
        case .googleDrive: ("externaldrive.fill.badge.icloud", Color(red: 0.16, green: 0.52, blue: 0.96))
        case .dropbox: ("shippingbox.fill", Color(red: 0.00, green: 0.38, blue: 1.00))
        case .oneDrive: ("cloud.fill", Color(red: 0.05, green: 0.45, blue: 0.85))
        case .box: ("cube.box.fill", Color(red: 0.00, green: 0.38, blue: 0.84))
        case .pCloud: ("cloud.fill", .teal)
        case .yandex: ("cloud.fill", .red)
        case .aliyun: ("cloud.fill", Color(red: 0.40, green: 0.35, blue: 0.95))
        case .baidu: ("cloud.fill", Color(red: 0.10, green: 0.48, blue: 0.96))
        case .pan115: ("cloud.fill", .orange)
        case .pan123: ("cloud.fill", Color(red: 0.25, green: 0.55, blue: 0.98))
        case .quark: ("cloud.fill", .cyan)
        case .tianyi189: ("cloud.fill", Color(red: 0.18, green: 0.50, blue: 0.92))
        case .pikpak: ("cloud.fill", Color(red: 0.22, green: 0.44, blue: 0.96))
        default: ("cloud.fill", .gray)
        }
    }
    var cloudProvider: CloudProvider? { CloudProvider(rawValue: rawValue) }
    var supportsProxy: Bool { self == .pikpak || SourceKind(rawValue: rawValue)?.supportsExplicitHTTPProxy == true }
    var supported: Bool { cloudProvider?.isAvailable ?? [.local, .smb, .ftp, .sftp, .alist, .nfs, .webdav, .upnp, .plex, .emby, .jellyfin, .fnos, .zspace, .pikpak].contains(self) }
    static let network: [ShareKind] = [.smb, .ftp, .sftp, .nfs, .webdav, .alist, .upnp]
    static let servers: [ShareKind] = [.plex, .emby, .jellyfin, .fnos, .zspace]
    static let clouds: [ShareKind] = [.googleDrive, .dropbox, .oneDrive, .box, .pCloud, .yandex, .mega, .aliyun, .baidu, .pan115, .pan123, .quark, .tianyi189, .guangya, .pikpak]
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
                group("云服务（Google Drive / 网盘）", ShareKind.clouds)
                Text("首次添加云盘会自动扫描一次建立海报墙；之后默认不后台自动扫描以防 API 限流，新增影片后点击「扫描变更」或按 ⌘R 即可更新。PikPak 使用 WebDAV 凭据。")
                    .font(.caption).foregroundStyle(.secondary)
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
                group("媒体服务器", ShareKind.servers)
                group("网络共享", ShareKind.network)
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
    @State private var sftpFingerprint = ""
    @State private var sftpUsePrivateKey = false
    @State private var sftpPrivateKey: String?
    @State private var sftpKeyFileName: String?
    @State private var proxyKind: MediaSources.ProxyConfiguration.Kind?
    @State private var proxyHost = ""
    @State private var proxyPort = ""
    @State private var proxyUsername = ""
    @State private var proxyPassword = ""
    @State private var allowInvalidCertificates = false
    @State private var smbShares: [SMBShareInfo] = []
    @State private var enumeratingSMB = false
    @State private var smbEnumError: String?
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
                if kind == .pikpak {
                    Text("在 PikPak 的设置 → 访问与集成 → WebDAV 中启用服务，填入页面显示的地址、用户名和密码。需要 PikPak 高级会员。")
                        .font(.caption).foregroundStyle(.secondary)
                    Link("PikPak 官方 WebDAV 说明", destination: URL(string: "https://mypikpak.com/en-US/faq")!)
                }
                if kind == .smb {
                    HStack {
                        TextField("共享名", text: $share, prompt: Text("media"))
                        Button(enumeratingSMB ? "枚举中…" : "枚举共享") { enumerateSMBShares() }
                            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || enumeratingSMB)
                    }
                    if let smbEnumError {
                        Text(smbEnumError).font(.caption).foregroundStyle(.red)
                    }
                    if !smbShares.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("可用共享（点选填入）").font(.caption).foregroundStyle(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(smbShares) { item in
                                        Button {
                                            share = item.name
                                            if name.isEmpty { name = item.name }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: "externaldrive.connected.to.line.below").font(.caption2)
                                                Text(item.name).font(.caption.weight(.medium))
                                            }
                                            .padding(.horizontal, 9).padding(.vertical, 4)
                                            .background(share == item.name ? Theme.accent.opacity(0.2) : Color.primary.opacity(0.07), in: Capsule())
                                            .foregroundStyle(share == item.name ? Theme.accent : .primary)
                                        }
                                        .buttonStyle(.plain)
                                        .help(item.comment ?? item.type)
                                    }
                                }
                            }
                        }
                    }
                }
                if kind == .nfs { TextField("导出路径", text: $share, prompt: Text("/volume1/video")) }
                if kind == .plex {
                    SecureField("X-Plex-Token", text: $token)
                } else if kind == .nfs {
                    Text("NFS 按主机授权，无需用户名和密码；需在 NAS 上允许本机 IP 访问该导出。").font(.caption).foregroundStyle(.secondary)
                } else if kind == .upnp {
                    Text("DLNA 服务器无需登录。地址填写设备描述地址（局域网中发现的设备会自动填好）。").font(.caption).foregroundStyle(.secondary)
                } else if kind == .sftp {
                    sftpFields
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
                    if kind == .smb {
                        TextField("端口", text: $port, prompt: Text("445"))
                    }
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
                    if kind.supportsProxy { proxyFields }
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
        switch kind { case .smb: "我的 SMB"; case .ftp: "我的 FTP"; case .sftp: "我的 SFTP"; case .alist: "我的 AList / OpenList"; case .upnp: "我的 DLNA"; case .nfs: "我的 NFS"; case .webdav: "我的 WebDAV"; case .pikpak: "我的 PikPak"; case .plex: "我的 Plex"; case .emby: "我的 Emby"; case .jellyfin: "我的 Jellyfin"; case .fnos: "我的飞牛影视"; case .zspace: "我的极空间"; default: "" }
    }
    private var addressPrompt: String {
        switch kind {
        case .smb: "nas.local 或 192.168.1.2"
        case .webdav: "https://example.com/dav/"
        case .pikpak: "从 PikPak 复制 WebDAV 地址"
        case .ftp: "nas.local 或 ftp://192.168.1.2/media"
        case .sftp: "sftp://nas.local:22/media"
        case .alist: "https://files.example.com"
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
        [.fnos, .zspace, .alist].contains(kind)
            && address.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("http://")
    }

    private func normalizedURL() -> URL? {
        var s = address.trimmingCharacters(in: .whitespaces)
        if !s.contains("://") {
            let prefix = [.fnos, .zspace, .alist].contains(kind) ? "https://" : "http://"
            s = prefix + s
        }
        return URL(string: s)
    }

    @ViewBuilder private var sftpFields: some View {
        TextField("用户名", text: $username)
        TextField("服务器主机指纹", text: $sftpFingerprint, prompt: Text("SHA256:…"))
        Text("从服务器管理员处获取 SHA256 主机指纹。").font(.caption).foregroundStyle(.secondary)
        Picker("认证", selection: $sftpUsePrivateKey) {
            Text("密码").tag(false)
            Text("SSH 私钥").tag(true)
        }
        .onChange(of: sftpUsePrivateKey) { _, _ in password = "" }
        if sftpUsePrivateKey {
            Button(sftpKeyFileName ?? "选择私钥文件…", action: selectSFTPPrivateKey)
            SecureField("私钥口令（可选）", text: $password)
        } else {
            SecureField("密码", text: $password)
        }
    }

    private var proxyFields: some View {
        SourceProxyFields(kind: $proxyKind, host: $proxyHost, port: $proxyPort, username: $proxyUsername,
                          password: $proxyPassword)
    }

    private func selectSFTPPrivateKey() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                guard let data = try handle.read(upToCount: 128 * 1024 + 1),
                      data.count <= 128 * 1024, let pem = String(data: data, encoding: .utf8),
                      pem.contains("PRIVATE KEY-----") else { throw FormError("请选择有效的 OpenSSH 或 PEM 私钥") }
                sftpPrivateKey = pem
                sftpKeyFileName = url.lastPathComponent
                error = nil
            } catch {
                sftpPrivateKey = nil
                sftpKeyFileName = nil
                self.error = AppModel.describe(error)
            }
        }
    }

    private func validatedRemoteURL(_ url: URL) throws -> URL {
        if SourceRegistry.containsSensitiveURLCredentials(url) {
            throw FormError("地址 URL 中不可包含用户名、密码或 token、sig、auth 等敏感鉴权参数，请改用下方凭据输入框填写")
        }
        return url
    }

    private func parsedSMBTarget() -> (host: String, port: Int?, pathShare: String?, hasEmbeddedCredentials: Bool) {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "smb://", with: "", options: .caseInsensitive)
        let hasCreds = host.contains("@")
        if let at = host.lastIndex(of: "@") {
            host = String(host[host.index(after: at)...])
        }
        var parsedPort = Int(port)
        var pathShare: String?
        if host.contains("/") {
            let parts = host.split(separator: "/", maxSplits: 1)
            host = String(parts[0])
            if parts.count > 1 { pathShare = String(parts[1]) }
        }
        if let i = host.lastIndex(of: ":"), let pp = Int(host[host.index(after: i)...]) {
            parsedPort = pp
            host = String(host[..<i])
        }
        return (host, parsedPort, pathShare, hasCreds)
    }

    private func enumerateSMBShares() {
        let parsed = parsedSMBTarget()
        guard !parsed.hasEmbeddedCredentials else {
            smbEnumError = "请勿在 SMB 地址中嵌入用户名或密码，请使用下方输入框填写"
            return
        }
        guard !parsed.host.isEmpty else {
            smbEnumError = "请先填写服务器地址"
            return
        }
        enumeratingSMB = true
        smbEnumError = nil
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = password.isEmpty ? nil : password
        Task {
            defer { enumeratingSMB = false }
            do {
                let list = try await SMBSource.enumerateShares(
                    host: parsed.host,
                    port: parsed.port,
                    username: user.isEmpty ? nil : user,
                    password: secret
                )
                smbShares = list
                if list.isEmpty { smbEnumError = "未发现可见共享，请确认权限或手动填写共享名" }
            } catch {
                smbShares = []
                smbEnumError = AppModel.describe(error)
            }
        }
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
                    let parsed = parsedSMBTarget()
                    guard !parsed.hasEmbeddedCredentials else { throw FormError("请勿在 SMB 地址中嵌入用户名或密码，请使用下方输入框填写") }
                    let finalShare = share.isEmpty ? (parsed.pathShare ?? "") : share
                    guard !parsed.host.isEmpty else { throw FormError("请填写 SMB 服务器地址") }
                    guard !finalShare.isEmpty else { throw FormError("请填写或枚举选择共享名") }
                    share = finalShare
                    config = .smb(
                        host: parsed.host,
                        port: parsed.port,
                        share: finalShare,
                        username: username.isEmpty ? nil : username,
                        name: displayName
                    )
                case .ftp:
                    var s = address.trimmingCharacters(in: .whitespaces)
                    if !s.contains("://") { s = (ftpSecurity == .implicit ? "ftps://" : "ftp://") + s }
                    guard var c = URLComponents(string: s), c.host?.isEmpty == false, ["ftp", "ftps"].contains(c.scheme?.lowercased() ?? "") else { throw FormError("地址无效") }
                    if let p = Int(port) { c.port = p }
                    guard let rawURL = c.url else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    config = .ftp(u, username: username.isEmpty ? nil : username, security: ftpSecurity,
                                  allowInvalidCertificates: allowInvalidCertificates, name: displayName)
                case .sftp:
                    let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    let urlString = input.contains("://") ? input : "sftp://" + input
                    guard let rawURL = URL(string: urlString), rawURL.scheme?.lowercased() == "sftp", rawURL.host() != nil else { throw FormError("SFTP 地址无效") }
                    let url = try validatedRemoteURL(rawURL)
                    let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !user.isEmpty else { throw FormError("请填写 SFTP 用户名") }
                    let auth: SFTPSource.Authentication
                    if sftpUsePrivateKey {
                        guard let sftpPrivateKey else { throw FormError("请选择 SSH 私钥文件") }
                        auth = .privateKey(pem: sftpPrivateKey, passphrase: pw)
                    } else {
                        guard let pw else { throw FormError("请填写 SFTP 密码") }
                        auth = .password(pw)
                    }
                    config = .sftp(url, username: user,
                                   hostKeyFingerprint: sftpFingerprint.trimmingCharacters(in: .whitespacesAndNewlines),
                                   name: displayName)
                    pw = String(decoding: try JSONEncoder().encode(auth), as: UTF8.self)
                case .alist:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let url = try validatedRemoteURL(rawURL)
                    let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !user.isEmpty, pw != nil else { throw FormError("请填写 AList 用户名和密码") }
                    config = .alist(url, username: user, allowInsecureHTTP: allowInsecureHTTP, name: displayName)
                case .nfs:
                    var host = address.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "nfs://", with: "")
                    guard !host.contains("@"), !host.contains("?"), !host.contains("#") else { throw FormError("NFS 地址无效，不可包含凭据或查询参数") }
                    var export = share
                    if let slash = host.firstIndex(of: "/") { if export.isEmpty { export = String(host[slash...]) }; host = String(host[..<slash]) }
                    if let colon = host.firstIndex(of: ":") { host = String(host[..<colon]) }
                    guard !host.isEmpty else { throw FormError("地址无效") }
                    guard !export.isEmpty else { throw FormError("请填写导出路径") }
                    config = .nfs(host: host, export: export.hasPrefix("/") ? export : "/" + export, name: displayName); pw = nil
                case .upnp:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    config = .upnp(u, name: displayName); pw = nil
                case .webdav:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    config = .webdav(u, username: username.isEmpty ? nil : username, auth: auth, name: displayName)
                case .pikpak:
                    let endpoint = address.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let rawURL = URL(string: endpoint) else { throw FormError("请填写 PikPak 提供的 HTTPS WebDAV 地址") }
                    let url = try validatedRemoteURL(rawURL)
                    guard pw != nil else { throw FormError("请填写 PikPak 提供的 WebDAV 密码") }
                    config = try .pikPakWebDAV(url, username: username, name: displayName)
                case .emby, .jellyfin:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .jellyfin(u, username: username, emby: kind == .emby, name: displayName)
                case .fnos:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    if u.scheme?.lowercased() == "http" && !allowInsecureHTTP {
                        throw FormError("使用明文 HTTP 连接前，请先开启“允许局域网明文 HTTP 连接”")
                    }
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .fnos(u, username: username, name: displayName, allowInsecureHTTP: allowInsecureHTTP)
                case .zspace:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    if u.scheme?.lowercased() == "http" && !allowInsecureHTTP {
                        throw FormError("使用明文 HTTP 连接前，请先开启“允许局域网明文 HTTP 连接”")
                    }
                    guard !username.isEmpty else { throw FormError("请填写用户名") }
                    config = .zspace(u, username: username, name: displayName, allowInsecureHTTP: allowInsecureHTTP)
                case .plex:
                    guard let rawURL = normalizedURL() else { throw FormError("地址无效") }
                    let u = try validatedRemoteURL(rawURL)
                    config = .plex(u, name: displayName); pw = nil; tk = token.isEmpty ? nil : token
                default: throw FormError("暂不支持")
                }
                var proxySecret: String?
                if let proxyKind, config.kind.supportsExplicitHTTPProxy {
                    let host = proxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
                    let user = proxyUsername.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let port = Int(proxyPort), (1...65535).contains(port) else {
                        throw FormError("请填写有效的代理端口")
                    }
                    guard user.isEmpty || !proxyPassword.isEmpty else { throw FormError("请填写代理密码") }
                    config.proxy = MediaSources.ProxyConfiguration(kind: proxyKind, host: host, port: port,
                                                                   username: user.isEmpty ? nil : user)
                    proxySecret = user.isEmpty ? nil : proxyPassword
                }
                try await model.addSource(config, password: pw, token: tk, libraryMode: [.plex, .emby, .jellyfin, .fnos, .zspace].contains(kind) ? libraryMode : showInLibrary,
                                          showInAll: showInAll || libraryMode, proxyPassword: proxySecret)
                model.route = .source(config.id)
                done()
            } catch { self.error = "连接失败：\(AppModel.describe(error))" }
        }
    }
}

private struct SourceProxyFields: View {
    typealias Proxy = MediaSources.ProxyConfiguration
    @Binding var kind: Proxy.Kind?
    @Binding var host: String
    @Binding var port: String
    @Binding var username: String
    @Binding var password: String
    var canReusePassword = false

    var body: some View {
        Picker("来源代理", selection: $kind) {
            Text("跟随系统设置").tag(nil as Proxy.Kind?)
            Text("HTTP CONNECT").tag(Optional(Proxy.Kind.http))
            Text("SOCKS5").tag(Optional(Proxy.Kind.socks5))
        }
        if let kind {
            TextField("代理主机", text: $host, prompt: Text("127.0.0.1"))
            TextField("代理端口", text: $port, prompt: Text(kind == .http ? "8080" : "1080"))
            TextField("代理用户名（可选）", text: $username)
            if !username.isEmpty {
                SecureField("代理密码", text: $password, prompt: canReusePassword ? Text("留空保留已存密码") : nil)
            }
        }
    }
}

struct SourceProxyEditSheet: View {
    private let source: SourceConfiguration
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State private var kind: MediaSources.ProxyConfiguration.Kind?
    @State private var host: String
    @State private var port: String
    @State private var username: String
    @State private var password = ""
    @State private var error: String?
    @State private var saving = false

    init(source: SourceConfiguration) {
        self.source = source
        _kind = State(initialValue: source.proxy?.kind)
        _host = State(initialValue: source.proxy?.host ?? "")
        _port = State(initialValue: source.proxy.map { String($0.port) } ?? "")
        _username = State(initialValue: source.proxy?.username ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(source.displayName).font(.headline).padding(.top)
            Form {
                SourceProxyFields(kind: $kind, host: $host, port: $port, username: $username, password: $password,
                                  canReusePassword: proposedConfiguration == source.proxy)
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "正在保存…" : "保存", action: save)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 310)
        .disabled(saving)
        .interactiveDismissDisabled(saving)
    }

    private var proposedConfiguration: MediaSources.ProxyConfiguration? {
        guard let kind, let port = Int(port), (1...65535).contains(port) else { return nil }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(kind: kind, host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                     port: port, username: user.isEmpty ? nil : user)
    }

    private func save() {
        let proxy = proposedConfiguration
        if kind != nil, proxy == nil {
            error = "请填写有效的代理端口"
            return
        }
        if proxy?.username != nil, proxy != source.proxy, password.isEmpty {
            error = "请填写代理密码"
            return
        }
        let secret = proxy?.username != nil && !password.isEmpty ? password : nil
        saving = true
        Task {
            defer { saving = false }
            do {
                try await model.updateSourceProxy(source.id, proxy: proxy, password: secret)
                dismiss()
            } catch {
                self.error = AppModel.describe(error)
            }
        }
    }
}

struct FormError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
