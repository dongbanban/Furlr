import Foundation
import ServiceManagement

/// Native `SMAppService.mainApp` facade managing macOS Login Item registration.
public enum LaunchAtLoginService {
    public enum Status: Equatable, Sendable {
        case enabled
        case disabled
        case requiresApproval
        case unavailable

        public var descriptionText: String {
            switch self {
            case .enabled: return "已开启开机自启"
            case .disabled: return "未开启"
            case .requiresApproval: return "需在「系统设置 → 通用 → 登录项」中允许 Furlr"
            case .unavailable: return "需从打包后的 Furlr.app 运行以配置开机自启"
            }
        }
    }

    public static func currentStatus() -> Status {
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .disabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .unavailable
        @unknown default:
            return .disabled
        }
    }

    public static var isEnabled: Bool {
        currentStatus() == .enabled
    }

    public static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }

    @MainActor
    public static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
