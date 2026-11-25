import AppKit
import Foundation

/// Centralized background/silent-test launch policy so no window or session steals focus during automated runs.
enum AppLaunchPolicy {
    static var isSilentTest: Bool {
        ProcessInfo.processInfo.environment["FC_SILENT_TEST"] == "1"
    }

    static var suppressesForegroundActivation: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["FREEFUSE_NO_ACTIVATE"] == "1"
            || env["FREEFUSE_BACKGROUND_TEST"] == "1"
            || env["FC_SILENT_TEST"] == "1"
            || !(env["FREEFUSE_AUTOPLAY"] ?? "").isEmpty
            || !(env["FREEFUSE_SNAPSHOT_DIR"] ?? "").isEmpty
            || env["XCTestConfigurationFilePath"] != nil
    }

    static var isBackgroundTestMode: Bool {
        suppressesForegroundActivation
    }

    @MainActor
    static func presentWindow(_ window: NSWindow?) {
        guard let window else { return }
        if suppressesForegroundActivation {
            window.orderBack(nil)
        } else {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
