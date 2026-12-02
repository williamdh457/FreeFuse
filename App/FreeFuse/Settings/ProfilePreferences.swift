import Foundation
import MediaLibrary

/// Uses the catalog selection when the library opens and caches only its ID for Finder playback.
enum ProfilePreferences {
    private static let selectionKey = "FreeFuse.activeProfileID"
    private static let globalKeys: Set<String> = [
        "fileManagement", "theme", "showLibrary", "metadataFetching", "preferEmbeddedArtwork",
        "preferLocalArtwork", "preferLocalMetadata", "groupMoviesIntoCollections", "customCollections",
        "smartGroups", "streamingCache", "metadataLanguage", "artworkLanguage", "hotkeys", "parentalEnabled",
        "lockSettings", "lockAddFiles", "maxContentRating",
        "l1CacheQuotaMB", "l2CacheQuotaMB", "preferOfflinePlayback", "downloadMaxConcurrent",
        "downloadSpeedLimitMBps", "downloadDirectoryPath", "smartDownloadsEnabled",
        "smartDownloadsNextEpisodes", "smartDownloadsDeleteWatched"
    ]

    static var currentID: Int64 { (UserDefaults.standard.object(forKey: selectionKey) as? NSNumber)?.int64Value ?? LibraryProfile.defaultID }

    static func select(_ id: Int64) {
        UserDefaults.standard.set(id, forKey: selectionKey)
    }

    static func load(_ id: Int64 = currentID) -> Preferences {
        guard let standard = encode(Preferences()) else { return Preferences() }
        let old = object(forKey: Preferences.key)
        let saved = id == LibraryProfile.defaultID ? old : old.filter { globalKeys.contains($0.key) }
            .merging(object(forKey: key(id))) { _, personal in personal }
        var merged = standard.merging(saved) { _, saved in saved }
        var needsPersist = false
        // One-time migration: existing installs previously stored secondarySubtitleAtBottom = true by default.
        // Move them once to the new IINA-style default (primary bottom, secondary top); subsequent user choices persist.
        if !saved.isEmpty && saved["secondarySubtitleTopDefaultMigrated"] == nil {
            merged["secondarySubtitleAtBottom"] = false
            merged["secondarySubtitleTopDefaultMigrated"] = true
            needsPersist = true
        }
        // One-time migration: existing installs previously defaulted to static bt2390 with peak detection off,
        // which crushed dark HDR scenes on SDR / low-headroom laptops. Upgrade untouched legacy defaults once to Apple native EDR + peak detection,
        // preserve explicit custom tone-mapping choices, and immediately persist the migration marker.
        if !saved.isEmpty && saved["hdrDarkAdaptationDefaultMigrated"] == nil {
            if (saved["toneMapping"] as? String) == "bt2390" && (saved["dynamicPeakDetection"] as? Bool) == false {
                merged["toneMapping"] = "appleEDR"
                merged["dynamicPeakDetection"] = true
            }
            merged["hdrDarkAdaptationDefaultMigrated"] = true
            needsPersist = true
        }
        // Normalize unknown tone-mapping strings at load boundary so Picker and renderer stay aligned.
        let validToneMappings: Set<String> = ["appleEDR", "spline", "bt2390", "hable", "reinhard", "clip"]
        if let rawTM = merged["toneMapping"] as? String, !validToneMappings.contains(rawTM) {
            merged["toneMapping"] = "appleEDR"
            needsPersist = true
        }
        guard let data = try? JSONSerialization.data(withJSONObject: merged),
              let prefs = try? JSONDecoder().decode(Preferences.self, from: data) else { return Preferences() }
        if needsPersist {
            save(prefs, id: id)
        }
        return prefs
    }

    static func save(_ prefs: Preferences, id: Int64 = currentID) {
        guard let encoded = encode(prefs) else { return }
        if id == LibraryProfile.defaultID { write(encoded, key: Preferences.key); return }
        write(encoded.filter { !globalKeys.contains($0.key) }, key: key(id))
        let oldPersonal = object(forKey: Preferences.key).filter { !globalKeys.contains($0.key) }
        write(oldPersonal.merging(encoded.filter { globalKeys.contains($0.key) }) { _, current in current }, key: Preferences.key)
    }

    static func remove(_ id: Int64) {
        guard id != LibraryProfile.defaultID else { return }
        UserDefaults.standard.removeObject(forKey: key(id))
    }

    private static func key(_ id: Int64) -> String { "\(Preferences.key).profile.\(id)" }

    private static func encode(_ prefs: Preferences) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(prefs) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func object(forKey key: String) -> [String: Any] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func write(_ value: [String: Any], key: String) {
        if let data = try? JSONSerialization.data(withJSONObject: value) { UserDefaults.standard.set(data, forKey: key) }
    }
}
