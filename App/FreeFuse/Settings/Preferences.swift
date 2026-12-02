import AppKit
import Foundation
import FreeFuseBackend
import FuseCore
import MediaLibrary
import Security

enum ResumeMode: String, Codable, CaseIterable { case ask, resume, restart
    var title: String { switch self { case .ask: "询问"; case .resume: "开"; case .restart: "关" } }
}
enum HUDMode: String, Codable, CaseIterable { case off, simple, full }
enum SubtitleAutoMode: String, Codable, CaseIterable { case off, forcedOnly, preferred
    var title: String { switch self { case .off: "关"; case .forcedOnly: "仅强制"; case .preferred: "开" } }
}
enum AppTheme: String, Codable, CaseIterable { case system, dark, light
    var title: String { switch self { case .system: "自动"; case .dark: "深色"; case .light: "浅色" } }
}
enum SkipMode: String, Codable, CaseIterable { case chapters, seconds
    var title: String { switch self { case .chapters: "章节"; case .seconds: "秒数" } }
}
enum LibrarySortOrder: String, Codable, CaseIterable { case title, dateAdded, releaseDate
    var title: String { switch self { case .title: "标题"; case .dateAdded: "添加日期"; case .releaseDate: "上映日期" } }
}
enum PicksMode: String, Codable, CaseIterable { case moviesAndShows, movies, shows, off
    var title: String { switch self { case .moviesAndShows: "电影与剧集"; case .movies: "仅电影"; case .shows: "仅剧集"; case .off: "关" } }
    var queryKind: DailyPicksKind {
        switch self {
        case .movies: .movies
        case .shows: .shows
        case .moviesAndShows, .off: .all
        }
    }
}
enum PosterSize: String, Codable, CaseIterable { case compact, regular, large
    var title: String { switch self { case .compact: "紧凑"; case .regular: "标准"; case .large: "宽大" } }
    var width: CGFloat { switch self { case .compact: 142; case .regular: 168; case .large: 202 } }
    var gridSpacing: CGFloat { switch self { case .compact: 20; case .regular: 24; case .large: 28 } }
}
enum PosterBadgeStyle: String, Codable, CaseIterable { case off, onHover, always
    var title: String { switch self { case .off: "关闭"; case .onHover: "仅悬停显示"; case .always: "始终显示" } }
}
enum DailyPicksStyle: String, Codable, CaseIterable { case landscape, poster
    var title: String { switch self { case .landscape: "剧照横卡"; case .poster: "竖版海报" } }
}
enum TranscodeQuality: String, Codable, CaseIterable { case original, automatic, q1080, q720, q480
    var title: String {
        switch self { case .original: "原始"; case .automatic: "自动"; case .q1080: "1080p 8 Mbps"; case .q720: "720p 4 Mbps"; case .q480: "480p 1.5 Mbps" }
    }
}
enum RatingScope: String, Codable, CaseIterable { case all, movies, shows
    var title: String { switch self { case .all: "电影与剧集"; case .movies: "仅电影"; case .shows: "仅剧集" } }
}
/// Infuse 跳过片头/片尾: 关 / 显示按钮 / 自动（延迟）/ 自动（立即）. "on" keeps old saved settings decoding.
enum AutoSkipMode: String, Codable, CaseIterable { case off, on, autoDelay, autoInstant
    var title: String { switch self { case .off: "关"; case .on: "显示按钮"; case .autoDelay: "自动（延迟）"; case .autoInstant: "自动（立即）" } }
}
enum ToggleAuto: String, Codable, CaseIterable { case on, off
    var title: String { self == .on ? "开" : "关" }
}
enum PlaylistLoopMode: String, Codable, CaseIterable {
    case off, single, all
    var title: String {
        switch self { case .off: "不循环"; case .single: "单曲循环"; case .all: "列表循环" }
    }
    var icon: String {
        switch self { case .off: "repeat"; case .single: "repeat.1"; case .all: "repeat" }
    }
}

enum HomeRow: String, Codable, CaseIterable, Identifiable {
    case continueWatching, watchlist, recentMovies, recentSeries, dailyPicks, unwatchedMovies, favorites, servers
    var id: String { rawValue }
    var title: String {
        switch self {
        case .continueWatching: "继续观看"
        case .recentMovies: "最近添加的电影"
        case .recentSeries: "最近更新的剧集"
        case .unwatchedMovies: "未观看的电影"
        case .dailyPicks: "每日精选"
        case .favorites: "收藏"
        case .watchlist: "稍后观看"
        case .servers: "媒体服务器"
        }
    }
}

