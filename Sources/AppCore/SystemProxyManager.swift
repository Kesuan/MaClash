import Foundation

public struct CommandResult: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String

    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol CommandRunning: Sendable {
    func run(_ executable: String, _ arguments: [String]) -> CommandResult
}

public struct ProcessCommandRunner: CommandRunning {
    public init() {}
    public func run(_ executable: String, _ arguments: [String]) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            return CommandResult(status: -1, stdout: "", stderr: "\(error)")
        }

        // Drain stdout and stderr concurrently before waitUntilExit to avoid 64KB pipe buffer deadlocks.
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        process.waitUntilExit()
        group.wait()
        return CommandResult(
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

public struct ProxyEndpoint: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var server: String
    public var port: Int

    public init(enabled: Bool, server: String, port: Int) {
        self.enabled = enabled
        self.server = server
        self.port = port
    }
}

public struct ProxyServiceState: Codable, Equatable, Sendable {
    public var service: String
    public var web: ProxyEndpoint
    public var secureWeb: ProxyEndpoint
    public var socks: ProxyEndpoint
    public var autoURL: String
    public var autoEnabled: Bool
    public var bypass: [String]
}

public struct SystemProxySnapshot: Codable, Equatable, Sendable {
    public var savedAt: Date
    public var services: [ProxyServiceState]
}

public enum SystemProxyError: Error, LocalizedError, CustomStringConvertible {
    case command(String, String)
    case noSnapshot
    case noServices

    public var description: String {
        switch self {
        case .command(let c, let s): return "networksetup failed (\(c)): \(s)"
        case .noSnapshot: return "no system proxy snapshot"
        case .noServices: return "未找到可用的网络服务"
        }
    }
    public var errorDescription: String? { description }
}

/// macOS system proxy on every network service, via `networksetup` (same command surface FlClash uses).
public final class SystemProxyManager: @unchecked Sendable {
    public static let defaultBypassDomains = [
        "localhost", "127.0.0.1", "::1", "*.local", "169.254/16"
    ]

    public let runner: CommandRunning
    public let snapshotPath: String
    private let networksetup = "/usr/sbin/networksetup"
    private let lock = NSLock()

    public init(runner: CommandRunning = ProcessCommandRunner(), snapshotPath: String) {
        self.runner = runner
        self.snapshotPath = snapshotPath
    }

    public var hasActiveSnapshot: Bool {
        FileManager.default.fileExists(atPath: snapshotPath)
    }

    private func run(_ args: [String]) throws -> String {
        let r = runner.run(networksetup, args)
        guard r.status == 0 else {
            throw SystemProxyError.command(args.joined(separator: " "), r.stderr.isEmpty ? r.stdout : r.stderr)
        }
        return r.stdout
    }

