import Foundation
import CoreGraphics
import AppKit

final class TextOutputService {

    /// 合成按键真正发出去的那一步。缺省发进系统事件流；单测换成记录器，核粘贴实际发出了哪些事件。
    private let poster: (CGEvent) -> Void
    /// 粘贴那组按键怎么建。单测换成建不出来的，核「没粘贴就不说粘贴了」。
    private let pasteEventMaker: (CGEventSource?) -> [CGEvent]?

    init(poster: ((CGEvent) -> Void)? = nil, pasteEventMaker: ((CGEventSource?) -> [CGEvent]?)? = nil) {
        self.poster = poster ?? Self.postToSystem
        self.pasteEventMaker = pasteEventMaker ?? Self.makePasteEvents
    }

    /// 自己合成的 ⌘V 上的记号（写在事件的 eventSourceUserData 里，"VowKyV"）。快捷键监听见到它就放过：
    /// 把听写快捷键设成单独一个 ⌘ 的人，不能每次粘贴都被当成又按了一次快捷键。
    static let syntheticEventTag: Int64 = 0x566F_774B_7956

    static func isOwnSyntheticEvent(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == syntheticEventTag
    }

    /// 出字方式，按前台程序选（见 `strategy(bundleId:isElectron:focus:)`）。
    enum Strategy: Equatable {
        /// 原生 App：CGEvent 合成 Unicode 按键，不碰剪贴板。
        case typing
        /// Electron/Chromium：剪贴板 + ⌘V（合成 Unicode 按键在 Chromium 里会重字）。
        case clipboardPaste
        /// 远程桌面查看器（UU 远程、RustDesk 只算焦点在远控画面时）：字交给远端那台 Mac 打（见 `RemoteInsert`）。
        case remote
    }

    /// 出字结果。本机出字恒为 .done（目标程序最后显示没有，这里看不到）；远程出字没拿到对方「已打字」的回执为 .failed，
    /// message 是浮窗里写明卡在哪一环的那句话（字已放进剪贴板）。
    /// .expired：别的 Mac 转来的字，轮到发按键时已过它的最晚开始时刻，没打（只有 `Source.forwarded` 带时限时会有）。
    enum InsertResult: Equatable {
        case done
        case failed(message: String?)
        case expired
    }

    /// 字从哪来。
    enum Source: Equatable {
        /// 本机听写。
        case local
        /// 别的 Mac 经 ssh 转来的（`RemoteInsertReceiver`）；startBy = 最晚开始打的时刻（旧发送端不带）。
        case forwarded(startBy: Date?)
    }

    /// `remoteEnabled`：本机设置过远端主机（`RemoteInsert.configuredHosts` 非空）。没设置就不走远程，查看器在前台时也照旧本机出字，
    /// 和没有远程出字这套功能时一模一样。
    /// `focus`：前台键盘焦点元素的结构特征，只对 UU 远程、RustDesk 这类「只有远控画面才算远程」的查看器有用（见 `RemoteInsert.isRemoteView`）。
    static func strategy(bundleId: String?, isElectron: Bool, remoteEnabled: Bool,
                         focus: RemoteInsert.FocusProbe? = nil) -> Strategy {
        if remoteEnabled, let bundleId {
            if RemoteInsert.viewerBundleIDs.contains(bundleId) { return .remote }
            if RemoteInsert.focusGatedViewerBundleIDs.contains(bundleId), RemoteInsert.isRemoteView(focus) { return .remote }
        }
        return isElectron ? .clipboardPaste : .typing
    }

