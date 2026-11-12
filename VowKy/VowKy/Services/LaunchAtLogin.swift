import ServiceManagement

/// 开机自启。查状态、登记、取消都只走这一处。
/// 单测宿主里一律不碰系统：登录项按 App 的标识记在系统里、全机只有一条，测试版只要向系统问一次状态，
/// 那一条就改指到测试版，用户正式版的开机自启跟着失效（2026-11-12 发生过：跑完测试后重启，正式版没有自动起来）。
enum LaunchAtLogin {
    static var isEnabled: Bool {
        guard !TestHostSandbox.isActive else { return false }
        return SMAppService.mainApp.status == .enabled
    }

    static func setEnabled(_ enabled: Bool) throws {
        guard !TestHostSandbox.isActive else { return }
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
