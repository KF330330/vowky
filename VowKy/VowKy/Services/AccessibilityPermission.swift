import AppKit
import ApplicationServices

/// 辅助功能授权。macOS 27.3 把它拆成了「系统与 App 保护覆盖」：
/// - 申请时系统不再弹框，只把 VowKy 记进那一页「+」里的最近请求，要用户自己去加；
/// - 加的时候可以「选取 App」只给一部分：这时 `AXIsProcessTrusted()` 照样返回 true、按键监听也建得成，却收不到按键。
/// 新的查法（对全部 App 有没有授权）27.3 才有，运行时去取；取不到就是旧系统，照老办法。
enum AccessibilityPermission {
    enum Status { case granted, chosenAppsOnly, notGranted }

    static var status: Status { status(trusted: AXIsProcessTrusted(), trustedForAllApps: trustedForAllApps) }

    /// `trustedForAllApps` 为 nil：系统没有新查法。
    static func status(trusted: Bool, trustedForAllApps: Bool?) -> Status {
        if trustedForAllApps ?? trusted { return .granted }
        return trusted ? .chosenAppsOnly : .notGranted
    }

    /// 授权在不在「系统与 App 保护覆盖」那一页（macOS 27.3 起）。
    static let usesOverridePane = allAppsQuery != nil

    /// 申请授权：旧系统会弹框带用户去设置；27.3 起不弹，登记以后直接把那一页打开。
    static func request() {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        if usesOverridePane, let pane = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(pane)
        }
    }

    private static var trustedForAllApps: Bool? {
        allAppsQuery.map { AXIsProcessTrustedWithOptions($0 as CFDictionary) }
    }

    private static let allAppsQuery: [String: String]? = {
        func symbol(_ name: String) -> String? {
            guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }   // -2 = RTLD_DEFAULT
            return address.assumingMemoryBound(to: CFString?.self).pointee as String?
        }
        guard let target = symbol("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let allApps = symbol("kAXTrustedCheckTargetAllApplications") else { return nil }
        return [target: allApps]
    }()
}
