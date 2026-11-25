import CoreGraphics
import Foundation

/// Finds a hardware mode that presents every source frame for the same number of refreshes.
@MainActor
public final class DisplayRefreshRateMatcher {
    private struct Lease {
        let owner: UUID
        let original: CGDisplayMode
        let applied: CGDisplayMode
    }
    private static var leases: [CGDirectDisplayID: Lease] = [:]
    private let owner = UUID()
    private var display: CGDirectDisplayID?

    public init() {}

    public nonisolated static func matchingRefreshRate(forContentFPS fps: Double,
                                                       availableRefreshRates: [Double],
                                                       currentRefreshRate: Double? = nil) -> Double? {
        guard fps.isFinite, (10...240).contains(fps) else { return nil }
        func error(_ refresh: Double) -> Double {
            guard refresh.isFinite, refresh >= fps - 0.1, refresh <= 360 else { return .infinity }
            let ratio = refresh / fps
            return abs(refresh / max(1, ratio.rounded()) - fps)
        }
        let tolerance = 0.05
        if let currentRefreshRate, error(currentRefreshRate) <= tolerance { return currentRefreshRate }
        return availableRefreshRates.filter { error($0) <= tolerance }.min { lhs, rhs in
            let a = error(lhs), b = error(rhs)
            if abs(a - b) > 0.001 { return a < b }
            return lhs > rhs
        }
    }

    public func match(display next: CGDirectDisplayID, contentFPS: Double) -> Double? {
        guard CGDisplayIsOnline(next) != 0, CGDisplayIsBuiltin(next) == 0,
              CGDisplayIsInMirrorSet(next) == 0, let current = CGDisplayCopyDisplayMode(next),
              current.refreshRate > 0 else { restore(); return nil }
        if display != next { restore() }
        let existing = Self.leases[next]
        if let existing, existing.owner != owner { return nil }
        let original = existing.flatMap { Self.sameMode(current, $0.applied) ? $0.original : nil } ?? current
        let modes = (CGDisplayCopyAllDisplayModes(next, nil) as? [CGDisplayMode] ?? []).filter {
            $0.width == original.width && $0.height == original.height &&
            $0.pixelWidth == original.pixelWidth && $0.pixelHeight == original.pixelHeight &&
            $0.isUsableForDesktopGUI() && $0.ioFlags & 0x40 == 0
        }
        guard let desired = Self.matchingRefreshRate(forContentFPS: contentFPS,
                                                     availableRefreshRates: modes.map(\.refreshRate),
                                                     currentRefreshRate: original.refreshRate) else {
            restore()
            return nil
        }
        if desired == original.refreshRate { restore(); return desired }
        guard let nextMode = modes.first(where: { $0.refreshRate == desired }) else { restore(); return nil }
        if !Self.sameMode(current, nextMode), !Self.switchMode(nextMode, on: next) { return nil }
        Self.leases[next] = Lease(owner: owner, original: original, applied: nextMode)
        display = next
        return desired
    }

    public func restore() {
        guard let display else { return }
        self.display = nil
        guard let lease = Self.leases[display], lease.owner == owner else { return }
        Self.leases.removeValue(forKey: display)
        guard let current = CGDisplayCopyDisplayMode(display), Self.sameMode(current, lease.applied),
              !Self.sameMode(current, lease.original) else { return }
        _ = Self.switchMode(lease.original, on: display)
    }

    private static func sameMode(_ lhs: CGDisplayMode, _ rhs: CGDisplayMode) -> Bool {
        lhs.ioDisplayModeID == rhs.ioDisplayModeID && lhs.pixelWidth == rhs.pixelWidth &&
        lhs.pixelHeight == rhs.pixelHeight && abs(lhs.refreshRate - rhs.refreshRate) < 0.001
    }

    private static func switchMode(_ mode: CGDisplayMode, on display: CGDirectDisplayID) -> Bool {
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard CGConfigureDisplayWithDisplayMode(configuration, display, mode, nil) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, .forAppOnly) == .success
    }
}
