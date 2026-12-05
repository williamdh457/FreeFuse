import AppKit
import AuthenticationServices
import CoreImage.CIFilterBuiltins
import MediaSources
import SwiftUI

/// Keeps ASWebAuthenticationSession alive and anchors the system consent sheet to our window.
@MainActor
final class CloudBrowserAuthorization: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var pending: CheckedContinuation<URL, Error>?
    private var flowID = UUID()

    func open(_ request: CloudOAuth.Request) async throws -> URL {
        cancel()
        let flowID = self.flowID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                let auth = ASWebAuthenticationSession(url: request.url, callbackURLScheme: request.callbackScheme) { [weak self] url, error in
                    Task { @MainActor in
                        guard let self, self.flowID == flowID, let pending = self.pending else { return }
                        self.pending = nil; self.session = nil
                        if let url { pending.resume(returning: url) }
                        else { pending.resume(throwing: error ?? CancellationError()) }
                    }
                }
                auth.presentationContextProvider = self
                session = auth
                if !auth.start() {
                    pending = nil; session = nil
                    continuation.resume(throwing: FormError("无法启动浏览器授权，请使用手动回调"))
                }
            }
        } onCancel: { Task { @MainActor in self.cancel() } }
    }

    func cancel() {
        flowID = UUID()
        session?.cancel(); session = nil
        let continuation = pending; pending = nil
        continuation?.resume(throwing: CancellationError())
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.mainWindow ?? ASPresentationAnchor()
    }
}