/// All user settings (persisted as one JSON blob in UserDefaults). Secrets live in the Keychain.
/// Grouping mirrors Infuse 8 Settings: General / Library / Sync / Metadata / Collections / Playback / Audio / Language / Hot Keys / Parental.
struct Preferences: Codable, Equatable {
    // General
    var showFilenames = false
    var fileManagement = false
    var sortOrder: LibrarySortOrder = .title
    var showPosterTitles = true
    var posterSize: PosterSize = .regular
    var posterBadges: PosterBadgeStyle = .onHover
    var showPosterQuickPlay = true
    var showHomeHero = true
    var homeHeroAutoRotate = true
    var dailyPicksStyle: DailyPicksStyle = .landscape
    var theme: AppTheme = .system
    var downloadSubtitles = false
    var upNextList = true
    var watchedIndicators = true
    var picksOfTheDay: PicksMode = .moviesAndShows
    var picksExcludeWatched = true
    var hideSpoilers = false
    var autoSelectNext = true
    var homeRows: [HomeRow] = HomeRow.allCases
    var hiddenHomeRows: [HomeRow] = []
    var showLibrary = true
    // Metadata & artwork
    var metadataFetching = true
    var preferEmbeddedArtwork = false
    var preferLocalArtwork = false
    var preferLocalMetadata = false
    var showExternalRatings = true
    /// Which rating sources appear (Infuse 评分来源): tmdb/tvmaze (在线资料库), douban, imdb, rottentomatoes, metacritic, personal.
    var ratingSources: [String] = ["personal", "douban", "tmdb", "imdb", "rottentomatoes", "metacritic"]
    var ratingScope: RatingScope = .all
    // Collections & groups
    var groupMoviesIntoCollections = true
    var customCollections = true
    var smartGroups = true
    // Playback
    var sidebarDefaultExpanded = false
    var defaultShowSubtitles = true
    var defaultEnableSecondarySubtitle = false
    var defaultVideoGravity = VideoGravity.fit.rawValue
    var subtitleAuto: SubtitleAutoMode = .preferred
    var skipMode: SkipMode = .seconds
    var forwardSkip: Double = 10
    var backwardSkip: Double = 10
    var continuousPlay = true
    var resumeMode: ResumeMode = .resume
    var streamingCache = "automatic"
    var defaultSpeed: Double = 1
    var holdPlaybackSpeed: Int = 2
    var autoCropVideo = false
    var matchDisplayRefreshRate = false
    var compensateWirelessAudioLatency = false
    var toneMapping = "appleEDR"
    var dynamicPeakDetection = true
    var autoReferenceWhite = true
    var hdrDisplayAdaptation = HDRDisplayAdaptation.balanced.rawValue
    var hdrBrightnessEV: Double = 0
    var hdrShadowLift: Double = 0
    var hdrDarkAdaptationDefaultMigrated = true
    var dithering = true
    var upscale = UpscaleMode.auto.rawValue
    var ambient = AmbientMode.off.rawValue
    var deinterlace = DeinterlaceMode.bwdif.rawValue
    var animeMode = AnimeEnhancementMode.off.rawValue
    var denoiseLevel = DenoiseLevel.off.rawValue
    var stereo3DMode = Stereo3DMode.automatic.rawValue
    var deband = false
    var debandStrength: Double = 0.5
    var sharpenCAS = false
    var casStrength: Double = 0.4
    var customShaderPath: String?
    var colorLUT: CubeLUTSelection?
    var colorLUTAmount: Double = 1
    var sdrDisplayProfile: SDRDisplayProfileSelection?
    var blankOtherDisplays = false
    var showFullScreenStatus = true
    var exitFullScreenOnEnd = true
    var dolbyVision = true
    var dolbyVisionFEL = true
    var dolbyVisionTrims = true
    var hdrEnabled = true
    var discInteractiveMenus = true
    var hardwareDecoding = true
    var transcoding: TranscodeQuality = .original
    var skipIntros: AutoSkipMode = .on
    var skipCredits: AutoSkipMode = .on
    var hud: HUDMode = .off
    var snapshotIncludeSubtitles = true
    var snapshotCopyToClipboard = false
    // Audio
    var volumeBoost: Double = 1          // 1…3 (Infuse: 最大 300%)
    var downmixVolume = "original"
    var lfeInDownmix = false
    var loudnessNormalize = false
    var replayGainMode = ReplayGainMode.off.rawValue
    var nightMode = false
    var preserveAudioPitch = true
    var hifiAutoSampleRate = true
    var hifiExclusiveMode = false
    var audioOutputDeviceUID: String? = nil
    var videoHifiAutoSampleRate = false
    var videoHifiExclusiveMode = false
    var audioEqualizer = AudioEqualizer()
    var centerBoostDB: Double = 0
    var dolbyAtmos = true
    var audioPassthrough = true
    var hdmiTrueHDPassthrough = false
    var audioOutputMode = AudioOutputMode.automatic.rawValue
    var spatialAudioMode = SpatialAudioMode.automatic.rawValue
    var headphoneSurround = HeadphoneSurroundMode.off.rawValue
    var channelMixMode = AudioChannelMixMode.normal.rawValue
    var volume: Double = 1
    // Language
    var preferredAudioLanguages = ["zh", "chi", "zho", "cmn", "en", "eng"]
    var preferredSubtitleLanguages = ["zh", "chi", "zho", "chs", "sc", "cht", "en", "eng"]
    var metadataLanguage = "zh-CN"
    var artworkLanguage = "auto"
    // Subtitles & danmaku appearance
    var subtitleStyle = SubtitleStyle()
    var secondarySubtitleAtBottom = false
    var secondarySubtitleTopDefaultMigrated = true
    var secondarySubtitleSpacing: Double = 9
    var closedCaptionSelection = ClosedCaptionSelection.off
    var danmakuSettings = DanmakuSettings()
    // Hot keys: action -> combo
    var hotkeys: [String: KeyCombo] = HotkeyAction.defaults
    // Storage, Cache & Downloads
    var l1CacheQuotaMB: Int = 1024
    var l2CacheQuotaMB: Int = 512
    var preferOfflinePlayback = false
    var downloadMaxConcurrent: Int = 2
    var downloadSpeedLimitMBps: Double = 0
    var downloadDirectoryPath: String? = nil
    var smartDownloadsEnabled = false
    var smartDownloadsNextEpisodes: Int = 3
    var smartDownloadsDeleteWatched = false
    // Parental controls
    var parentalEnabled = false
    var lockSettings = true
    var lockAddFiles = true
    var maxContentRating = "NC-17"

