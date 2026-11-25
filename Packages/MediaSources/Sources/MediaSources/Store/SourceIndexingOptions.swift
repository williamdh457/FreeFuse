import Foundation

public struct SourceIndexingOptions: Codable, Hashable, Sendable {
    public var libraryMode: Bool
    public var selectedLibraryIDs: [String]?
    public var autoScan: Bool
    public var preCacheDetails: Bool
    public var excludedPaths: [String]
    public var preCacheArtwork: Bool
    /// Shares: Infuse "Show in Library". Media servers: "在全部中显示" — Direct Mode servers still sync
    /// titles/versions/posters (never video) so they merge into the aggregated library; false keeps them browse-only.
    public var showInLibrary: Bool
    /// 防风控免探测：跳过扫描期 `Demuxer` 探测、起播前 `prepareDetails` 探测及扫描封面抽帧。
    public var skipRemoteProbe: Bool
    /// 外接/机械硬盘护盘：nil = 自动（外接/机械盘开启，内置 SSD 关闭）；true = 强制开启；false = 强制关闭。
    public var diskProtection: Bool?
    /// 护盘开启时是否允许 30 分钟后台自动扫盘（nil/false = 跳过后台自动扫盘，仅手动扫盘）。
    public var backgroundScanOnProtectedDisk: Bool?
    /// 护盘开启时是否跳过扫盘后中段视频抽帧（nil/true = 跳过视频抽帧，仅用本地 poster.jpg 或网络海报）。
    public var skipFrameExtractionOnProtectedDisk: Bool?
    /// 记录 `preCacheDetails` 是否由调用方/用户显式指定（区分默认值与用户主动开关）。
    public var preCacheDetailsExplicit: Bool?
    /// 持久化上次在挂载状态下识别到的磁盘画像（`DiskProfile.rawValue`），防止拔盘后沿父路径探测误判。
    public var detectedDiskProfileRaw: String?

    public init(libraryMode: Bool = false, selectedLibraryIDs: [String]? = nil, autoScan: Bool = true,
                preCacheDetails: Bool? = nil, preCacheArtwork: Bool = true, excludedPaths: [String] = [],
                showInLibrary: Bool = true, skipRemoteProbe: Bool = false,
                diskProtection: Bool? = nil,
                backgroundScanOnProtectedDisk: Bool? = nil,
                skipFrameExtractionOnProtectedDisk: Bool? = nil,
                detectedDiskProfileRaw: String? = nil) {
        self.showInLibrary = showInLibrary
        self.libraryMode = libraryMode; self.selectedLibraryIDs = selectedLibraryIDs; self.autoScan = autoScan
        self.preCacheDetails = preCacheDetails ?? (diskProtection == true ? false : true)
        self.preCacheDetailsExplicit = preCacheDetails != nil ? true : nil
        self.preCacheArtwork = preCacheArtwork; self.excludedPaths = excludedPaths
        self.skipRemoteProbe = skipRemoteProbe
        self.diskProtection = diskProtection
        self.backgroundScanOnProtectedDisk = backgroundScanOnProtectedDisk
        self.skipFrameExtractionOnProtectedDisk = skipFrameExtractionOnProtectedDisk
        self.detectedDiskProfileRaw = detectedDiskProfileRaw
    }

    private enum CodingKeys: String, CodingKey {
        case libraryMode, selectedLibraryIDs, autoScan, preCacheDetails, preCacheArtwork, excludedPaths, showInLibrary, skipRemoteProbe
        case diskProtection, backgroundScanOnProtectedDisk, skipFrameExtractionOnProtectedDisk, preCacheDetailsExplicit
        case detectedDiskProfileRaw
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        libraryMode = try c.decodeIfPresent(Bool.self, forKey: .libraryMode) ?? false
        selectedLibraryIDs = try c.decodeIfPresent([String].self, forKey: .selectedLibraryIDs)
        autoScan = try c.decodeIfPresent(Bool.self, forKey: .autoScan) ?? true
        preCacheDetails = try c.decodeIfPresent(Bool.self, forKey: .preCacheDetails) ?? true
        preCacheArtwork = try c.decodeIfPresent(Bool.self, forKey: .preCacheArtwork) ?? true
        excludedPaths = try c.decodeIfPresent([String].self, forKey: .excludedPaths) ?? []
        showInLibrary = try c.decodeIfPresent(Bool.self, forKey: .showInLibrary) ?? true
        skipRemoteProbe = try c.decodeIfPresent(Bool.self, forKey: .skipRemoteProbe) ?? false
        diskProtection = try c.decodeIfPresent(Bool.self, forKey: .diskProtection)
        backgroundScanOnProtectedDisk = try c.decodeIfPresent(Bool.self, forKey: .backgroundScanOnProtectedDisk)
        skipFrameExtractionOnProtectedDisk = try c.decodeIfPresent(Bool.self, forKey: .skipFrameExtractionOnProtectedDisk)
        preCacheDetailsExplicit = try c.decodeIfPresent(Bool.self, forKey: .preCacheDetailsExplicit)
        detectedDiskProfileRaw = try c.decodeIfPresent(String.self, forKey: .detectedDiskProfileRaw)
    }
}


extension SourceConfiguration {
    /// Whether this source contributes to the local library (server Library Mode or light Direct Mode sync,
    /// share "Show in Library").
    public var includedInLibrary: Bool {
        (kind.isMediaServer && indexing?.libraryMode == true) || (indexing?.showInLibrary ?? true)
    }
    /// Media server in Library Mode (user-picked libraries, full sync). Direct Mode servers sync every video library lightly.
    public var isFullLibraryMode: Bool { kind.isMediaServer && indexing?.libraryMode == true }
}
