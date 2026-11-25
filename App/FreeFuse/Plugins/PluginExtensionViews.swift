import CryptoKit
import Foundation
import FreeFuseBackend
import FuseCore
import MediaSources
import SwiftUI

extension PluginExtensionHandle {
    private static let keychain = KeychainStore(service: "dev.freefuse.plugin-panel")

    private func panelKey(_ field: PluginExtensionDescriptor.Field) -> String {
        "FreeFusePluginPanel.\(runtime.manifest.id).\(descriptor.id).\(field.key)"
    }

    private func secretID(_ field: PluginExtensionDescriptor.Field) -> UUID {
        let digest = Array(SHA256.hash(data: Data((panelKey(field) + "." + runtime.approvalFingerprint).utf8)))
        return UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                           digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]))
    }

    @MainActor func isSecret(_ field: PluginExtensionDescriptor.Field) -> Bool {
        field.type == .secret || PluginManager.isSecretPreference(field.key)
    }

    @MainActor func panelValue(_ field: PluginExtensionDescriptor.Field) -> String? {
        if isSecret(field) { return try? Self.keychain.string(.password, for: secretID(field)) }
        return UserDefaults.standard.string(forKey: panelKey(field))
    }

    @MainActor func savePanelValue(_ value: String, field: PluginExtensionDescriptor.Field) async throws {
        guard !runtime.isTornDown, value.utf8.count <= 4_096, let wire = wireValue(value, field: field) else {
            throw PluginExtensionFailure.invalidResult
        }
        if isSecret(field) {
            if value.isEmpty { try Self.keychain.delete(.password, for: secretID(field)) }
            else { try Self.keychain.setString(value, .password, for: secretID(field)) }
        } else {
            UserDefaults.standard.set(value, forKey: panelKey(field))
        }
        _ = await call("update", ["key": .string(field.key), "value": wire])
    }

    @MainActor func applySavedPanelValues() async {
        guard descriptor.operations.contains("update") else { return }
        for field in descriptor.fields {
            if let saved = panelValue(field), let value = wireValue(saved, field: field) {
                _ = await call("update", ["key": .string(field.key), "value": value])
            }
        }
    }

    @MainActor private func wireValue(_ value: String, field: PluginExtensionDescriptor.Field) -> PluginIPCValue? {
        if isSecret(field) { return .string(value) }
        switch field.type {
        case .string, .secret: return .string(value)
        case .boolean: return .bool(value == "true")
        case .number: return Double(value).flatMap { $0.isFinite ? .double($0) : nil }
        }
    }

    func stageText(_ text: String, suffix: String) throws -> URL {
        guard !runtime.isTornDown, !text.isEmpty, text.utf8.count <= PluginRPCRequest.maxBytes,
              !text.contains("\u{0}"), ["srt", "ass", "ssa", "vtt", "xml"].contains(suffix) else {
            throw PluginExtensionFailure.invalidResult
        }
        if suffix == "xml", text.range(of: "<!DOCTYPE", options: .caseInsensitive) != nil { throw PluginExtensionFailure.invalidResult }
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/plugin-text", isDirectory: true)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let data = Data(text.utf8)
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = cache.appendingPathComponent(name).appendingPathExtension(suffix)
        try data.write(to: file, options: .atomic)
        return file
    }
}

struct PluginPanelFields: View {
    let plugin: PluginExtensionHandle
    @State private var values: [String: String] = [:]
    @State private var error: String?