    static let key = "FreeFusePreferences.v2"

    func showsRatings(series: Bool) -> Bool {
        showExternalRatings && (ratingScope == .all || (ratingScope == .shows) == series)
    }
    /// Online-database scores (TMDB / TVmaze / server community rating) share one switch.
    func allowsRating(_ source: String) -> Bool {
        let key = ["tvmaze", "评分"].contains(source) ? "tmdb" : source
        return ratingSources.contains(key)
    }
    var metadataSettings: MetadataSettings {
        MetadataSettings(onlineMetadata: metadataFetching, language: metadataLanguage, artworkLanguage: artworkLanguage,
                         preferLocalMetadata: preferLocalMetadata, preferLocalArtwork: preferLocalArtwork)
    }
    /// Overlays the saved JSON on top of the defaults, so new settings added later keep their default values.
    static func load() -> Preferences { ProfilePreferences.load() }
    func save() { ProfilePreferences.save(self) }

    var toneMappingValue: ToneMapping {
        ["appleEDR": .appleEDR, "clip": .clip, "bt2390": .bt2390, "hable": .hable, "reinhard": .reinhard, "spline": .spline][toneMapping] ?? .appleEDR
    }
    var hdrDisplayAdaptationValue: HDRDisplayAdaptation {
        HDRDisplayAdaptation(rawValue: hdrDisplayAdaptation) ?? .balanced
    }
    var renderSettings: RenderSettings {
        var r = RenderSettings()
        r.toneMapping = toneMappingValue
        r.dynamicPeakDetection = dynamicPeakDetection
        r.autoReferenceWhite = autoReferenceWhite
        r.hdrDisplayAdaptation = hdrDisplayAdaptationValue
        r.hdrBrightnessEV = Float(hdrBrightnessEV.isFinite ? min(1.5, max(-1.0, hdrBrightnessEV)) : 0)
        r.hdrShadowLift = Float(hdrShadowLift.isFinite ? min(1.0, max(0.0, hdrShadowLift)) : 0)
        r.dithering = dithering
        r.hdrEnabled = hdrEnabled
        r.dolbyVisionEnabled = dolbyVision
        r.dolbyVisionFEL = dolbyVisionFEL
        r.dolbyVisionTrims = dolbyVisionTrims
        r.stereo3DMode = Stereo3DMode(rawValue: stereo3DMode) ?? .automatic
        return r
    }
    var postProcessSettings: PostProcessSettings {
        PostProcessSettings(
            denoiseLevel: DenoiseLevel(rawValue: denoiseLevel) ?? .off,
            animeMode: AnimeEnhancementMode(rawValue: animeMode) ?? .off,
            deband: deband,
            debandStrength: Float(debandStrength),
            sharpenCAS: sharpenCAS,
            casStrength: Float(casStrength),
            customShaderPath: customShaderPath,
            colorLUT: colorLUT,
            colorLUTAmount: Float(colorLUTAmount.isFinite ? min(1, max(0, colorLUTAmount)) : 1)
        )
    }
    /// Rows added in later versions are appended after the user's saved order.
    var visibleHomeRows: [HomeRow] {
        (homeRows + HomeRow.allCases.filter { !homeRows.contains($0) }).filter { !hiddenHomeRows.contains($0) }
    }
}

