import Foundation
import CoreSupervisor

enum MaClashPaths {
    static var applicationSupport: String {
        if let override = ProcessInfo.processInfo.environment["MACLASH_DATA_DIRECTORY"], !override.isEmpty {
            return override
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("MaClash", isDirectory: true).path
    }

    static var homeDirectory: String { applicationSupport + "/core-home" }
    static var socketDirectory: String { applicationSupport + "/run" }
    static var databasePath: String { applicationSupport + "/maclash.sqlite" }
    static var profilesDirectory: String { applicationSupport + "/profiles" }
    static var systemProxySnapshotPath: String { applicationSupport + "/system-proxy-snapshot.json" }

    static var defaultCorePath: String {
        if let env = ProcessInfo.processInfo.environment["MACLASH_CORE_PATH"], !env.isEmpty { return env }
        let inBundle = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/FlClashCore").path
        if FileManager.default.isExecutableFile(atPath: inBundle) { return inBundle }
        return "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
    }
}
