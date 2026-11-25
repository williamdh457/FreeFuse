import AppIntents
import CoreSpotlight
import Foundation
import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI
import UniformTypeIdentifiers

/// Publishes only records already visible in FreeFuse's library.
@MainActor
final class LibrarySpotlightIndex {
    private static let domain = "com.freefuse.library"
    private let index = CSSearchableIndex.default()
    private var published: [String: LibrarySpotlightRecord]?

    func update(store: LibraryStore, enabled: Bool) async throws {
        guard CSSearchableIndex.isIndexingAvailable() else { return }
        if !enabled {
            try await index.deleteSearchableItems(withDomainIdentifiers: [Self.domain])
            published = nil
            return
        }
        async let movies = store.movies()
        async let shows = store.allSeries()
        let (movieItems, showItems) = try await (movies, shows)
        try Task.checkCancellation()
        var entries: [String: LibrarySpotlightRecord] = [:]
        for item in movieItems where item.id > 0 {
            let movie = item.movie
            entries["movie.\(item.id)"] = LibrarySpotlightRecord(title: movie.title, overview: movie.overview, year: movie.year)
        }
        for item in showItems where item.id > 0 {
            let show = item.series
            entries["series.\(item.id)"] = LibrarySpotlightRecord(title: show.title, overview: show.overview, year: show.year)
        }
        let delta = LibrarySpotlightDelta(previous: published, next: entries, enabled: enabled)
        if delta.reset {
            try await index.deleteSearchableItems(withDomainIdentifiers: [Self.domain])
            published = [:]
        }
        for batch in delta.upserts.chunks(of: 200) {
            try Task.checkCancellation()
            let items = batch.compactMap { id -> CSSearchableItem? in
                guard let entry = entries[id] else { return nil }
                let attrs = CSSearchableItemAttributeSet(contentType: .movie)
                attrs.title = entry.title
                attrs.contentDescription = entry.overview
                if let year = entry.year { attrs.keywords = [String(year)] }
                let item = CSSearchableItem(uniqueIdentifier: id, domainIdentifier: Self.domain, attributeSet: attrs)
                item.expirationDate = .distantFuture
                return item
            }
            try await index.indexSearchableItems(items)
            for id in batch { published?[id] = entries[id] }
        }
        for batch in delta.deletions.chunks(of: 200) {
            try Task.checkCancellation()
            try await index.deleteSearchableItems(withIdentifiers: Array(batch))
            for id in batch { published?[id] = nil }
        }
        published = entries
    }

    static func reference(for identifier: String) -> MediaItemRef? {
        LibrarySpotlightRecord.reference(for: identifier)
    }
}

private extension Array {
    func chunks(of size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
    }
}

struct SearchFreeFuseLibraryIntent: AppIntent {
    static let title: LocalizedStringResource = "搜索 FreeFuse 资料库"
    static let description = IntentDescription("打开 FreeFuse 并搜索资料库里的电影和剧集。")
    static let openAppWhenRun = true

    @Parameter(title: "片名")
    var titleQuery: String

    @MainActor
    func perform() async throws -> some IntentResult {
        let app = AppModel.shared
        MainWindow.show()
        if let query = FreeFuseLink.searchQuery(titleQuery) { app.handleLink(.search(query)) }
        return .result()
    }
}

struct FreeFuseShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SearchFreeFuseLibraryIntent(),
            phrases: ["在\(.applicationName)中搜索"],
            shortTitle: "搜索资料库",
            systemImageName: "magnifyingglass"
        )
    }
}


@MainActor
enum PlaybackWebhookSettings {
    private static let keychain = KeychainStore(service: "com.freefuse.webhooks")
    private static let slot = UUID(uuidString: "BEEE2AA0-3ECC-49EA-BB08-DC2CF252FdF1")!

    static func storedEndpoint() throws -> String? {
        try keychain.string(.webhookEndpoint, for: slot)
    }

    static func save(_ value: String) throws -> URL? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            try keychain.delete(.webhookEndpoint, for: slot)
            return nil
        }
        guard let url = URL(string: text), WebhookDispatcher.isValidEndpoint(url) else {
            throw MediaSourceError.invalidConfiguration("Webhook 需要 HTTPS 地址，或本机回环 HTTP 地址。")
        }
        try keychain.setString(url.absoluteString, .webhookEndpoint, for: slot)
        return url
    }
}

struct PlaybackWebhookSettingsView: View {
    @EnvironmentObject var model: AppModel
    @State private var address = ""
    @State private var result: String?

    var body: some View {
        Section("播放 Webhook") {
            SecureField("Webhook 地址", text: $address)
            Text("保存后向该地址发送播放开始、暂停、恢复和停止事件，包括片名与播放进度。清空地址并保存可停用。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Button("保存地址") {
                    do {
                        let endpoint = try PlaybackWebhookSettings.save(address)
                        Task { await model.backend.configureWebhook(endpoint) }
                        result = endpoint == nil ? "已停用" : "已保存"
                    } catch {
                        result = AppModel.describe(error)
                    }
                }
                if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
            }
        }
        .onAppear { address = (try? PlaybackWebhookSettings.storedEndpoint()) ?? "" }
    }
}
