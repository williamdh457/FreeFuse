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
    public init(libraryMode: Bool = false, selectedLibraryIDs: [String]? = nil, autoScan: Bool = true,
                preCacheDetails: Bool = true, preCacheArtwork: Bool = true, excludedPaths: [String] = [], showInLibrary: Bool = true) {
        self.showInLibrary = showInLibrary
        self.libraryMode = libraryMode; self.selectedLibraryIDs = selectedLibraryIDs; self.autoScan = autoScan
        self.preCacheDetails = preCacheDetails; self.preCacheArtwork = preCacheArtwork; self.excludedPaths = excludedPaths
    }
    private enum CodingKeys: String, CodingKey { case libraryMode, selectedLibraryIDs, autoScan, preCacheDetails, preCacheArtwork, excludedPaths, showInLibrary }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        libraryMode = try c.decodeIfPresent(Bool.self, forKey: .libraryMode) ?? false
        selectedLibraryIDs = try c.decodeIfPresent([String].self, forKey: .selectedLibraryIDs)
        autoScan = try c.decodeIfPresent(Bool.self, forKey: .autoScan) ?? true
        preCacheDetails = try c.decodeIfPresent(Bool.self, forKey: .preCacheDetails) ?? true
        preCacheArtwork = try c.decodeIfPresent(Bool.self, forKey: .preCacheArtwork) ?? true
        excludedPaths = try c.decodeIfPresent([String].self, forKey: .excludedPaths) ?? []
        showInLibrary = try c.decodeIfPresent(Bool.self, forKey: .showInLibrary) ?? true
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
