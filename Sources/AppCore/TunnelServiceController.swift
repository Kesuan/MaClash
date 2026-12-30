import Foundation
import CryptoKit

public enum TunnelServiceStatus: String, Equatable, Sendable {
    case notInstalled
    case needsUpdate
    case installed
}

public enum TunnelServiceError: Error, LocalizedError, CustomStringConvertible, Equatable {
    case missingBundledAsset(String)
    case userCanceled
    case privilegeFailed(String)

    public var description: String {
        switch self {
        case .missingBundledAsset(let name): return "缺少虚拟网卡组件：\(name)"
        case .userCanceled: return "已取消管理员授权"
        case .privilegeFailed(let message): return "安装或卸载后台服务失败：\(message)"
        }
    }

    public var errorDescription: String? { description }
}

public enum TunnelHelperReadiness: Equatable, Sendable {
    case ready(reinstalled: Bool)
    case userCanceled
}

public protocol TunnelServiceManaging {
    var status: TunnelServiceStatus { get }
    func install() throws
    func uninstall() throws
}

public protocol TunnelHelperPinging {
    func ping(timeout: TimeInterval) -> Result<String, Error>
    func disconnect()
}

extension TunnelHelperClient: TunnelHelperPinging {}

/// Manages the root-owned MaClashHelper LaunchDaemon in `/Library/LaunchDaemons`
/// and `/Library/Application Support/MaClash/helper`.
///
/// Works identically for ad-hoc signed GitHub Releases and Developer ID builds without
/// `SMAppService` / BTM `cdhash` lock-in across upgrades.
public final class TunnelServiceController: TunnelServiceManaging, @unchecked Sendable {
    private let bundle: Bundle
    private let runner: CommandRunning
    public let installDirectory: String
    public let launchDaemonPlistPath: String
    private let label: String

    public init(
        bundle: Bundle = .main,
        runner: CommandRunning = ProcessCommandRunner(),
        installDirectory: String = TunnelHelperContract.installDirectory,
        launchDaemonPlistPath: String = TunnelHelperContract.launchDaemonPlistPath,
        label: String = TunnelHelperContract.label
    ) {
        self.bundle = bundle
        self.runner = runner
        self.installDirectory = installDirectory
        self.launchDaemonPlistPath = launchDaemonPlistPath
        self.label = label
    }

    public var installedHelperPath: String {
        installDirectory + "/" + TunnelHelperContract.helperFileName
    }

    public var installedHelperHashPath: String {
        installDirectory + "/" + TunnelHelperContract.helperHashFileName
    }

    public var installedCorePath: String {
        installDirectory + "/" + TunnelHelperContract.coreFileName
    }

    public var installedCoreHashPath: String {
        installDirectory + "/" + TunnelHelperContract.coreHashFileName
    }

    public var status: TunnelServiceStatus {
        let fm = FileManager.default
        guard fm.fileExists(atPath: launchDaemonPlistPath),
              fm.isExecutableFile(atPath: installedHelperPath),
              fm.isExecutableFile(atPath: installedCorePath),
              fm.fileExists(atPath: installedCoreHashPath) else {
            return .notInstalled
        }

        let probe = runner.run("/bin/launchctl", ["print", "system/\(label)"])
        guard probe.status == 0 else {
            return .notInstalled
        }

        if needsBinaryUpdate() {
            return .needsUpdate
        }

        return .installed
    }

    public var statusText: String { status.rawValue }
    public var isInstalled: Bool { status == .installed }

    public func install() throws {
        guard let helperSrc = bundledHelperPath() else {
            throw TunnelServiceError.missingBundledAsset(TunnelHelperContract.helperFileName)
        }
        guard let coreSrc = bundledCorePath() else {
            throw TunnelServiceError.missingBundledAsset(TunnelHelperContract.coreFileName)
        }
        guard let helperHash = Self.sha256Hex(ofFileAt: helperSrc) else {
            throw TunnelServiceError.missingBundledAsset(TunnelHelperContract.helperFileName)
        }
        guard let coreHash = Self.sha256Hex(ofFileAt: coreSrc) else {
            throw TunnelServiceError.missingBundledAsset(TunnelHelperContract.coreFileName)
        }

        let fm = FileManager.default
        let stagingDir = NSTemporaryDirectory() + "maclash-helper-install-\(UUID().uuidString)"
        try fm.createDirectory(atPath: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: stagingDir) }

        let stagedPlist = stagingDir + "/" + TunnelHelperContract.plistName
        let stagedHelperHash = stagingDir + "/" + TunnelHelperContract.helperHashFileName
        let stagedCoreHash = stagingDir + "/" + TunnelHelperContract.coreHashFileName
        let scriptPath = stagingDir + "/install.sh"