    /// Insert text at the current cursor position（出字方式见 `Strategy`）.
    /// Uses clipboard paste for Electron apps (CGEvent causes duplication in Chromium),
    /// and CGEvent keyboard simulation for native macOS apps.
    /// CGEvent 分支先等用户松开停止快捷键的修饰键（最多 0.5 s），防止合成按键继承 ⌘ 变成「a」。
    /// 转来的字（`Source.forwarded`）：前台若又是远控画面，本机没设置远端主机就打不出去（合成按键进不了远控画面），
    /// 回 .failed 由发送端放剪贴板兜底，不假装打了；等修饰键松开之后已过最晚开始时刻的，回 .expired 不打。
    @MainActor
    @discardableResult
    func insertText(_ text: String, copyToClipboard: Bool = false, source: Source = .local) async -> InsertResult {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? "unknown"
        let bundleId = frontApp?.bundleIdentifier ?? "unknown"
        let isElectron = isFrontmostElectron()
        // 远程出字只在设置过远端主机的电脑上启用；没设置的连焦点都不探测（转来的字除外，要认出远控画面好如实回「没打」）
        let hosts = RemoteInsert.configuredHosts()
        let recognizeRemoteView = !hosts.isEmpty || source != .local
        var focus: RemoteInsert.FocusProbe?
        if recognizeRemoteView, let frontApp, RemoteInsert.focusGatedViewerBundleIDs.contains(bundleId) {
            focus = RemoteInsert.probeFocus(pid: frontApp.processIdentifier)
        }
        let strategy = Self.strategy(bundleId: frontApp?.bundleIdentifier, isElectron: isElectron,
                                     remoteEnabled: recognizeRemoteView, focus: focus)
        CrashLogger.log("[TextOutput] insertText: copyToClipboard=\(copyToClipboard), app=\(appName)(\(bundleId)), isElectron=\(isElectron), strategy=\(strategy)")
        if recognizeRemoteView, RemoteInsert.isViewer(frontApp?.bundleIdentifier) {
            CrashLogger.log(RemoteInsert.gateLogLine(bundleId: bundleId, focus: focus, strategy: "\(strategy)"))
        }
        print("[VowKy][TextOutput] insertText() called with \(text.count) chars, copyToClipboard: \(copyToClipboard)")
        if strategy == .remote {
            guard !hosts.isEmpty else {
                CrashLogger.log("[TextOutput] remote view in front, no remote host here: not typed")
                return .failed(message: nil)
            }
            return await insertRemotely(text, hosts: hosts, copyToClipboard: copyToClipboard)
        } else if strategy == .clipboardPaste {
            print("[VowKy][TextOutput] Electron app detected, using clipboard strategy")
            // 没粘贴成就如实说没打：转来的字，发送端据此把字放进它的剪贴板兜底
            guard insertViaClipboard(text, keepInClipboard: copyToClipboard) else { return .failed(message: nil) }
        } else {
            let wait = await ModifierReleaseWaiter.wait()
            CrashLogger.log("[TextOutput] modifiers before insert: initial=0x\(String(wait.initialFlags, radix: 16)) final=0x\(String(wait.finalFlags, radix: 16)) waited=\(wait.waitedMs)ms released=\(wait.released)")
            // 转来的字：等修饰键这段主线程可能被占住，发按键前再看一次时限（发送端过了时限就报没应答、字进了剪贴板）
            if Self.forwardedTooLate(source) {
                CrashLogger.log("[TextOutput] forwarded text past its start deadline after modifier wait: not typed")
                return .expired
            }
            insertViaCGEvent(text)
            if copyToClipboard {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                CrashLogger.log("[TextOutput] Copied to clipboard (user setting ON)")
            }
        }
        print("[VowKy][TextOutput] Text inserted (\(text.utf16.count) chars)")
        return .done
    }

    /// 转来的字已过最晚开始时刻（本机听写、旧发送端不带时限的字恒为 false）。
    static func forwardedTooLate(_ source: Source, now: Date = Date()) -> Bool {
        guard case .forwarded(let startBy?) = source else { return false }
        return now > startBy
    }

    // MARK: - Private

