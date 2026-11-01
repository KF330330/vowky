import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {

    private static let crashTimestampsKey = "crashLoop_launchTimestamps"

    /// 等待 VM 退出终态的订阅；退出拦截流程中持有，避免被释放。
    private var terminateObserver: AnyCancellable?
    private var terminateTimeoutTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        UserDefaults.standard.register(defaults: ["autoCopyToClipboard": true])
        CrashLogger.logLaunch()
        logLaunchDiagnostics()

        // Crash loop detection: 30s 内 ≥3 次启动 → 重置快捷键 + 删除 backup
        if detectCrashLoop() {
            CrashLogger.log("[CrashLoop] Detected! Resetting hotkey and deleting backup")
            HotkeyConfig.resetToDefault()
            deleteBackupFile()
            // 崩溃环里绝不再自动开录
            RecordingAutoRestartStore.clear()
            showCrashLoopAlert()
        }

        // 首次启动由新手引导统一处理权限和冲突检测
        let hasCompletedOnboarding = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        if hasCompletedOnboarding {
            checkOptionSpaceConflict()
        }

        // 单测宿主不做启动录音恢复：它会原地修写用户真实录音目录里的 WAV、删 .inprogress（TestHostSandbox）
        guard !TestHostSandbox.isActive else { return }
        // 扫描独立录音窗口的崩溃残留文件，修复 WAV header 后提示用户位置
        Task { @MainActor in
            let artifacts = RecordingCrashRecoveryService().scanAndRepair()
            if !artifacts.isEmpty {
                CrashLogger.log("[RecordingRecovery] Found \(artifacts.count) leftover recording(s)")
                self.showRecordingRecoveryAlert(for: artifacts)
            }
        }
    }

    // MARK: - Recording Recovery Alert

    @MainActor
    private func showRecordingRecoveryAlert(for artifacts: [RecoveredRecordingArtifact]) {
        let alert = NSAlert()
        alert.messageText = LL("alert.recovery.title")
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        let summary = artifacts
            .prefix(3)
            .map { formatter.string(from: $0.startedAt) }
            .joined(separator: "、")
        let extra = artifacts.count > 3 ? LL("alert.recovery.extra", artifacts.count) : ""
        alert.informativeText = LL("alert.recovery.message", artifacts.count, summary, extra)
        alert.alertStyle = .informational
        alert.addButton(withTitle: LL("alert.recovery.reveal"))
        alert.addButton(withTitle: LL("alert.recovery.later"))

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSWorkspace.shared.activateFileViewerSelecting(artifacts.map { $0.audioURL })
        }
    }

    // MARK: - Quit Interception

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let viewModel = RecordingTranscriptionWindowController.shared.activeViewModel,
              viewModel.isActivelyRecording else {
            return .terminateNow
        }

        CrashLogger.log("[Quit] Recording in progress, asking user confirmation")
        let alert = NSAlert()
        alert.messageText = LL("alert.quitRecording.title")
        alert.informativeText = LL("alert.quitRecording.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: LL("alert.quitRecording.finishAndQuit"))
        alert.addButton(withTitle: LL("alert.quitRecording.keepRecording"))

        let response = alert.runModal()
        if response != .alertFirstButtonReturn {
            CrashLogger.log("[Quit] User cancelled quit, continue recording")
            return .terminateCancel
        }

        CrashLogger.log("[Quit] User confirmed, deferring termination to finalize")
        viewModel.markFinalizingForQuit()
        viewModel.stop()

        terminateObserver = viewModel.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                switch state {
                case .completed, .cancelled, .failed:
                    MainActor.assumeIsolated {
                        self?.replyTerminateAfterFinalize(success: true)
                    }
                case .idle, .loadingModel, .recording, .paused, .finishing:
                    break
                }
            }

        // 30 秒兜底：即便识别 hang，wav header 已由 engine.run() 的 defer 写好，可放心退出。
        terminateTimeoutTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                CrashLogger.log("[Quit] Finalize timed out after 30s, forcing terminate")
                self?.replyTerminateAfterFinalize(success: false)
            }
        }

        return .terminateLater
    }

    @MainActor
    private func replyTerminateAfterFinalize(success: Bool) {
        guard terminateObserver != nil || terminateTimeoutTimer != nil else { return }
        terminateObserver?.cancel()
        terminateObserver = nil
        terminateTimeoutTimer?.invalidate()
        terminateTimeoutTimer = nil
        CrashLogger.log("[Quit] Replying terminate(success: \(success))")
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    // MARK: - Crash Loop Detection

    /// Records current launch timestamp. Returns true if ≥3 launches within 30 seconds.
    private func detectCrashLoop() -> Bool {
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        var timestamps = defaults.array(forKey: Self.crashTimestampsKey) as? [Double] ?? []

        // Keep only timestamps within the last 30 seconds
        timestamps = timestamps.filter { now - $0 < 30 }
        timestamps.append(now)
        defaults.set(timestamps, forKey: Self.crashTimestampsKey)

        CrashLogger.log("[CrashLoop] Launch count in 30s window: \(timestamps.count)")
        return timestamps.count >= 3
    }

    private func deleteBackupFile() {
        let tmpBackup = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_backup.wav")
        try? FileManager.default.removeItem(at: tmpBackup)
        CrashLogger.log("[CrashLoop] Deleted backup file")
    }

    private func showCrashLoopAlert() {
        let config = HotkeyConfig.current
        let alert = NSAlert()
        alert.messageText = LL("alert.crashLoop.title")
        alert.informativeText = LL("alert.crashLoop.message", config.displayName)
        alert.alertStyle = .warning
        alert.addButton(withTitle: LL("common.gotIt"))
        alert.runModal()
    }

    func applicationWillTerminate(_ notification: Notification) {
        CrashLogger.log("[App] applicationWillTerminate — graceful exit")
        // 关闭常驻语音 helper,避免子进程持有 app bundle 妨碍 Sparkle 原地替换,或残留僵尸。
        HelperTransport.shared.shutdown()
    }

    // MARK: - Launch Diagnostics

    /// 记录启动时的关键环境信息，用于诊断 Sparkle 更新后 TCC 权限失效问题。
    /// xattr/codesign 子进程调用放后台执行，不阻塞启动主线程（仅日志用途）。
    private func logLaunchDiagnostics() {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let bundlePath = bundle.bundlePath
        let trusted = AXIsProcessTrusted()
        let lastVersion = UserDefaults.standard.string(forKey: "diag_lastVersion") ?? "(none)"

        // 更新记录的版本（主线程立即写，与后台日志无依赖）
        UserDefaults.standard.set(version, forKey: "diag_lastVersion")

        Task.detached(priority: .utility) {
            // 检测 quarantine xattr
            let hasQuarantine: Bool = {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                process.arguments = ["-p", "com.apple.quarantine", bundlePath]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus == 0
                } catch {
                    return false
                }
            }()

            // 检测 App Translocation
            let isTranslocated = bundlePath.contains("/AppTranslocation/")

            // 获取代码签名身份
            let signingInfo: String = {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                process.arguments = ["-d", "--verbose=1", bundlePath]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = pipe
                do {
                    try process.run()
                    process.waitUntilExit()
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
                } catch {
                    return "codesign failed: \(error.localizedDescription)"
                }
            }()

            CrashLogger.log("[Diag] === Launch Diagnostics ===")
            CrashLogger.log("[Diag] Version: \(version) (\(build)), lastVersion: \(lastVersion)")
            CrashLogger.log("[Diag] Path: \(bundlePath)")
            CrashLogger.log("[Diag] AXIsProcessTrusted: \(trusted)")
            CrashLogger.log("[Diag] Quarantine: \(hasQuarantine)")
            CrashLogger.log("[Diag] Translocated: \(isTranslocated)")
            CrashLogger.log("[Diag] Signing: \(signingInfo)")
            CrashLogger.log("[Diag] ===========================")
        }
    }

    // MARK: - Accessibility Permission

    private func checkAccessibilityPermission() {
        let trusted = AXIsProcessTrusted()
        if !trusted {
            showAccessibilityGuide()
        }
    }

    private func showAccessibilityGuide() {
        let alert = NSAlert()
        let hotkeyName = HotkeyConfig.current.displayName
        alert.messageText = LL("alert.accessibility.title")
        alert.informativeText = LL("alert.accessibility.message", hotkeyName)
        alert.alertStyle = .informational
        alert.addButton(withTitle: LL("alert.accessibility.openSettings"))
        alert.addButton(withTitle: LL("alert.accessibility.later"))

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            // Trigger the system prompt to open accessibility settings
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            AXIsProcessTrustedWithOptions(options)
        }
    }

    // MARK: - Option+Space Conflict Detection

    private func checkOptionSpaceConflict() {
        // Check if the system "Select the previous input source" shortcut uses Option+Space.
        // This is stored in com.apple.symbolichotkeys, key "61" (previous input source).
        guard let hotkeys = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys"),
              let items = hotkeys["AppleSymbolicHotKeys"] as? [String: Any],
              let item61 = items["61"] as? [String: Any],
              let enabled = item61["enabled"] as? Bool, enabled,
              let value = item61["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Int] else {
            return
        }

        // parameters: [charCode, keyCode, modifiers]
        // Option+Space: keyCode=49, modifiers include Option (0x80000 = 524288)
        // The exact modifier mask for Option is 0x80000 (524288) in symbolic hotkeys
        if parameters.count >= 3 {
            let keyCode = parameters[1]
            let modifiers = parameters[2]
            let isSpace = (keyCode == 49)
            let hasOption = (modifiers & 0x80000) != 0
            let hasCommand = (modifiers & 0x100000) != 0
            let hasControl = (modifiers & 0x40000) != 0

            // Only conflict if it's pure Option+Space (no Cmd, no Ctrl)
            if isSpace && hasOption && !hasCommand && !hasControl {
                showConflictAlert()
            }
        }
    }

    private func showConflictAlert() {
        let alert = NSAlert()
        alert.messageText = LL("alert.conflict.title")
        alert.informativeText = LL("alert.conflict.message")
        alert.alertStyle = .warning
        alert.addButton(withTitle: LL("alert.conflict.openKeyboardSettings"))
        alert.addButton(withTitle: LL("common.gotIt"))

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}