        try Self.daemonPlistContent(
            label: label,
            machServiceName: TunnelHelperContract.machServiceName,
            helperExecutablePath: installedHelperPath
        ).write(toFile: stagedPlist, atomically: true, encoding: .utf8)
        try (helperHash + "\n").write(toFile: stagedHelperHash, atomically: true, encoding: .utf8)
        try (coreHash + "\n").write(toFile: stagedCoreHash, atomically: true, encoding: .utf8)

        let parentDir = (installDirectory as NSString).deletingLastPathComponent
        let script = """
        #!/bin/sh
        set -eu
        LABEL=\(Self.shellQuote(label))
        PARENT_DIR=\(Self.shellQuote(parentDir))
        INSTALL_DIR=\(Self.shellQuote(installDirectory))
        PLIST_PATH=\(Self.shellQuote(launchDaemonPlistPath))

        /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
        for _ in 1 2 3 4 5 6 7 8 9 10; do
            /bin/launchctl print "system/$LABEL" >/dev/null 2>&1 || break
            /bin/sleep 0.1
        done

        /bin/mkdir -p "$INSTALL_DIR"
        /usr/sbin/chown root:wheel "$PARENT_DIR" "$INSTALL_DIR"
        /bin/chmod 755 "$PARENT_DIR" "$INSTALL_DIR"

        /usr/bin/install -o root -g wheel -m 755 \(Self.shellQuote(helperSrc)) "$INSTALL_DIR/\(TunnelHelperContract.helperFileName)"
        /usr/bin/install -o root -g wheel -m 755 \(Self.shellQuote(coreSrc)) "$INSTALL_DIR/\(TunnelHelperContract.coreFileName)"
        /usr/bin/install -o root -g wheel -m 644 \(Self.shellQuote(helperHashPath: stagedHelperHash)) "$INSTALL_DIR/\(TunnelHelperContract.helperHashFileName)"
        /usr/bin/install -o root -g wheel -m 644 \(Self.shellQuote(coreHashPath: stagedCoreHash)) "$INSTALL_DIR/\(TunnelHelperContract.coreHashFileName)"
        /usr/bin/xattr -dr com.apple.quarantine "$INSTALL_DIR" >/dev/null 2>&1 || true

        /usr/bin/install -o root -g wheel -m 644 \(Self.shellQuote(stagedPlist)) "$PLIST_PATH"
        /usr/bin/xattr -d com.apple.quarantine "$PLIST_PATH" >/dev/null 2>&1 || true

        /bin/launchctl enable "system/$LABEL" >/dev/null 2>&1 || true
        /bin/launchctl bootstrap system "$PLIST_PATH"
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

        try runElevatedScript(
            at: scriptPath,
            prompt: "MaClash 需要管理员权限以安装并启用虚拟网卡后台服务。"
        )
    }

    public func uninstall() throws {
        let fm = FileManager.default
        let stagingDir = NSTemporaryDirectory() + "maclash-helper-uninstall-\(UUID().uuidString)"
        try fm.createDirectory(atPath: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(atPath: stagingDir) }

        let scriptPath = stagingDir + "/uninstall.sh"
        let parentDir = (installDirectory as NSString).deletingLastPathComponent
        let script = """
        #!/bin/sh
        set -eu
        LABEL=\(Self.shellQuote(label))
        PARENT_DIR=\(Self.shellQuote(parentDir))
        INSTALL_DIR=\(Self.shellQuote(installDirectory))
        PLIST_PATH=\(Self.shellQuote(launchDaemonPlistPath))