    /// 交给远端 Mac 打，成功只认远端 VowKy「已打字」的回执（见 `RemoteInsert`）。没拿到回执，就把字放进本机剪贴板、
    /// 提示音一声，浮窗写明卡在哪一环，用户手按 ⌘V（真按键时屏幕共享会先把本机剪贴板送到远端再粘贴）。这一路不还原剪贴板。
    @MainActor
    private func insertRemotely(_ text: String, hosts: [String], copyToClipboard: Bool) async -> InsertResult {
        let outcome = await RemoteInsert.send(text, hosts: hosts)
        if case .typed = outcome {
            CrashLogger.log("[TextOutput] remote: \(outcome.logDescription), receiver confirmed")
            if copyToClipboard {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
            }
            return .done
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        NSSound.beep()
        CrashLogger.log("[TextOutput] remote: \(outcome.logDescription), text left in clipboard for manual ⌘V")
        return .failed(message: RemoteInsert.failureMessage(outcome, hosts: hosts))
    }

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

    private func post(_ event: CGEvent?) {
        guard let event else { return }
        poster(event)
    }

    /// 合成按键的出口。单测宿主里只发给本进程，不进系统事件流（理由见 TestHostSandbox）；生产照旧。
    private static func postToSystem(_ event: CGEvent) {
        if TestHostSandbox.isActive {
            event.postToPid(ProcessInfo.processInfo.processIdentifier)
        } else {
            event.post(tap: .cghidEventTap)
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

    static let commandKeyCode: CGKeyCode = 0x37 // 左 ⌘
    static let vKeyCode: CGKeyCode = 0x09

    /// 粘贴用的一组合成按键，照人手按 ⌘V 的样子有始有终：⌘ 按下、V 按下、V 松开、⌘ 松开（最后这下显式清空 flags）。
    /// 只发带 ⌘ 标记的 V 两下时，系统会据标记把左 ⌘ 记成按下，却再也等不到它松开：有真键盘鼠标的电脑下一次真按键就冲掉了，
    /// 没接任何输入设备的 Mac（远程出字的接收端）两层修饰键状态一直停在 ⌘，点哪都成了 ⌘+点击（2026-12-14 Studio 实测）。
    /// 四下有一下建不出来就整组不要（返回 nil），免得发了 ⌘ 按下却没有松开。
    static func makePasteEvents(source: CGEventSource?) -> [CGEvent]? {
        func key(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
            return event
        }
        guard let commandDown = key(commandKeyCode, down: true, flags: .maskCommand),
              let vDown = key(vKeyCode, down: true, flags: .maskCommand),
              let vUp = key(vKeyCode, down: false, flags: .maskCommand),
              let commandUp = key(commandKeyCode, down: false, flags: []) else { return nil }
        return [commandDown, vDown, vUp, commandUp]
    }

    /// Insert text via clipboard paste (Cmd+V). Saves and restores original clipboard content.
    /// Used for Electron/Chromium apps where CGEvent Unicode simulation causes duplication.
    /// 不是 private：单测直接调它、经 `poster` 记下实际发出的事件。返回 false = 什么都没发。
    @discardableResult
    func insertViaClipboard(_ text: String, keepInClipboard: Bool = false) -> Bool {
        // 先把 ⌘V 这组事件建好：建不出来就什么都不发、剪贴板也不碰（字在历史记录里）
        guard let events = pasteEventMaker(CGEventSource(stateID: .hidSystemState)) else {
            CrashLogger.log("[TextOutput] Electron path: could not create ⌘V events, nothing posted, clipboard untouched")
            return false
        }
        let pb = NSPasteboard.general
        let saved = pb.string(forType: .string)

        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeCountAfterSet = pb.changeCount

        events.forEach(post)
        // 发完稍后记一笔系统里还亮着的修饰键（两层的标记和左 ⌘ 按下表，正常应为 none），⌘ 再卡住时日志里直接看得到
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            let hid = CGEventSource.flagsState(.hidSystemState), combined = CGEventSource.flagsState(.combinedSessionState)
            let left = hid.union(combined).intersection(ModifierReleaseWaiter.relevant)
            let commandDown = [CGEventSourceStateID.hidSystemState, .combinedSessionState]
                .contains { CGEventSource.keyState($0, key: Self.commandKeyCode) }
            let still = !left.isEmpty || commandDown
            CrashLogger.log("[TextOutput] Electron path: modifiers 0.2s after ⌘V \(still ? "STILL SET" : "none") hid=0x\(String(hid.rawValue, radix: 16)) combined=0x\(String(combined.rawValue, radix: 16)) leftCommandDown=\(commandDown)")
        }

        // If keepInClipboard is true, skip restoring — let user paste again elsewhere
        guard !keepInClipboard else {
            CrashLogger.log("[TextOutput] Electron path: keepInClipboard=true, skip restore")
            return true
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
        return true
    }
}
