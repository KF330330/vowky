import Foundation
import CoreGraphics
import AppKit

final class TextOutputService {

    /// Insert text at the current cursor position.
    /// Uses clipboard paste for Electron apps (CGEvent causes duplication in Chromium),
    /// and CGEvent keyboard simulation for native macOS apps.
    /// CGEvent 分支先等用户松开停止快捷键的修饰键（最多 0.5 s），防止合成按键继承 ⌘ 变成「a」。
    @MainActor
    func insertText(_ text: String, copyToClipboard: Bool = false) async {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? "unknown"
        let bundleId = frontApp?.bundleIdentifier ?? "unknown"
        let isElectron = isFrontmostElectron()
        CrashLogger.log("[TextOutput] insertText: copyToClipboard=\(copyToClipboard), app=\(appName)(\(bundleId)), isElectron=\(isElectron)")
        print("[VowKy][TextOutput] insertText() called with: \(text), copyToClipboard: \(copyToClipboard)")
        if isElectron {
            print("[VowKy][TextOutput] Electron app detected, using clipboard strategy")
            insertViaClipboard(text, keepInClipboard: copyToClipboard)
        } else {
            let wait = await ModifierReleaseWaiter.wait()
            CrashLogger.log("[TextOutput] modifiers before insert: initial=0x\(String(wait.initialFlags, radix: 16)) final=0x\(String(wait.finalFlags, radix: 16)) waited=\(wait.waitedMs)ms released=\(wait.released)")
            insertViaCGEvent(text)
            if copyToClipboard {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                CrashLogger.log("[TextOutput] Copied to clipboard (user setting ON)")
            }
        }
        print("[VowKy][TextOutput] Text inserted (\(text.utf16.count) chars)")
    }

    // MARK: - Private

    /// Detect if the frontmost app is an Electron app by checking for Electron Framework.
    private func isFrontmostElectron() -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              let bundleURL = app.bundleURL else { return false }
        let electronFramework = bundleURL
            .appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        return FileManager.default.fileExists(atPath: electronFramework.path)
    }

    /// Insert text via CGEvent keyboard simulation (works best for native macOS apps).
    private func insertViaCGEvent(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        let utf16 = Array(text.utf16)
        let chunkSize = 20 // CGEvent supports ~20 UTF-16 code units per event

        for start in stride(from: 0, to: utf16.count, by: chunkSize) {
            let end = min(start + chunkSize, utf16.count)
            let (keyDown, keyUp) = Self.makeUnicodeKeyEvents(Array(utf16[start..<end]), source: source)
            post(keyDown)
            post(keyUp)
        }
    }

    /// 合成按键的出口。单测宿主里只发给本进程，不进系统事件流（理由见 TestHostSandbox）；生产照旧。
    private func post(_ event: CGEvent?) {
        if TestHostSandbox.isActive {
            event?.postToPid(ProcessInfo.processInfo.processIdentifier)
        } else {
            event?.post(tap: .cghidEventTap)
        }
    }

    /// 构造一组携带 Unicode 文本的合成按键。keyDown/keyUp 都显式清空 flags：
    /// 不继承事件源里仍按着的修饰键，否则 ⌘ + virtualKey 0（A 键）会被目标 App 当成快捷键。
    static func makeUnicodeKeyEvents(_ chunk: [UniChar], source: CGEventSource?) -> (CGEvent?, CGEvent?) {
        var chunk = chunk
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
        keyDown?.flags = []
        keyDown?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)

        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        keyUp?.flags = []
        return (keyDown, keyUp)
    }

    /// Insert text via clipboard paste (Cmd+V). Saves and restores original clipboard content.
    /// Used for Electron/Chromium apps where CGEvent Unicode simulation causes duplication.
    private func insertViaClipboard(_ text: String, keepInClipboard: Bool = false) {
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)

        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeCountAfterSet = pb.changeCount

        // Simulate Cmd+V
        let source = CGEventSource(stateID: .hidSystemState)
        let vDown = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: true) // 'v' key
        vDown?.flags = .maskCommand
        post(vDown)
        let vUp = CGEvent(keyboardEventSource: source, virtualKey: 0x09, keyDown: false)
        vUp?.flags = .maskCommand
        post(vUp)

        // If keepInClipboard is true, skip restoring — let user paste again elsewhere
        guard !keepInClipboard else {
            CrashLogger.log("[TextOutput] Electron path: keepInClipboard=true, skip restore")
            return
        }

        CrashLogger.log("[TextOutput] Electron path: keepInClipboard=false, will restore clipboard in 0.5s")
        // Restore original clipboard after delay (0.5s to ensure target app has processed paste)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Safety: if another app modified clipboard during the wait, don't overwrite
            guard pb.changeCount == changeCountAfterSet else {
                CrashLogger.log("[TextOutput] Clipboard changed externally (expected=\(changeCountAfterSet) actual=\(pb.changeCount)), skip restore — text may remain in clipboard!")
                return
            }
            if let saved = saved {
                pb.clearContents()
                pb.setString(saved, forType: .string)
                CrashLogger.log("[TextOutput] Clipboard restored to original content")
            } else {
                CrashLogger.log("[TextOutput] No original clipboard to restore")
            }
        }
    }
}
