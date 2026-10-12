import AppKit

/// 干净重启：detached shell 先等当前进程退出、再 `open -n`，避免新旧实例重叠
/// （重叠会让全局热键 tap、常驻语音 helper 端口冲突）。
///
/// 两个调用方共用同一套重启语义：设置页切换语言（`LocalizationManager.applyLanguageAndRestart`）
/// 与音频卡死自愈（`AppState.attemptSelfHealIfIdle`）。
enum AppRelauncher {
    static func relaunch() {
        // 单测宿主里绝不真的重启（terminate 会把整个测试进程带走）
        if NSClassFromString("XCTestCase") != nil {
            CrashLogger.log("[Relaunch] skipped: running inside XCTest host")
            return
        }
        let bundlePath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", relaunchShellCommand(pid: pid, bundlePath: bundlePath)]
        try? task.run()
        NSApp.terminate(nil)
    }

    /// 等旧进程退出后 `open -n` 新实例。`env -u` 去掉 DEBUG 故障注入变量：注入只作用一次，
    /// 重启后的实例不继承（生产环境里这两个变量本就不存在，等于无操作）。
    static func relaunchShellCommand(pid: Int32, bundlePath: String) -> String {
        "while /bin/kill -0 \(pid) >/dev/null 2>&1; do sleep 0.1; done; "
            + "/usr/bin/env -u VOWKY_DEBUG_MIC_FAULT -u VOWKY_DEBUG_WEDGE /usr/bin/open -n \"\(bundlePath)\""
    }
}
