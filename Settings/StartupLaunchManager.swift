import ServiceManagement

/// macOS 通过主应用登录项在设备开机并进入用户会话后自动启动图形应用。
@MainActor
enum StartupLaunchManager {
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static var isEnabled: Bool {
        status == .enabled
    }

    static var requiresApproval: Bool {
        status == .requiresApproval
    }

    static func apply(_ enabled: Bool) throws {
        let current = status
        if enabled {
            guard current != .enabled else { return }
            try SMAppService.mainApp.register()
        } else {
            guard current != .notRegistered else { return }
            try SMAppService.mainApp.unregister()
        }
    }
}