struct CloudCredentialEditor: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var provider: CloudProvider = .dropbox
    @State private var clientID = ""
    @State private var secret = ""
    @State private var redirect = ""
    @State private var message: String?
    var initialProvider: CloudProvider?
    private var keychain: KeychainStore { model.backend.registry.keychain }

    var body: some View {
        VStack(spacing: 0) {
            HStack { Text("云盘开发者凭据").font(.headline); Spacer(); Button("完成") { dismiss() } }.padding()
            Form {
                Picker("提供商", selection: $provider) {
                    ForEach(CloudProvider.allCases.filter { $0.isAvailable && $0.authStyle != .cookieSession }) { Text($0.displayName).tag($0) }
                }
                TextField("Client ID", text: $clientID)
                SecureField(provider.requiresClientSecret ? "Client Secret（必填）" : "Client Secret（按应用类型选填）", text: $secret)
                if provider.authStyle == .authorizationCode {
                    TextField("回调地址", text: $redirect, prompt: Text(provider.defaultRedirectURI))
                    Text(provider == .googleDrive ? "Google 请创建“桌面应用”OAuth 客户端。默认使用 IPv4 本机回调，端口 0 会自动分配空闲端口；Client Secret 如有提供请填写。" : "请在开放平台登记完全相同的回调地址。不接受自定义 scheme 的平台可配置 IPv4 本机回调，或复制完整回调地址。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Link("前往 \(provider.displayName) 开放平台", destination: provider.developerPortal)
                Text("请使用自己的开发者应用。凭据和账号令牌仅保存在本机钥匙串；更换应用后，已有来源需要重新授权。")
                    .font(.caption).foregroundStyle(.secondary)
                if provider == .googleDrive { GoogleDriveSetupGuideView() }
                HStack {
                    Button("保存到钥匙串") { save() }.buttonStyle(.borderedProminent)
                    Button("移除凭据", role: .destructive) {
                        do { try CloudAppCredential.remove(provider, keychain: keychain); load(); message = "已移除开发者凭据" }
                        catch { message = AppModel.describe(error) }
                    }
                }
                if let message { Text(message).font(.callout).textSelection(.enabled) }
            }.formStyle(.grouped)
        }
        .frame(width: 580, height: 470)
        .onAppear { if let initialProvider { provider = initialProvider }; load() }
        .onChange(of: provider) { _, _ in load() }
    }

    private func load() {
        let c = CloudAppCredential.load(provider, keychain: keychain)
        clientID = c?.clientID ?? ""; secret = c?.clientSecret ?? ""; redirect = c?.redirectURI ?? ""; message = nil
    }

    private func save() {
        let c = CloudAppCredential(clientID: clientID.trimmingCharacters(in: .whitespacesAndNewlines),
                                   clientSecret: secret.isEmpty ? nil : secret,
                                   redirectURI: redirect.isEmpty ? nil : redirect.trimmingCharacters(in: .whitespacesAndNewlines))
        do { try c.validate(for: provider); try c.save(provider, keychain: keychain); message = "已保存" }
        catch { message = AppModel.describe(error) }
    }
}

struct CloudShareForm: View {
    let provider: CloudProvider
    let back: () -> Void
    let done: () -> Void
    var existingID: UUID? = nil
    @EnvironmentObject var model: AppModel
    @StateObject private var browser = CloudBrowserAuthorization()
    @State private var name = ""
    @State private var showInLibrary = true
    @State private var configuring = false
    @State private var request: CloudOAuth.Request?
    @State private var callback = ""
    @State private var qrPayload: String?
    @State private var busy = false
    @State private var status: String?
    @State private var work: Task<Void, Never>?
    @State private var sharedLink = ""
    @State private var sharedFolders: [CloudItem] = []
    @State private var cookieInput = ""
    private var keychain: KeychainStore { model.backend.registry.keychain }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if existingID != nil {
                    Button("关闭") { stop(); back() }.keyboardShortcut(.cancelAction)
                } else {
                    Button { stop(); back() } label: { Image(systemName: "chevron.left") }
                }
                Spacer(); Text(provider.displayName).font(.headline); Spacer()
            }.padding(18)
            Form {
                if existingID == nil {
                    TextField("名称", text: $name, prompt: Text(provider.displayName))
                    Toggle("在资料库中显示（扫描标题与插图，不缓存视频）", isOn: $showInLibrary)
                    Text("开启后首次添加会自动扫描一遍建立海报墙；之后为防云盘 API 限流，打开软件不会自动全盘扫描，新增影片后点右上角「扫描变更」或按 ⌘R 即可手动更新。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("账号授权") {
                    if provider.authStyle == .cookieSession {
                        SecureField("浏览器会话 Cookie", text: $cookieInput)
                        Text("从浏览器开发者工具复制完整 Cookie；FreeFuse 仅在请求头中使用并保存在本机钥匙串。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("连接并保存") { start() }
                            .buttonStyle(.borderedProminent)
                            .disabled(busy || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("配置开发者凭据…") { configuring = true }.disabled(busy)
                        Link("申请自己的开发者应用", destination: provider.developerPortal)
                        Button(provider.authStyle == .deviceQRCode ? "生成登录二维码" : provider.authStyle == .clientCredentials ? "连接账号" : "使用浏览器授权") {
                            start()
                        }.buttonStyle(.borderedProminent).disabled(busy)
                        if let qrPayload, let qr = qrImage(qrPayload) {
                            Image(nsImage: qr).interpolation(.none).resizable().frame(width: 190, height: 190)
                            Text("使用 115 App 扫描并确认；二维码最多等待 5 分钟。").font(.caption)
                        }
                    }
                    if busy { HStack { ProgressView().controlSize(.small); Text("正在等待授权…"); Button("取消") { stop() } } }
                }
                if provider == .oneDrive, existingID != nil {
                    Section("共享文件夹") {
                        TextField("OneDrive / SharePoint 共享链接", text: $sharedLink)
                        Button("添加共享文件夹") { addSharedFolder() }.disabled(busy || sharedLink.isEmpty)
                        ForEach(sharedFolders, id: \.self) { item in
                            HStack {
                                Text(item.name); Spacer()
                                Button("从此来源移除") { removeSharedFolder(item) }.disabled(busy)
                            }
                        }
                        Text("添加你已有访问权限的文件夹，之后会显示在此来源的“已添加的共享文件夹”中。微软旧的共享列表接口已弃用。").font(.caption).foregroundStyle(.secondary)
                        Text("移除只取消 FreeFuse 中的入口，不会删除云端文件。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if provider.authStyle == .authorizationCode {
                    DisclosureGroup("手动授权回调") {
                        Button("在默认浏览器打开授权页") { start(manual: true) }.disabled(busy)
                        TextField("完整回调 URL（含 state 和 code）", text: $callback)
                        Button("完成授权") { completeManual() }.disabled(busy || request == nil || callback.isEmpty)
                    }
                }
                if provider == .googleDrive {
                    Section { GoogleDriveSetupGuideView() }
                }
                if let status { Text(status).font(.callout).foregroundStyle(.secondary) }
                Text("授权成功后测试连接，再保存来源。Google Drive 和 Box 直接使用带授权头的流；其他云盘按需取得临时链接。")
                    .font(.caption).foregroundStyle(.secondary)
            }.formStyle(.grouped)
        }
        .sheet(isPresented: $configuring) { CloudCredentialEditor(initialProvider: provider).environmentObject(model) }
        .task { await loadSharedFolders() }
        .onDisappear { stop() }
    }

    private func credential() throws -> CloudAppCredential {
        guard let c = CloudAppCredential.load(provider, keychain: keychain) else { throw FormError("请先配置 \(provider.displayName) 开发者凭据") }
        try c.validate(for: provider)
        return c
    }

    private func addSharedFolder() {
        guard let id = existingID, let url = URL(string: sharedLink.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        busy = true; status = nil
        work = Task { @MainActor in
            defer { busy = false }
            do {
                let name = try await CloudDrives.addOneDriveSharedFolder(url, sourceID: id, keychain: keychain)
                if let config = model.source(id) { try await model.backend.registry.update(config) }
                sharedLink = ""; status = "已添加：\(name)"
                await loadSharedFolders()
                if model.source(id)?.includedInLibrary == true { model.scan(id) }
            } catch { status = "添加失败：\(AppModel.describe(error))" }
        }
    }

    private func loadSharedFolders() async {
        guard provider == .oneDrive, let id = existingID else { return }
        do { sharedFolders = try await CloudDrives.oneDriveSharedFolders(sourceID: id, keychain: keychain) }
        catch { status = AppModel.describe(error) }
    }

    private func removeSharedFolder(_ item: CloudItem) {
        guard let id = existingID else { return }
        busy = true
        work = Task { @MainActor in
            defer { busy = false }
            do {
                try await CloudDrives.removeOneDriveSharedFolder(item, sourceID: id, keychain: keychain)
                if let config = model.source(id) { try await model.backend.registry.update(config) }
                await loadSharedFolders(); status = "已移除入口：\(item.name)"
                if model.source(id)?.includedInLibrary == true { model.scan(id) }
            } catch { status = AppModel.describe(error) }
        }
    }

    private func start(manual: Bool = false) {
        stop(); status = nil
        work = Task { @MainActor in
            busy = true
            defer { busy = false }
            do {
                let token: OAuthToken
                switch provider.authStyle {
                case .cookieSession:
                    let raw = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !raw.isEmpty else { throw FormError("请填写会话 Cookie") }
                    token = try CloudOAuth.cookieToken(raw)
                case .authorizationCode:
                    var c = try credential()
                    if let redirect = URLComponents(string: c.redirectURI ?? provider.defaultRedirectURI),
                       redirect.scheme == "http", redirect.host == "127.0.0.1" {
                        let server = try await OAuthLoopback.listen(port: UInt16(exactly: redirect.port ?? 0) ?? 0,
                                                                   path: redirect.path.isEmpty ? "/callback" : redirect.path)
                        defer { Task { await server.cancel() } }
                        c.redirectURI = await server.redirectURI
                        let r = try CloudOAuth.authorizationRequest(provider, credential: c); request = r
                        await server.expect(state: r.state)
                        guard NSWorkspace.shared.open(r.url) else { throw FormError("无法打开默认浏览器") }
                        let url = try await server.wait()
                        token = try await CloudOAuth.exchange(provider, credential: c, request: r, callback: url)
                        break
                    }
                    let r = try CloudOAuth.authorizationRequest(provider, credential: c); request = r
                    if manual { NSWorkspace.shared.open(r.url); status = "完成授权后，把完整回调 URL 粘贴到下方。"; return }
                    let url = try await browser.open(r)
                    token = try await CloudOAuth.exchange(provider, credential: c, request: r, callback: url)
                case .deviceQRCode:
                    let c = try credential()
                    let pending = try await Pan115Auth.start(credential: c)
                    qrPayload = pending.qrPayload
                    token = try await Pan115Auth.wait(pending)
                case .clientCredentials:
                    let c = try credential()
                    token = try await CloudOAuth.clientToken(provider, credential: c)
                }
                try Task.checkCancellation()
                try await save(token)
            } catch is CancellationError { status = "授权已取消" }
            catch { status = "授权失败：\(AppModel.describe(error))" }
        }
    }

    private func completeManual() {
        guard let request, let url = URL(string: callback) else { status = "请输入完整回调 URL"; return }
        busy = true
        work = Task { @MainActor in
            defer { busy = false }
            do {
                let token = try await CloudOAuth.exchange(provider, credential: credential(), request: request, callback: url)
                try Task.checkCancellation(); try await save(token)
            } catch { status = "授权失败：\(AppModel.describe(error))" }
        }
    }

    private func save(_ token: OAuthToken) async throws {
        let c = provider.authStyle == .cookieSession ? CloudAppCredential(clientID: "cookie") : try credential()
        let id = existingID ?? UUID()
        let auth = CloudOAuth.session(provider, sourceID: id, credential: c, token: token, keychain: nil)
        let api = try CloudDrives.make(provider, auth: auth, token: token, credential: c)
        _ = try await api.accountName() // no config/token written until this succeeds
        try Task.checkCancellation()
        try await auth.token.save(source: id, keychain: keychain)
        if let existingID, let config = model.source(existingID) {
            try await model.backend.registry.update(config) // invalidate cached session
            await model.reloadSources()
        } else {
            let config = SourceConfiguration.cloud(provider, id: id, name: name.isEmpty ? nil : name)
            do {
                try await model.addSource(config, password: nil, token: nil, libraryMode: showInLibrary)
            } catch { try? keychain.delete(.oauthToken, for: id); throw error }
            if showInLibrary { model.cloudScanGuideSourceID = id }
            model.route = .source(id)
        }
        done()
    }

    private func stop() { work?.cancel(); work = nil; browser.cancel(); busy = false; qrPayload = nil }

    private func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8)
        guard let output = filter.outputImage,
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// Concise, visual 3-step guide for creating a personal Google Drive Desktop OAuth app.
private struct GoogleDriveSetupGuideView: View {
    private let steps: [(image: String, fallback: String)] = [
        ("gdrive_guide_1_api", "1. 顶部新建项目 → 搜索并「启用」Google Drive API。"),
        ("gdrive_guide_2_audience", "2. Google Auth Platform → 目标对象选「外部」，将自己的 Gmail 加为测试用户（无需发布）。"),
        ("gdrive_guide_3_client", "3. 客户端 → 创建「桌面应用」，复制 Client ID 与 Client Secret 填回此处（回调地址留空）。")
    ]

    var body: some View {
        DisclosureGroup("如何申请 Google Drive 凭据？（3 步图文）") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(steps, id: \.image) { step in
                    if let url = Bundle.main.url(forResource: step.image, withExtension: "png"),
                       let img = NSImage(contentsOf: url) {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: 440)
                    } else {
                        Text(step.fallback).font(.caption)
                    }
                }
                Text("授权若提示“Google 尚未验证此应用”，点左下角「高级 → 转至 FreeFuse（不安全）」即可；测试模式令牌每 7 天需重新授权一次。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 4)
        }
    }
}