    var body: some View {
        ForEach(plugin.descriptor.fields) { field in
            let value = Binding(get: { values[field.key] ?? "" }, set: { values[field.key] = $0 })
            HStack {
                if plugin.isSecret(field) {
                    SecureField(field.label, text: value, prompt: Text(values[field.key] == nil ? "在此设置凭据" : "输入新凭据"))
                } else if field.type == .boolean {
                    Toggle(field.label, isOn: Binding(get: { value.wrappedValue == "true" }, set: { value.wrappedValue = String($0) }))
                } else {
                    TextField(field.label, text: value)
                }
                Button("保存") { save(field, value: value.wrappedValue) }
                if plugin.isSecret(field) { Button("清除", role: .destructive) { save(field, value: "") } }
            }
        }
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private func save(_ field: PluginExtensionDescriptor.Field, value: String) {
        Task {
            do {
                try await plugin.savePanelValue(value, field: field)
                if plugin.isSecret(field) { values[field.key] = nil }
                error = nil
            } catch { self.error = AppModel.describe(error) }
        }
    }

    init(plugin: PluginExtensionHandle) {
        self.plugin = plugin
        _values = State(initialValue: Dictionary(uniqueKeysWithValues: plugin.descriptor.fields.compactMap { field in
            guard !plugin.isSecret(field), let value = plugin.panelValue(field) else { return nil }
            return (field.key, value)
        }))
    }
}

struct PluginSourceBrowser: View {
    let source: PluginExtensionHandle
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [PluginExtensionHandle.Entry] = []
    @State private var items: [PluginExtensionHandle.Entry] = []
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("上一级") { _ = folders.popLast() }.disabled(folders.isEmpty)
                Text(folders.last?.name ?? source.title).font(.headline)
                Spacer()
                Button("完成") { dismiss() }
            }
            if loading { ProgressView().controlSize(.small) }
            if let error { Text(error).foregroundStyle(.red) }
            List(items) { entry in
                Button {
                    if entry.isDirectory, folders.count < 64, !folders.contains(where: { $0.id == entry.id }) { folders.append(entry) }
                    else if !entry.isDirectory { model.playPluginEntry(entry, source: source); dismiss() }
                } label: { Label(entry.name, systemImage: entry.isDirectory ? "folder" : "play.rectangle") }
                .disabled(!entry.isDirectory && !source.descriptor.operations.contains("read"))
            }
        }
        .padding(16)
        .frame(width: 480, height: 440)
        .task(id: folders.last?.id) {
            loading = true; error = nil; items = []
            defer { if !Task.isCancelled { loading = false } }
            do {
                let next = try await source.list(parent: folders.last?.id)
                if !Task.isCancelled { items = next }
            } catch { if !Task.isCancelled { self.error = AppModel.describe(error) } }
        }
    }
}

struct PluginPlaybackExtensions: View {
    struct Subtitle: Decodable, Identifiable {
        let id: String
        let title: String
        let format: String
    }

    let plugin: PluginExtensionHandle
    @EnvironmentObject private var player: PlayerController
    @State private var subtitles: [Subtitle] = []
    @State private var status: String?
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if plugin.descriptor.kind == .subtitle {
                Button("搜索字幕") {
                    perform { query, epoch in
                        let items = try await plugin.decode([Subtitle].self, operation: "search", params: plugin.subtitleQuery(query))
                        guard player.playbackEpoch == epoch else { return }
                        var seen = Set<String>()
                        subtitles = items.prefix(50).filter { !$0.title.isEmpty && $0.title.count <= 160
                            && !$0.id.isEmpty && $0.id.utf8.count <= 256 && seen.insert($0.id).inserted
                            && ["srt", "ass", "ssa", "vtt"].contains($0.format.lowercased()) }
                        if subtitles.isEmpty { status = "没有匹配字幕" }
                    }
                }
                ForEach(subtitles) { subtitle in
                    Button(subtitle.title) {
                        perform { _, epoch in
                            let text = try await plugin.decode(String.self, operation: "download", params: ["id": .string(subtitle.id)])
                            guard player.playbackEpoch == epoch else { return }
                            let file = try plugin.stageText(text, suffix: subtitle.format.lowercased())
                            player.loadExternalSubtitle(url: file)
                        }
                    }
                }
            } else if plugin.descriptor.kind == .danmaku {
                Button("载入弹幕") {
                    perform { query, epoch in
                        let text = try await plugin.decode(String.self, operation: "fetch", params: plugin.subtitleQuery(query))
                        guard player.playbackEpoch == epoch else { return }
                        player.loadDanmaku(url: try plugin.stageText(text, suffix: "xml"))
                    }
                }
            } else if plugin.descriptor.kind == .panel {
                PluginPanelFields(plugin: plugin)
            }
            if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
        .disabled(busy)
    }

    private func perform(_ operation: @escaping @MainActor (SubtitleSearchQuery, UUID) async throws -> Void) {
        guard !busy else { return }
        busy = true; status = nil
        let epoch = player.playbackEpoch
        Task {
            defer { busy = false }
            guard let query = await player.subtitleQuery(), player.playbackEpoch == epoch else { return }
            do { try await operation(query, epoch) }
            catch { if player.playbackEpoch == epoch { status = AppModel.describe(error) } }
        }
    }
}
