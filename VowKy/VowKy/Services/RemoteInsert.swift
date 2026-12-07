import Foundation
import AppKit
import ApplicationServices

/// 隔着远程桌面听写：把识别出的字交给远端那台 Mac 上的 VowKy，由它在远端本机打到光标处。
///
/// 为什么不在本机合成按键：macOS 屏幕共享只转发真键盘，程序合成的按键（⌘V、Unicode 字符，
/// 不论发到 HID、会话还是直接发给它的进程）一律不转发，它的「粘贴」「发送剪贴板」菜单在连接中也是灰的
/// （2026-12-07 MacBook 26.5 → Mac Studio 27.2 实测）。所以字走 ssh：本机 `ssh <主机> osascript`
/// 在远端发分布式通知，远端开了接收的 VowKy 收到后按它本机的出字方式打出来。
///
/// 两头的设置（偏好，暂无界面）：
/// - 发送端 `remoteInsert.sshHosts`：ssh 主机名或别名，逗号分隔、按顺序试（如 "studio,studio-ts"）；
///   空 = 不发送，字放进剪贴板、提示音一声，用户手按 ⌘V（真按键时屏幕共享会先把剪贴板送过去再粘）。
/// - 接收端 `remoteInsert.receive`：true 才接收。默认关：开着时本机任何程序都能经这条通知往前台打字。
enum RemoteInsert {
    static let notificationName = Notification.Name("com.vowky.remoteInsert")
    static let hostsKey = "remoteInsert.sshHosts"
    static let receiveKey = "remoteInsert.receive"

    /// 远程桌面查看器：前台是它们时，字要落在远端那台电脑的光标处。
    static let viewerBundleIDs: Set<String> = ["com.apple.ScreenSharing"]

    /// 只有键盘焦点在「远控画面」上才算远程的查看器（网易 UU 远程、RustDesk）。它们的设备列表、设置页和远控窗口
    /// 用的是同一个程序，在那些它自己的界面里听写照旧本机出字。怎么分见 `isRemoteView(_:)`。
    /// 合成按键打进它们的远控画面不会变成远端的字（MacBook 实测，strategy=typing 时字没到 Studio：
    /// UU 2026-12-07；RustDesk 1.5.3 2026-12-07、12-08 共 6 句）。
    static let focusGatedViewerBundleIDs: Set<String> = ["com.netease.uuremote", "com.carriez.rustdesk"]

    static func isViewer(_ bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        return viewerBundleIDs.contains(bundleId) || focusGatedViewerBundleIDs.contains(bundleId)
    }

    /// 前台查看器里键盘焦点元素的结构特征：只有角色、子角色、标识、尺寸，不读任何文字内容（值、标题、说明都不读）。
    struct FocusProbe: Equatable {
        var role: String?
        var subrole: String?
        var identifier: String?
        var size: CGSize?
        var windowRole: String?
        var windowSubrole: String?
        var windowIdentifier: String?
        var windowSize: CGSize?
        /// 读焦点元素失败时的辅助功能错误码（没权限、对方不回应等）；读到了为 nil。
        var axError: Int32?
    }

    /// 本机文字输入框的角色／子角色（文本框、文本区、组合框、搜索框、密码框）。
    static let localTextInputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let localTextInputSubroles: Set<String> = ["AXSearchField", "AXSecureTextField"]

    /// 焦点在不在远控画面上（UU 远程、RustDesk 这类查看器用）。
    ///
    /// 判法：焦点是本机文字输入框、且没铺满所在窗口（不到窗口面积一半）→ 它自己的界面（设备列表的搜索框、登录和设置页的输入框），
    /// 本机出字；其余（远控画面的绘制视图、自绘页签、按钮、窗口本身）→ 远控画面，走远端。
    /// - 为什么看焦点元素、不看窗口：设备列表窗口和远控窗口同属一个进程，系统窗口清单里标题都是空串，窗口层面分不出；
    ///   而在它自己的界面里，听写只有焦点在输入框时才有去处，所以「焦点是不是本机输入框」正好就是要的分界。
    /// - 为什么铺满窗口的输入框也算远控画面：远控视图为了接中文输入法，可能把自己报成文本区，但它占满整个窗口，本机输入框不会。
    /// - 读不到焦点（没辅助功能权限、对方没回应）按远控画面算：用户在 UU 里听写绝大多数是对着远端；判错到远端，
    ///   字只是出在远端当前光标处（VowKy 不替用户按回车）；判错到本机，合成按键进了远控画面不被转发，字就丢了。
    static func isRemoteView(_ focus: FocusProbe?) -> Bool {
        guard let focus, focus.axError == nil, let role = focus.role else { return true }
        let isTextInput = localTextInputRoles.contains(role)
            || localTextInputSubroles.contains(focus.subrole ?? "")
        guard isTextInput else { return true }
        if let s = focus.size, let w = focus.windowSize, w.width > 0, w.height > 0,
           s.width * s.height >= w.width * w.height * 0.5 {
            return true
        }
        return false
    }