extension AudioOutputMode {
    var title: String {
        switch self { case .automatic: "自动"; case .stereoPCM: "立体声 PCM（兼容）"; case .multichannelPCM: "多声道 PCM" }
    }
}

/// Minimal Keychain wrapper for app secrets (parental passcode, OpenSubtitles key).
enum Secrets {
    static let service = "dev.freefuse.app"
    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ account: String, _ value: String?) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        SecItemDelete(q as CFDictionary)
        guard let value, !value.isEmpty else { return }
        var add = q; add[kSecValueData as String] = Data(value.utf8)
        SecItemAdd(add as CFDictionary, nil)
    }
}

// MARK: - Hotkeys

struct KeyCombo: Codable, Equatable, Hashable {
    var keyCode: UInt16
    var modifiers: UInt   // NSEvent.ModifierFlags raw (device-independent subset)

    static let relevant: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) {
        self.keyCode = keyCode; self.modifiers = modifiers.intersection(Self.relevant).rawValue
    }
    init(event: NSEvent) { self.init(keyCode: event.keyCode, modifiers: event.modifierFlags) }

    func matches(_ event: NSEvent) -> Bool {
        event.keyCode == keyCode && event.modifierFlags.intersection(Self.relevant).rawValue == modifiers
    }

    var display: String {
        let m = NSEvent.ModifierFlags(rawValue: modifiers)
        var s = ""
        if m.contains(.control) { s += "⌃" }
        if m.contains(.option) { s += "⌥" }
        if m.contains(.shift) { s += "⇧" }
        if m.contains(.command) { s += "⌘" }
        return s + Self.keyName(keyCode)
    }

    static func keyName(_ code: UInt16) -> String {
        switch code {
        case 49: return "Space"; case 123: return "←"; case 124: return "→"; case 125: return "↓"; case 126: return "↑"
        case 53: return "Esc"; case 36: return "↩"; case 76: return "⌤"; case 51: return "⌫"; case 33: return "["; case 30: return "]"; case 48: return "⇥"
        case 42: return "\\"; case 43: return ","; case 47: return "."; case 44: return "/"
        default:
            let map: [UInt16: String] = [0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q",
                                         13: "W", 14: "E", 15: "R", 16: "Y", 17: "T", 31: "O", 32: "U", 34: "I", 35: "P", 37: "L",
                                         38: "J", 40: "K", 45: "N", 46: "M",
                                         18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
                                         27: "-", 24: "="]
            return map[code] ?? "#\(code)"
        }
    }
}

