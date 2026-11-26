import Darwin
import DiskArbitration
import Foundation
import IOKit
import IOKit.storage

/// Physical storage classification for a local or mounted volume.
public enum DiskProfile: String, Codable, Sendable, Hashable, CaseIterable {
    case internalSSD
    case externalSSD
    case rotationalHDD
    case networkMount

    /// All storage profiles (including internal NVMe SSDs) enable Infuse-style low-intrusion defaults:
    /// skip opening video files during scan, disable 60s polling / 30min background blind scans,
    /// and skip mid-video artwork frame extraction.
    public var isProtectedByDefault: Bool {
        true
    }

    /// Only external SSDs, rotational HDDs, and network mounts require serial I/O throttling
    /// (single concurrency, 80ms probe spacing, IOPOL_THROTTLE, bounded ffprobe probes).
    public var requiresIOThrottling: Bool {
        self != .internalSSD
    }

    public var displayName: String {
        switch self {
        case .internalSSD: "内置 SSD"
        case .externalSSD: "外接 SSD"
        case .rotationalHDD: "机械硬盘 HDD"
        case .networkMount: "网络挂载"
        }
    }
}

/// Detects the backing storage profile of a local directory using URLResourceValues + DiskArbitration/IOKit.
public struct DiskProfileDetector: Sendable {
    public static let shared = DiskProfileDetector()

    private let override: (@Sendable (URL) -> DiskProfile)?

    public init(override: (@Sendable (URL) -> DiskProfile)? = nil) {
        self.override = override
    }

    public static func detect(url: URL) -> DiskProfile {
        shared.detect(url: url)
    }

    public func detect(url: URL) -> DiskProfile {
        if let override { return override(url) }
        return Self.systemDetect(url: url)
    }

    /// Pure classification helper exposed for deterministic unit tests.
    public static func classify(
        isLocal: Bool?,
        isInternal: Bool?,
        isRemovable: Bool?,
        isEjectable: Bool?,
        mediumType: String?
    ) -> DiskProfile {
        if isLocal == false {
            return .networkMount
        }
        if let medium = mediumType?.trimmingCharacters(in: .whitespacesAndNewlines),
           medium.localizedCaseInsensitiveContains("rotational") {
            return .rotationalHDD
        }
        if isInternal == false || isRemovable == true || isEjectable == true {
            return .externalSSD
        }
        return .internalSSD
    }

    private static func systemDetect(url: URL) -> DiskProfile {
        let standardized = url.standardizedFileURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: standardized.path), standardized.path.hasPrefix("/Volumes/") {
            // An unmounted `/Volumes/<name>` path must never walk up to `/` and be misclassified as internal SSD.
            return .externalSSD
        }
        let target = existingAncestor(of: standardized)
        if target.path == "/" && standardized.path != "/" && standardized.path.hasPrefix("/Volumes/") {
            return .externalSSD
        }
        let keys: Set<URLResourceKey> = [
            .volumeIsLocalKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
        ]
        let values = try? target.resourceValues(forKeys: keys)
        if values?.volumeIsLocal == false {
            return .networkMount
        }

        let io = probeIOKitAndDA(for: target)
        return classify(
            isLocal: values?.volumeIsLocal ?? io.isLocal,
            isInternal: values?.volumeIsInternal ?? io.isInternal,
            isRemovable: values?.volumeIsRemovable ?? io.isRemovable,
            isEjectable: values?.volumeIsEjectable ?? io.isEjectable,
            mediumType: io.mediumType
        )
    }

    private static func existingAncestor(of url: URL) -> URL {
        var candidate = url
        let fm = FileManager.default
        while !fm.fileExists(atPath: candidate.path), candidate.path != "/" {
            candidate.deleteLastPathComponent()
        }
        return candidate
    }

    private struct IOProperties {
        var isLocal: Bool?
        var isInternal: Bool?
        var isRemovable: Bool?
        var isEjectable: Bool?
        var mediumType: String?
    }

    private static func probeIOKitAndDA(for url: URL) -> IOProperties {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return IOProperties() }
        let mntFrom = withUnsafePointer(to: &fs.f_mntfromname) {
            String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
        }
        guard mntFrom.hasPrefix("/dev/") else {
            return IOProperties(isLocal: true)
        }
        let bsdName = String(mntFrom.dropFirst("/dev/".count))
        guard !bsdName.isEmpty,
              let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName) else {
            return IOProperties(isLocal: true)
        }

        var result = IOProperties(isLocal: true)
        if let desc = DADiskCopyDescription(disk) as? [String: Any] {
            if let internalVal = desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool {
                result.isInternal = internalVal
            }
            if let removableVal = desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool {
                result.isRemovable = removableVal
            }
            if let ejectableVal = desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool {
                result.isEjectable = ejectableVal
            }
            if let networkVal = desc[kDADiskDescriptionVolumeNetworkKey as String] as? Bool, networkVal {
                result.isLocal = false
            }
        }

        let media = DADiskCopyIOMedia(disk)
        if media != 0 {
            defer { IOObjectRelease(media) }
            let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            if let prop = IORegistryEntrySearchCFProperty(
                media,
                kIOServicePlane,
                kIOPropertyDeviceCharacteristicsKey as CFString,
                kCFAllocatorDefault,
                options
            ) {
                if let dict = prop as? [String: Any],
                   let medium = dict[kIOPropertyMediumTypeKey] as? String {
                    result.mediumType = medium
                }
            }
        }
        return result
    }
}
