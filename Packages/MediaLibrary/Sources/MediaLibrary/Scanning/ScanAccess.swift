import Foundation

public struct ScannedFile: Sendable {
    public var relativePath: String
    public var url: URL
    public var size: Int64
    public var modifiedAt: Date
    public init(relativePath: String, url: URL, size: Int64, modifiedAt: Date) {
        self.relativePath = relativePath; self.url = url; self.size = size; self.modifiedAt = modifiedAt
    }
}

public struct ScanInventory: Sendable {
    public var files: [ScannedFile]
    /// Relative directory prefixes which were not fully enumerated. Their old records must be preserved.
    public var unavailable: [String]
    public init(files: [ScannedFile], unavailable: [String] = []) { self.files = files; self.unavailable = unavailable }
    public func confirmsAbsence(of path: String) -> Bool {
        !unavailable.contains { $0.isEmpty || path == $0 || path.hasPrefix($0 + "/") }
    }
}

/// Implemented by the aggregate backend for remote sources; MediaLibrary never handles passwords or tokens.
public protocol LibraryScanAccess: Sendable {
    var preCacheDetails: Bool { get }
    var isDiskProtected: Bool { get }
    var requiresIOThrottling: Bool { get }
    func inventory() async throws -> ScanInventory
    func probe(_ file: ScannedFile) async throws -> ProbeResult
}

public protocol MetadataLocalizer: Sendable {
    /// Makes only sidecars/artwork available locally; it must never download the video.
    func localize(_ query: MetadataQuery) async throws -> MetadataQuery
}

public extension LibraryScanAccess {
    var preCacheDetails: Bool { true }
    var isDiskProtected: Bool { false }
    var requiresIOThrottling: Bool { isDiskProtected }
}