enum HotkeyAction: String, CaseIterable, Identifiable {
    case playPause, stop, skipBack, skipForward, stepBackward, stepForward, prevChapter, nextChapter, prevItem, nextItem, advancedOptions,
         toggleABLoop, addBookmark,
         fullscreen, pip, floatOnTop, windowHalf, windowNormal, windowDouble, windowFitScreen, rotateVideo, snapshot,
         speedUp, speedDown, speedNormal,
         volumeUp, volumeDown, mute, cycleAudio, cycleSubtitle, toggleSubtitles, toggleDanmaku, hud, exitFullscreen
    var id: String { rawValue }
    var group: String {
        switch self {
        case .playPause, .stop, .skipBack, .skipForward, .stepBackward, .stepForward, .prevChapter, .nextChapter, .prevItem, .nextItem, .advancedOptions, .toggleABLoop, .addBookmark: "播放"
        case .fullscreen, .pip, .floatOnTop, .windowHalf, .windowNormal, .windowDouble, .windowFitScreen, .rotateVideo, .snapshot, .speedUp, .speedDown, .speedNormal, .hud, .exitFullscreen: "视频"
        case .volumeUp, .volumeDown, .mute, .cycleAudio: "音频"
        case .cycleSubtitle, .toggleSubtitles, .toggleDanmaku: "字幕"
        }
    }
    var title: String {
        switch self {
        case .playPause: "播放 / 暂停"; case .stop: "停止"; case .skipBack: "后退"; case .skipForward: "快进"
        case .stepBackward: "上一帧"; case .stepForward: "下一帧"
        case .prevChapter: "上一章"; case .nextChapter: "下一章"; case .prevItem: "上一个视频"; case .nextItem: "下一个视频"
        case .advancedOptions: "高级选项"; case .toggleABLoop: "A-B 循环"; case .addBookmark: "添加书签"
        case .volumeUp: "音量 +"; case .volumeDown: "音量 −"; case .mute: "静音"; case .fullscreen: "切换全屏"
        case .windowHalf: "半倍大小 (50%)"; case .windowNormal: "原始大小 (100%)"; case .windowDouble: "双倍大小 (200%)"; case .windowFitScreen: "适应屏幕"
        case .rotateVideo: "顺时针旋转 90°"; case .snapshot: "截取画面"
        case .cycleAudio: "切换音轨"; case .cycleSubtitle: "切换字幕轨"; case .toggleSubtitles: "显示 / 隐藏字幕"; case .toggleDanmaku: "显示 / 隐藏弹幕"
        case .pip: "画中画"; case .floatOnTop: "窗口置顶"; case .hud: "播放统计"
        case .speedDown: "减速"; case .speedUp: "加速"; case .speedNormal: "正常速度"; case .exitFullscreen: "退出全屏"
        }
    }
    static var defaults: [String: KeyCombo] {
        [
            playPause.rawValue: KeyCombo(keyCode: 49), stop.rawValue: KeyCombo(keyCode: 47, modifiers: .command),
            skipBack.rawValue: KeyCombo(keyCode: 123), skipForward.rawValue: KeyCombo(keyCode: 124),
            stepBackward.rawValue: KeyCombo(keyCode: 43), stepForward.rawValue: KeyCombo(keyCode: 47),
            prevChapter.rawValue: KeyCombo(keyCode: 123, modifiers: .command), nextChapter.rawValue: KeyCombo(keyCode: 124, modifiers: .command),
            prevItem.rawValue: KeyCombo(keyCode: 123, modifiers: .shift), nextItem.rawValue: KeyCombo(keyCode: 124, modifiers: .shift),
            advancedOptions.rawValue: KeyCombo(keyCode: 1, modifiers: .command),
            toggleABLoop.rawValue: KeyCombo(keyCode: 37, modifiers: .shift),
            addBookmark.rawValue: KeyCombo(keyCode: 11, modifiers: .command),
            volumeUp.rawValue: KeyCombo(keyCode: 126), volumeDown.rawValue: KeyCombo(keyCode: 125), mute.rawValue: KeyCombo(keyCode: 46),
            fullscreen.rawValue: KeyCombo(keyCode: 3, modifiers: [.control, .command]),
            windowHalf.rawValue: KeyCombo(keyCode: 29, modifiers: .command),
            windowNormal.rawValue: KeyCombo(keyCode: 18, modifiers: .command),
            windowDouble.rawValue: KeyCombo(keyCode: 19, modifiers: .command),
            windowFitScreen.rawValue: KeyCombo(keyCode: 20, modifiers: .command),
            rotateVideo.rawValue: KeyCombo(keyCode: 15, modifiers: .command),
            snapshot.rawValue: KeyCombo(keyCode: 1, modifiers: [.command, .shift]),
            cycleAudio.rawValue: KeyCombo(keyCode: 0, modifiers: [.control, .command]),
            cycleSubtitle.rawValue: KeyCombo(keyCode: 1, modifiers: [.control, .command]),
            toggleSubtitles.rawValue: KeyCombo(keyCode: 4, modifiers: [.control, .command]),
            toggleDanmaku.rawValue: KeyCombo(keyCode: 2, modifiers: .shift),
            pip.rawValue: KeyCombo(keyCode: 35, modifiers: [.control, .command]),
            floatOnTop.rawValue: KeyCombo(keyCode: 17, modifiers: [.control, .command]),
            hud.rawValue: KeyCombo(keyCode: 34, modifiers: [.control, .command]),
            speedDown.rawValue: KeyCombo(keyCode: 33, modifiers: .shift), speedUp.rawValue: KeyCombo(keyCode: 30, modifiers: .shift),
            speedNormal.rawValue: KeyCombo(keyCode: 29, modifiers: .shift),
            exitFullscreen.rawValue: KeyCombo(keyCode: 53),
        ]
    }
}
