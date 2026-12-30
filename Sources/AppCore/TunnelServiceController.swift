import Foundation
import ServiceManagement

/// Thin wrapper over SMAppService for the MaClashHelper LaunchDaemon.
public final class TunnelServiceController {
    private let service: SMAppService

    public init() {
        self.service = SMAppService.daemon(plistName: TunnelHelperContract.plistName)
    }

    public var status: SMAppService.Status { service.status }

    public var statusText: String {
        switch service.status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown(\(service.status.rawValue))"
        }
    }

    public var isEnabled: Bool { service.status == .enabled }

    public func register() throws { try service.register() }
    public func unregister() throws { try service.unregister() }

    public static func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public static var mainAppEnabled: Bool { SMAppService.mainApp.status == .enabled }
    public static func setMainAppEnabled(_ enabled: Bool) throws {
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