    /// 读前台程序的键盘焦点元素（辅助功能接口）。每次读最多等 0.25 秒，对方卡住也不拖住出字。
    static func probeFocus(pid: pid_t) -> FocusProbe {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref)
        guard err == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return FocusProbe(axError: err == .success ? AXError.noValue.rawValue : err.rawValue)
        }
        let el = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 0.25)
        var probe = FocusProbe(role: axString(el, kAXRoleAttribute),
                               subrole: axString(el, kAXSubroleAttribute),
                               identifier: axString(el, kAXIdentifierAttribute),
                               size: axSize(el))
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef) == .success,
           let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            let win = winRef as! AXUIElement
            AXUIElementSetMessagingTimeout(win, 0.25)
            probe.windowRole = axString(win, kAXRoleAttribute)
            probe.windowSubrole = axString(win, kAXSubroleAttribute)
            probe.windowIdentifier = axString(win, kAXIdentifierAttribute)
            probe.windowSize = axSize(win)
        }
        return probe
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private static func axSize(_ el: AXUIElement) -> CGSize? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &v) == .success,
              let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(v as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// 出字判定留证据的那一行：只记结构特征和结论，不记用户的字和窗口里的文本。
    static func gateLogLine(bundleId: String, focus: FocusProbe?, strategy: String) -> String {
        func s(_ v: String?) -> String { (v?.isEmpty == false) ? v! : "-" }
        func sz(_ v: CGSize?) -> String { v.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-" }
        guard focusGatedViewerBundleIDs.contains(bundleId) else {
            return "[TextOutput] viewerGate: app=\(bundleId) rule=bundle -> \(strategy)"
        }
        guard let f = focus else {
            return "[TextOutput] viewerGate: app=\(bundleId) rule=focus focus=none -> \(strategy)"
        }
        return "[TextOutput] viewerGate: app=\(bundleId) rule=focus role=\(s(f.role)) subrole=\(s(f.subrole)) id=\(s(f.identifier)) size=\(sz(f.size))"
            + " win=\(s(f.windowRole))/\(s(f.windowSubrole)) winId=\(s(f.windowIdentifier)) winSize=\(sz(f.windowSize))"
            + " axErr=\(f.axError.map { "\($0)" } ?? "-") remoteView=\(isRemoteView(f)) -> \(strategy)"
    }

    /// 每台主机最多等这么久（连不上、远端卡住都算失败，换下一台）。
    static let perHostTimeout: TimeInterval = 8

    static func configuredHosts(_ defaults: UserDefaults = .standard) -> [String] {
        (defaults.string(forKey: hostsKey) ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func isReceiveEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: receiveKey)
    }

    /// 远端执行的 JXA：从标准输入读字（UTF-8），发分布式通知。字只走标准输入，不拼进命令行。
    /// 通知名可换只为单测（单测不能发真名字，否则本机开着接收的 VowKy 会把测试字打进前台程序）。
    static func remoteScript(notification: String = notificationName.rawValue) -> String {
        #"ObjC.import("Foundation");var d=$.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;var s=$.NSString.alloc.initWithDataEncoding(d,4);$.NSDistributedNotificationCenter.defaultCenter.postNotificationNameObjectUserInfoDeliverImmediately(""# + notification + #"",$(),$({text:s}),true);"#
    }

    /// ssh 的参数。远端命令整段用单引号包住交给远端 shell（脚本里只有双引号，没有单引号）。
    static func sshArguments(host: String) -> [String] {
        ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "--", host,
         "/usr/bin/osascript -l JavaScript -e '\(remoteScript())'"]
    }

    /// 按顺序试各台主机，有一台成功就停。返回成功的主机名；都失败返回 nil。在后台线程跑，不卡主线程。
    static func send(_ text: String, hosts: [String]) async -> String? {
        for host in hosts {
            let ok = await runSSH(host: host, text: text)
            CrashLogger.log("[RemoteInsert] send host=\(host) ok=\(ok) chars=\(text.count)")
            if ok { return host }
        }
        return nil
    }

    private static func runSSH(host: String, text: String) async -> Bool {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                p.arguments = sshArguments(host: host)
                let input = Pipe(), errPipe = Pipe()
                p.standardInput = input
                p.standardOutput = FileHandle.nullDevice
                p.standardError = errPipe
                do { try p.run() } catch {
                    CrashLogger.log("[RemoteInsert] ssh launch failed: \(error.localizedDescription)")
                    cont.resume(returning: false); return
                }
                input.fileHandleForWriting.write(Data(text.utf8))
                try? input.fileHandleForWriting.close()
                let deadline = Date().addingTimeInterval(perHostTimeout)
                while p.isRunning && Date() < deadline { usleep(20_000) }
                if p.isRunning {
                    p.terminate()
                    CrashLogger.log("[RemoteInsert] ssh host=\(host) timed out")
                    cont.resume(returning: false); return
                }
                if p.terminationStatus != 0 {
                    let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    CrashLogger.log("[RemoteInsert] ssh host=\(host) exit=\(p.terminationStatus) err=\(err.prefix(200))")
                }
                cont.resume(returning: p.terminationStatus == 0)
            }
        }
    }
}