    public func services() throws -> [String] {
        let out = try run(["-listallnetworkservices"])
        return out.split(whereSeparator: { $0.isNewline }).map(String.init).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("*") && !$0.hasPrefix("An asterisk") }
    }

    static func isTrue(_ value: String?) -> Bool {
        guard let v = value?.lowercased() else { return false }
        return ["1", "yes", "true", "on"].contains(v)
    }

    static func parseEndpoint(_ text: String) -> ProxyEndpoint {
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: { $0.isNewline }) {
            guard let idx = line.firstIndex(of: ":") else { continue }
            map[line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()] =
                String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
        }
        return ProxyEndpoint(enabled: isTrue(map["enabled"]), server: map["server"] ?? "",
                             port: Int(map["port"] ?? "") ?? 0)
    }

    static func parseAuto(_ text: String) -> (String, Bool) {
        var url = ""; var enabled = false
        for line in text.split(whereSeparator: { $0.isNewline }) {
            let s = line.trimmingCharacters(in: .whitespaces)
            if s.hasPrefix("URL:") {
                let v = String(s.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                url = v == "(null)" ? "" : v
            }
            if s.hasPrefix("Enabled:") {
                enabled = isTrue(String(s.dropFirst(8)).trimmingCharacters(in: .whitespaces))
            }
        }
        return (url, enabled)
    }

    static func parseBypass(_ text: String) -> [String] {
        let lines = text.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.joined(separator: " ").lowercased().contains("aren't any bypass") { return [] }
        return lines.filter { !$0.isEmpty }
    }

    public func snapshot() throws -> SystemProxySnapshot {
        var states: [ProxyServiceState] = []
        for service in try services() {
            guard let web = try? run(["-getwebproxy", service]),
                  let secure = try? run(["-getsecurewebproxy", service]),
                  let socks = try? run(["-getsocksfirewallproxy", service]),
                  let auto = try? run(["-getautoproxyurl", service]),
                  let bypass = try? run(["-getproxybypassdomains", service]) else {
                continue
            }
            let (autoURL, autoEnabled) = Self.parseAuto(auto)
            states.append(ProxyServiceState(
                service: service,
                web: Self.parseEndpoint(web),
                secureWeb: Self.parseEndpoint(secure),
                socks: Self.parseEndpoint(socks),
                autoURL: autoURL,
                autoEnabled: autoEnabled,
                bypass: Self.parseBypass(bypass)
            ))
        }
        return SystemProxySnapshot(savedAt: Date(), services: states)
    }

    public func save(_ snapshot: SystemProxySnapshot) throws {
        let data = try JSONEncoder().encode(snapshot)
        let url = URL(fileURLWithPath: snapshotPath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    public func loadSnapshot() -> SystemProxySnapshot? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: snapshotPath)) else { return nil }
        return try? JSONDecoder().decode(SystemProxySnapshot.self, from: data)
    }

    public func clearSnapshot() {
        try? FileManager.default.removeItem(atPath: snapshotPath)
    }

    /// Enables system proxy on all network services.
    /// Preserves an existing snapshot if one is already on disk so repeated enable calls
    /// (e.g., port changes or crash recovery) never overwrite the user's original pre-MaClash settings.
    public func enable(host: String = "127.0.0.1", port: Int, bypass: [String] = SystemProxyManager.defaultBypassDomains) throws {
        lock.lock(); defer { lock.unlock() }
        let targetServices: [String]
        if let existing = loadSnapshot() {
            targetServices = existing.services.map(\.service)
        } else {
            let snap = try snapshot()
            guard !snap.services.isEmpty else { throw SystemProxyError.noServices }
            try save(snap)
            targetServices = snap.services.map(\.service)
        }

        var succeeded = 0
        var lastError: Error?
        for service in targetServices {
            do {
                _ = try run(["-setautoproxystate", service, "off"])
                _ = try run(["-setwebproxy", service, host, String(port)])
                _ = try run(["-setsecurewebproxy", service, host, String(port)])
                _ = try run(["-setsocksfirewallproxy", service, host, String(port)])
                _ = try run(["-setproxybypassdomains", service] + (bypass.isEmpty ? ["Empty"] : bypass))
                _ = try run(["-setwebproxystate", service, "on"])
                _ = try run(["-setsecurewebproxystate", service, "on"])
                _ = try run(["-setsocksfirewallproxystate", service, "on"])
                succeeded += 1
            } catch {
                lastError = error
            }
        }
        if succeeded == 0, let lastError { throw lastError }
    }

    public func restore(_ snapshot: SystemProxySnapshot) throws {
        var succeeded = 0
        var lastError: Error?
        for s in snapshot.services {
            do {
                if s.autoEnabled && !s.autoURL.isEmpty {
                    _ = try run(["-setautoproxyurl", s.service, s.autoURL])
                    _ = try run(["-setautoproxystate", s.service, "on"])
                } else {
                    _ = try run(["-setautoproxystate", s.service, "off"])
                }
                if !s.web.server.isEmpty && s.web.port > 0 {
                    _ = try run(["-setwebproxy", s.service, s.web.server, String(s.web.port)])
                }
                _ = try run(["-setwebproxystate", s.service, s.web.enabled ? "on" : "off"])
                if !s.secureWeb.server.isEmpty && s.secureWeb.port > 0 {
                    _ = try run(["-setsecurewebproxy", s.service, s.secureWeb.server, String(s.secureWeb.port)])
                }
                _ = try run(["-setsecurewebproxystate", s.service, s.secureWeb.enabled ? "on" : "off"])
                if !s.socks.server.isEmpty && s.socks.port > 0 {
                    _ = try run(["-setsocksfirewallproxy", s.service, s.socks.server, String(s.socks.port)])
                }
                _ = try run(["-setsocksfirewallproxystate", s.service, s.socks.enabled ? "on" : "off"])
                _ = try run(["-setproxybypassdomains", s.service] + (s.bypass.isEmpty ? ["Empty"] : s.bypass))
                succeeded += 1
            } catch {
                lastError = error
            }
        }
        if succeeded == 0 && !snapshot.services.isEmpty, let lastError { throw lastError }
    }

    @discardableResult
    public func restoreLast() throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let snap = loadSnapshot() else { return false }
        try restore(snap)
        clearSnapshot()
        return true
    }

    public func disableAll() throws {
        lock.lock(); defer { lock.unlock() }
        for service in try services() {
            _ = try? run(["-setautoproxystate", service, "off"])
            _ = try? run(["-setwebproxystate", service, "off"])
            _ = try? run(["-setsecurewebproxystate", service, "off"])
            _ = try? run(["-setsocksfirewallproxystate", service, "off"])
            _ = try? run(["-setproxybypassdomains", service, "Empty"])
        }
        clearSnapshot()
    }
}