        /bin/launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
        /bin/rm -f "$PLIST_PATH"
        /bin/rm -rf "$INSTALL_DIR"
        /bin/rmdir "$PARENT_DIR" >/dev/null 2>&1 || true
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath)

        try runElevatedScript(
            at: scriptPath,
            prompt: "MaClash 需要管理员权限以卸载虚拟网卡后台服务。"
        )
    }

    /// Ensures the privileged helper is installed, up-to-date, and reachable over XPC.
    /// Installs/updates via macOS administrator prompt only when missing, outdated, or unreachable.
    public func ensureReady(
        client: TunnelHelperPinging,
        forceReinstall: Bool = false,
        pingTimeout: TimeInterval = 2.5,
        reloadDelay: TimeInterval = 0.25
    ) throws -> TunnelHelperReadiness {
        try Self.ensureReady(
            service: self,
            client: client,
            forceReinstall: forceReinstall,
            pingTimeout: pingTimeout,
            reloadDelay: reloadDelay
        )
    }

    public static func ensureReady(
        service: TunnelServiceManaging,
        client: TunnelHelperPinging,
        forceReinstall: Bool = false,
        pingTimeout: TimeInterval = 2.5,
        reloadDelay: TimeInterval = 0.25
    ) throws -> TunnelHelperReadiness {
        if !forceReinstall && service.status == .installed {
            if case .success = client.ping(timeout: pingTimeout) {
                return .ready(reinstalled: false)
            }
        }

        client.disconnect()
        do {
            try service.install()
        } catch TunnelServiceError.userCanceled {
            return .userCanceled
        }

        if reloadDelay > 0 {
            Thread.sleep(forTimeInterval: reloadDelay)
        }

        switch client.ping(timeout: max(pingTimeout, 3.0)) {
        case .success:
            return .ready(reinstalled: true)
        case .failure(let error):
            client.disconnect()
            throw error
        }
    }

    public static func daemonPlistContent(
        label: String = TunnelHelperContract.label,
        machServiceName: String = TunnelHelperContract.machServiceName,
        helperExecutablePath: String = TunnelHelperContract.installedHelperPath
    ) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \t<key>Label</key>
        \t<string>\(xmlEscape(label))</string>
        \t<key>ProgramArguments</key>
        \t<array>
        \t\t<string>\(xmlEscape(helperExecutablePath))</string>
        \t</array>
        \t<key>MachServices</key>
        \t<dict>
        \t\t<key>\(xmlEscape(machServiceName))</key>
        \t\t<true/>
        \t</dict>
        \t<key>ProcessType</key>
        \t<string>Interactive</string>
        \t<key>ThrottleInterval</key>
        \t<integer>5</integer>
        </dict>
        </plist>
        """
    }

    public static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func shellQuote(helperHashPath value: String) -> String { shellQuote(value) }
    private static func shellQuote(coreHashPath value: String) -> String { shellQuote(value) }

    private static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private func runElevatedScript(at scriptPath: String, prompt: String) throws {
        let escapedPrompt = prompt
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let appleScript = """
        on run argv
            set scriptPath to item 1 of argv
            do shell script "/bin/sh " & quoted form of scriptPath with administrator privileges with prompt "\(escapedPrompt)"
        end run
        """
        let result = runner.run("/usr/bin/osascript", ["-e", appleScript, scriptPath])
        if result.status == 0 { return }

        let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isUserCanceledMessage(err) {
            throw TunnelServiceError.userCanceled
        }
        throw TunnelServiceError.privilegeFailed(err.isEmpty ? "exit \(result.status)" : err)
    }

    static func isUserCanceledMessage(_ message: String) -> Bool {
        message.contains("(-128)")
            || message.localizedCaseInsensitiveContains("user canceled")
            || message.contains("用户已取消")
    }

    private func needsBinaryUpdate() -> Bool {
        let installedHelperHash = Self.readTrimmed(installedHelperHashPath)
        let installedCoreHash = Self.readTrimmed(installedCoreHashPath)
        guard let installedHelperHash, !installedHelperHash.isEmpty,
              let installedCoreHash, !installedCoreHash.isEmpty else {
            return true
        }

        if let expectedHelperHash = bundledHelperHash(), expectedHelperHash != installedHelperHash {
            return true
        }
        if let expectedCoreHash = bundledCoreHash(), expectedCoreHash != installedCoreHash {
            return true
        }
        return false
    }

    private func bundledHelperPath() -> String? {
        guard let exeDir = bundle.executableURL?.deletingLastPathComponent() else { return nil }
        let candidate = exeDir.appendingPathComponent(TunnelHelperContract.helperFileName).path
        return FileManager.default.isExecutableFile(atPath: candidate) ? candidate : nil
    }

    private func bundledCorePath() -> String? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["MACLASH_CORE_PATH"],
           !override.isEmpty,
           fm.isExecutableFile(atPath: override) {
            return override
        }
        if let exeDir = bundle.executableURL?.deletingLastPathComponent() {
            let candidate = exeDir.appendingPathComponent(TunnelHelperContract.coreFileName).path
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        let fallback = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
        return fm.isExecutableFile(atPath: fallback) ? fallback : nil
    }

    private func bundledHelperHash() -> String? {
        if let resURL = bundle.resourceURL {
            let hashPath = resURL.appendingPathComponent(TunnelHelperContract.helperHashFileName).path
            if let recorded = Self.readTrimmed(hashPath), !recorded.isEmpty { return recorded }
        }
        guard let path = bundledHelperPath() else { return nil }
        return Self.sha256Hex(ofFileAt: path)
    }

    private func bundledCoreHash() -> String? {
        if ProcessInfo.processInfo.environment["MACLASH_CORE_PATH"] == nil,
           let resURL = bundle.resourceURL {
            let hashPath = resURL.appendingPathComponent(TunnelHelperContract.coreHashFileName).path
            if let recorded = Self.readTrimmed(hashPath), !recorded.isEmpty { return recorded }
        }
        guard let path = bundledCorePath() else { return nil }
        return Self.sha256Hex(ofFileAt: path)
    }

    private static func readTrimmed(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sha256Hex(ofFileAt path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else {
            return nil
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
