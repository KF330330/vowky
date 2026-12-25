import Foundation
import AppKit
import ApplicationServices

/// 隔着远程桌面听写：把识别出的字交给远端那台 Mac 上的 VowKy，由它在远端本机打到光标处。
///
/// 为什么不在本机合成按键：macOS 屏幕共享只转发真键盘，程序合成的按键（⌘V、Unicode 字符，
/// 不论发到 HID、会话还是直接发给它的进程）一律不转发，它的「粘贴」「发送剪贴板」菜单在连接中也是灰的
/// （2026-12-07 MacBook 26.5 → Mac Studio 27.2 实测）。所以字走 ssh：本机 `ssh <主机> osascript`
/// 在远端发分布式通知，远端开了接收的 VowKy 收到后按它本机的出字方式打出来。
/// （打字必须由远端图形会话里的 VowKy 来做：从 ssh 会话起的进程没有辅助功能权限。）
///
/// 成功只认接收端的回执：通知发出去不算数（2026-12-11 远端 VowKy 退出后，字发过去没人接，这头照样记成功，字悄悄丢了）。
/// 两头的约定：
/// - 发送端每句给一个编号，远端脚本（`remoteScript`）带着编号和「最晚开始打的时刻」发通知，等接收端回执，
///   最后一行输出结论（`parseReply`）；ssh 退出码 255 = 连不上。
/// - 远端脚本先打一行就绪（`readyLine`），发送端这时才把字连同「这次 ssh 到看见就绪花了多久」送过去（`scriptInput`），
///   远端从打就绪行那一刻起、扣掉这段计时：时限按发送端开始发算，不受建连和送字快慢影响（只会偏早），两台的钟也不用对。
/// - 接收端（`RemoteInsertReceiver`）打完回执 ok，打不了回执失败和原因；同一编号只打一次，重复的照第一次的结果再回。
/// - 远端 VowKy 不在：远端脚本按路径把它拉起来，同一编号补发到它回执或到时限；它在却没回执，一律不补发（它可能已经打了）。
/// - 旧接收端不认编号、不回执，照旧打字：新发送端算它没应答；旧发送端不带编号，新接收端照旧打、不回执。
///
/// 两头的设置（偏好，暂无界面）：
/// - 发送端 `remoteInsert.sshHosts`：ssh 主机名或别名，逗号分隔、按顺序试（如 "studio,studio-ts"）。
///   这也是整套远程出字的开关：空（默认）= 不启用，查看器在前台时照旧本机出字，和没有这套功能时一模一样
///   （`TextOutputService.strategy` 的 `remoteEnabled`）。
/// - 接收端 `remoteInsert.receive`：true 才接收，默认关。开着时本机任何程序都能经这条通知、借 VowKy 的辅助功能授权往前台打字，
///   所以只认系统级设置（/Library/Preferences，要管理员密码才写得进去）：
///   `sudo defaults write /Library/Preferences/com.vowky.app remoteInsert.receive -bool true`。
///   写在用户自己偏好里的不算数：那里任何程序都能改，等于谁都能替用户打开。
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

    static func configuredHosts(_ defaults: UserDefaults = .standard) -> [String] {
        (defaults.string(forKey: hostsKey) ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func isReceiveEnabled(systemValue: (String) -> Any? = RemoteInsert.systemPreference) -> Bool {
        systemValue(receiveKey) as? Bool ?? false
    }

    /// 只读 /Library/Preferences/com.vowky.app.plist，不看用户自己的偏好。
    static func systemPreference(_ key: String) -> Any? {
        CFPreferencesCopyValue(key as CFString, "com.vowky.app" as CFString, kCFPreferencesAnyUser, kCFPreferencesCurrentHost)
    }

    // MARK: - 回执

    /// 接收端的回执：userInfo = id（发送端给的编号）、ok（"1" 已执行打字 / "0" 没打）、reason（没打的原因，见 `RemoteInsertReceiver.Reason`）。
    static let ackNotificationName = Notification.Name("com.vowky.remoteInsert.ack")

    // MARK: - 发送端

    /// 一句话从开始发到有结论最多等这么久：几台主机、拉起、补发全算在内。
    static let sentenceBudget: TimeInterval = 8
    /// 远端 VowKy 不在时，拉起加补发最晚到开始发之后这么久；超了就不再自动打（用户可能已换了输入框，迟到的字会打错地方）。
    static let relaunchBudget: TimeInterval = 5
    /// 交给远端的时限要扣掉的余量：把字送过去、把结论传回来、收场（建连和起 osascript 的耗时另外按实测扣，见 `runCommand`）。
    static let sshMargin: TimeInterval = 0.4
    /// 剩下不到这么久就不再试下一台主机。
    static let minHostAttempt: TimeInterval = 2

    /// 远端脚本里除了字以外的参数：都是代码里定的，不含用户内容。单测换通知名、路径和拉起命令，不碰真的 VowKy
    /// （单测不能发真名字的通知，否则本机开着接收的 VowKy 会把测试字打进前台程序）。
    struct ScriptConfig: Equatable {
        var notification = RemoteInsert.notificationName.rawValue
        var ack = RemoteInsert.ackNotificationName.rawValue
        /// 「远端 VowKy 在不在」只认从这个路径起的进程：远端可能还登记着同一应用标识的调试版，不能按名字或标识认。
        var executable = "/Applications/VowKy.app/Contents/MacOS/VowKy"
        /// 别处的 VowKy（调试版）在跑、正式版不在时，不拉起也不补发：调试版可能已经把这句打了（旧版打了也不回执）。
        var otherCopySuffix = "/VowKy.app/Contents/MacOS/VowKy"
        /// 远端 VowKy 不在时这样拉起：按路径开；-g 不抢前台，字要打进用户原来的输入框。
        var launch = ["/usr/bin/open", "-g", "/Applications/VowKy.app"]
        /// 远端 VowKy 在：发出后这么久之内它得开始打，过了它就不打（回 expired）。正常几十毫秒就打完了。
        var presentWindow: TimeInterval = 3
        /// 开始打到打完、回执传回来的余量（打字前最多等 0.5 秒修饰键松开）。
        var typingGrace: TimeInterval = 1
        /// 拉起后每隔这么久用同一编号再发一次（接收端按编号去重），它一注册好接收就能收到，不靠固定睡眠。
        var repostInterval: TimeInterval = 0.25
    }

    /// 远端执行的 JXA。字从标准输入读（UTF-8），不拼进命令行。
    /// 1. ps 看从 `executable` 起的进程在不在（按完整路径比）。
    /// 2. 在：发一次（带编号和最晚开始打的时刻 = 发出后 presentWindow，总时限封顶），等回执；没回执就是没应答，不补发——它在，可能已经打了。
    /// 3. 不在、也没有别处的 VowKy 在跑：拉起，用同一编号每隔一会儿再发，直到回执或到时限。拉起前它不在，之前没人打过，补发不会重。
    /// 0. 先打就绪行，再读标准输入：字、NUL、发送端到看见就绪行花掉的秒数（见 `scriptInput`）。
    /// 最后一行输出结论（osascript 把脚本最后一个表达式的值打到标准输出）：
    /// `vowky-remote-insert ok|ok relaunched|fail <原因>|noack <原因> ms=<远端耗时>`，见 `parseReply`。
    /// `budget`：从这次 ssh 起跑算最多等多久；`relaunchBudget`：拉起加补发最晚到这次 ssh 起跑后多久（秒）。
    /// 这两个时限远端从打出就绪行那一刻起算、扣掉发送端看见它时已花掉的秒数：就绪行传回来的那段只会让时限偏早，
    /// 字送过来路上卡多久都不会让时限往后拖。presentWindow 是留给接收端开始打的，从发出通知起算。
    /// 注意 JXA 会把名叫 `run` 的函数当入口在脚本跑完后再调一次，脚本里不能有这个名字。
    static func remoteScript(id: String, budget: TimeInterval, relaunchBudget: TimeInterval,
                             config: ScriptConfig = ScriptConfig()) -> String {
        let params: [String: Any] = [
            "id": id, "notification": config.notification, "ack": config.ack,
            "executable": config.executable, "otherCopySuffix": config.otherCopySuffix, "launch": config.launch,
            "ready": readyLine, "budget": budget, "relaunchBudget": min(relaunchBudget, budget),
            "presentWindow": config.presentWindow, "typingGrace": config.typingGrace,
            "repostInterval": config.repostInterval,
        ]
        let data = try? JSONSerialization.data(withJSONObject: params, options: [.sortedKeys, .withoutEscapingSlashes])
        let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return #"ObjC.import("Foundation");var C="# + json + ";\n" + scriptBody
    }

    private static let scriptBody = #"""
        function now(){return $.NSDate.date.timeIntervalSince1970;}
        var t0=now();
        $.NSFileHandle.fileHandleWithStandardOutput.writeData($(C.ready+"\n").dataUsingEncoding(4));
        var raw=ObjC.unwrap($.NSString.alloc.initWithDataEncoding($.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile,4))||"";
        var cut=raw.lastIndexOf("\u0000"),text=cut<0?raw:raw.slice(0,cut);
        var used=cut<0?0:Math.max(0,parseFloat(raw.slice(cut+1))||0);
        var budget=C.budget-used,relaunchBudget=Math.min(C.relaunchBudget-used,budget);
        var center=$.NSDistributedNotificationCenter.defaultCenter;
        var reply=null;
        ObjC.registerSubclass({name:"VowKyRemoteInsertAck",methods:{"ack:":{types:["void",["id"]],implementation:function(n){
        try{var u=n.userInfo;if(ObjC.unwrap(u.objectForKey("id"))!==C.id)return;
        reply={ok:ObjC.unwrap(u.objectForKey("ok"))==="1",why:String(ObjC.unwrap(u.objectForKey("reason"))||"-")};}catch(e){}}}}});
        var observer=$.VowKyRemoteInsertAck.alloc.init;
        center.addObserverSelectorNameObject(observer,"ack:",C.ack,$());
        function post(deadline){center.postNotificationNameObjectUserInfoDeliverImmediately(C.notification,$(),$({text:text,id:C.id,deadline:deadline}),true);}
        function pump(until){var loop=$.NSRunLoop.currentRunLoop;while(reply===null&&now()<until){loop.runModeBeforeDate($.NSDefaultRunLoopMode,$.NSDate.dateWithTimeIntervalSinceNow(Math.max(0.01,Math.min(0.05,until-now()))));}}
        function spawn(argv,capture){var t=$.NSTask.alloc.init;t.launchPath=argv[0];t.arguments=$(argv.slice(1));
        var p=$.NSPipe.pipe,none=$.NSFileHandle.fileHandleWithNullDevice;t.standardInput=none;t.standardOutput=capture?p:none;t.standardError=none;t.launch;
        var out=capture?ObjC.unwrap($.NSString.alloc.initWithDataEncoding(p.fileHandleForReading.readDataToEndOfFile,4)):"";t.waitUntilExit;return{code:t.terminationStatus,out:out};}
        function answer(ok){return reply===null?null:(reply.ok?ok:"fail "+reply.why);}
        var r;
        try{var ps=spawn(["/bin/ps","-xo","comm="],true),mine=false,other=false;
        ps.out.split("\n").forEach(function(l){l=l.trim();if(l===C.executable)mine=true;else if(C.otherCopySuffix&&l.endsWith(C.otherCopySuffix))other=true;});
        if(ps.code!==0)r="noack ps-failed";
        else if(mine){var dl=Math.min(now()+C.presentWindow,t0+budget-C.typingGrace);post(dl);pump(dl+C.typingGrace);r=answer("ok")||"noack present";}
        else if(other)r="noack other-copy";
        else{var launched=false;try{launched=spawn(C.launch,false).code===0;}catch(e){}
        if(!launched)r="noack launch-failed";
        else{var last=t0+relaunchBudget-C.typingGrace;while(reply===null&&now()<last){post(last);pump(Math.min(last,now()+C.repostInterval));}
        pump(t0+relaunchBudget);r=answer("ok relaunched")||"noack launched-late";}}}
        catch(e){r="noack script-error";}
        "vowky-remote-insert "+r+" ms="+Math.round((now()-t0)*1000);
        """#

    /// ssh 的参数。远端命令交给远端 shell，脚本整段用单引号包住（脚本里的单引号转成 '\''，正常没有）。
    static func sshArguments(host: String, script: String) -> [String] {
        let quoted = "'" + script.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        return ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "--", host,
                "/usr/bin/osascript -l JavaScript -e " + quoted]
    }

    /// 远端脚本的结论。
    enum Reply: Equatable {
        /// 接收端回执已执行打字；relaunched = 它原先不在，拉起后补发的。
        case typed(relaunched: Bool)
        /// 接收端回了「打不了」（原因见 `RemoteInsertReceiver.Reason`）。
        case refused(String)
        /// 没拿到回执：在但不接（接收开关关着、旧版不回执、卡住）、拉起失败或太晚、别处的 VowKy 在跑、远端脚本出错；
        /// 也包括接收端回 expired（轮到它时已过最晚开始时刻，没打）。
        case noAnswer(String)
    }

    static let replyPrefix = "vowky-remote-insert "

    /// 从远端标准输出里认结论：取最后一行以 `replyPrefix` 开头的（远端 shell 启动时可能先打别的）。原因只留字母数字和连字符。
    static func parseReply(_ stdout: String) -> Reply? {
        guard let line = stdout.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(replyPrefix) }) else { return nil }
        let words = line.dropFirst(replyPrefix.count).split(separator: " ")
            .filter { !$0.hasPrefix("ms=") }
            .map { String($0.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) }
        let detail = words.count > 1 ? words[1] : "-"
        switch words.first {
        case "ok": return .typed(relaunched: detail == "relaunched")
        case "fail": return detail == RemoteInsertReceiver.Reason.expired.rawValue ? .noAnswer(detail) : .refused(detail)
        case "noack": return .noAnswer(detail)
        default: return nil
        }
    }

    /// 一句话送到了哪一步。
    enum Outcome: Equatable {
        /// 接收端确认已执行打字（目标程序最后有没有显示出来看不到，这一层不承诺）。
        case typed(host: String, relaunched: Bool)
        /// 所有主机都连不上（或时间用完，没再试下一台）。
        case unreachable
        /// 连上了，没拿到「已打字」的回执（细分见 `Reply.noAnswer`）。
        case noAnswer(host: String, detail: String)
        /// 接收端回了「打不了」。
        case refused(host: String, detail: String)

        var logDescription: String {
            switch self {
            case .typed(let host, let relaunched): return "typed via \(host)\(relaunched ? " after relaunch" : "")"
            case .unreachable: return "unreachable"
            case .noAnswer(let host, let detail): return "no answer from \(host) (\(detail))"
            case .refused(let host, let detail): return "refused by \(host) (\(detail))"
            }
        }
    }

    /// 没送到时浮窗里那句话，写明卡在哪一环；送到了为 nil。`hosts`：连不上时列出试过的主机。
    @MainActor
    static func failureMessage(_ outcome: Outcome, hosts: [String]) -> String? {
        switch outcome {
        case .typed: return nil
        case .unreachable: return L("remoteInsert.error.unreachable", hosts.joined(separator: "/"))
        case .noAnswer(let host, _): return L("remoteInsert.error.noAnswer", host)
        case .refused(let host, _): return L("remoteInsert.error.refused", host)
        }
    }

    /// 跑一次 ssh 的结果。status 255 = ssh 自己没连上（远端命令的退出码原样透传，osascript 不会给 255）。
    struct SSHResult: Equatable {
        var status: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
    }

    typealias SSHRunner = (_ host: String, _ arguments: [String], _ text: String, _ timeout: TimeInterval) async -> SSHResult

    /// 按顺序试各台主机，连不上才换下一台；连上了就以那台的结论为准（几个地址通常是同一台机器，
    /// 换地址再发只会撞上同一个接收端——即使发了，同一编号它也只打一次）。
    /// 全程不超过 `sentenceBudget`；在后台线程跑 ssh，不卡主线程。日志只记字数、编号前 8 位和结论，不记字。
    static func send(_ text: String, hosts: [String], id: String = UUID().uuidString,
                     config: ScriptConfig = ScriptConfig(),
                     now: () -> Date = Date.init,
                     run: SSHRunner = RemoteInsert.runSSH) async -> Outcome {
        let start = now()
        let tag = String(id.prefix(8))
        for host in hosts {
            let elapsed = now().timeIntervalSince(start)
            let remaining = sentenceBudget - elapsed
            guard remaining >= minHostAttempt else {
                CrashLogger.log("[RemoteInsert] send id=\(tag) host=\(host) skipped: \(Int(elapsed * 1000))ms already used")
                break
            }
            let script = remoteScript(id: id, budget: remaining - sshMargin,
                                      relaunchBudget: relaunchBudget - elapsed - sshMargin, config: config)
            let result = await run(host, sshArguments(host: host, script: script), text, remaining)
            let ms = Int(now().timeIntervalSince(start) * 1000)
            if result.timedOut || result.status == 255 {
                CrashLogger.log("[RemoteInsert] send id=\(tag) host=\(host) unreachable exit=\(result.status) timedOut=\(result.timedOut) ms=\(ms) chars=\(text.count) err=\(result.stderr.prefix(200))")
                continue
            }
            guard let reply = parseReply(result.stdout) else {
                CrashLogger.log("[RemoteInsert] send id=\(tag) host=\(host) no reply exit=\(result.status) ms=\(ms) chars=\(text.count) err=\(result.stderr.prefix(200))")
                return .noAnswer(host: host, detail: "exit\(result.status)")
            }
            CrashLogger.log("[RemoteInsert] send id=\(tag) host=\(host) reply=\(reply) ms=\(ms) chars=\(text.count)")
            switch reply {
            case .typed(let relaunched): return .typed(host: host, relaunched: relaunched)
            case .refused(let why): return .refused(host: host, detail: why)
            case .noAnswer(let why): return .noAnswer(host: host, detail: why)
            }
        }
        return .unreachable
    }

    /// 远端脚本跑起来后打的第一行：在等标准输入了。
    static let readyLine = "vowky-remote-ready"

    /// 远端脚本的标准输入：字、NUL、这次 ssh 从起跑到看见就绪行花掉的秒数（听写的字里没有 NUL，有也先去掉）。
    static func scriptInput(text: String, startup: TimeInterval) -> Data {
        var data = Data(text.replacingOccurrences(of: "\0", with: "").utf8)
        data.append(0)
        data.append(Data(String(format: "%.3f", max(0, startup)).utf8))
        return data
    }

    /// 起 ssh 跑远端脚本；超过 `timeout` 还没完就停掉它，算超时。在后台线程跑，不卡主线程。
    static func runSSH(host: String, arguments: [String], text: String, timeout: TimeInterval) async -> SSHResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: runCommand(URL(fileURLWithPath: "/usr/bin/ssh"), arguments: arguments,
                                                  text: text, timeout: timeout))
            }
        }
    }

    /// 跑一条远端命令到结束或超时（阻塞，后台线程调；单测用 /bin/sh 跑 ssh 会交给远端 shell 的同一条命令）。
    /// 看见远端的就绪行才写标准输入：字连同「起跑到这一刻花掉的秒数」一起送（`scriptInput`）。
    /// `timeout` 从起跑算，管住全程：建连、等就绪、写入都在里面（写入在读输出的线程上做，卡住也不耽误计时）。
    static func runCommand(_ executable: URL, arguments: [String], text: String, timeout: TimeInterval) -> SSHResult {
        let p = Process()
        p.executableURL = executable
        p.arguments = arguments
        let input = Pipe(), output = Pipe(), errPipe = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errPipe
        let start = Date()
        do { try p.run() } catch {
            CrashLogger.log("[RemoteInsert] ssh launch failed: \(error.localizedDescription)")
            return SSHResult(status: 255, stdout: "", stderr: "", timedOut: false)
        }
        let collected = CommandOutput(stdin: input.fileHandleForWriting)
        // 对方先断了时写入只报错：不设的话整个 App 会收到 SIGPIPE 退出
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let readers = DispatchGroup()
        let readyMark = Data((readyLine + "\n").utf8)
        DispatchQueue.global(qos: .userInitiated).async(group: readers) {
            let handle = output.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }   // 对方关了标准输出（进程结束）
                if collected.appendOut(chunk, waitingFor: readyMark) {
                    collected.sendInput(scriptInput(text: text, startup: Date().timeIntervalSince(start)))
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async(group: readers) {
            collected.setErr(errPipe.fileHandleForReading.readDataToEndOfFile())
        }
        let deadline = start.addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(20_000) }
        if p.isRunning {
            p.terminate()
            collected.closeInput()
            return SSHResult(status: -1, stdout: "", stderr: "", timedOut: true)
        }
        collected.closeInput()
        _ = readers.wait(timeout: .now() + 1)
        let (out, err) = collected.snapshot()
        return SSHResult(status: p.terminationStatus, stdout: String(data: out, encoding: .utf8) ?? "",
                         stderr: String(data: err, encoding: .utf8) ?? "", timedOut: false)
    }

    /// `runCommand` 几个线程共用的输出缓存和标准输入（只写一次、只关一次）。
    private final class CommandOutput: @unchecked Sendable {
        private let lock = NSLock()
        private var out = Data(), err = Data()
        private var stdin: FileHandle?
        private var sawReady = false

        init(stdin: FileHandle) { self.stdin = stdin }

        /// 记下一段标准输出；头一回出现 `mark` 时返回 true（该送标准输入了）。
        func appendOut(_ chunk: Data, waitingFor mark: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            out.append(chunk)
            guard !sawReady, out.range(of: mark) != nil else { return false }
            sawReady = true
            return true
        }

        func setErr(_ data: Data) {
            lock.lock(); err = data; lock.unlock()
        }

        /// 写完就关；字多时写入会等远端读，所以在读输出的线程上调，不占计时的那个线程。
        func sendInput(_ data: Data) {
            lock.lock(); let handle = stdin; stdin = nil; lock.unlock()
            guard let handle else { return }
            try? handle.write(contentsOf: data)
            try? handle.close()
        }

        func closeInput() {
            lock.lock(); let handle = stdin; stdin = nil; lock.unlock()
            try? handle?.close()
        }

        func snapshot() -> (Data, Data) {
            lock.lock(); defer { lock.unlock() }
            return (out, err)
        }
    }
}

// MARK: - 接收端

/// 接收端：收到一句就在本机出字。带编号的（新发送端）打完回执；同一编号只打一次，重复的照第一次的结果再回。
/// 回执的「成功」只到「打字动作执行了」：目标程序最后有没有把字显示出来，这里看不到。
/// 接收开关关着时什么都不回（发送端算没应答），开着时任何本机程序都能经这条通知往前台打字，所以默认关、且要管理员密码才开得了。
@MainActor
final class RemoteInsertReceiver {
    /// 回执里没打的原因：固定的英文词，发送端只认、只记它们。
    enum Reason: String {
        /// 轮到它时已过发送端给的最晚开始时刻（主线程被占住等）：不打了，免得迟到的字打错地方。
        case expired
        /// 没有辅助功能权限，合成按键发不出去。
        case noAccessibility
        /// 出字流程说没打出去（比如本机前台又是远程桌面查看器，往外送也没送到）。
        case notTyped
    }

    struct Request: Equatable {
        let text: String
        /// 发送端给的编号；旧发送端不带。
        let id: String?
        /// 最晚开始打的时刻（远端脚本按本机时钟算的）；旧发送端不带。
        let deadline: Date?
    }

    static func parse(_ userInfo: [AnyHashable: Any]?) -> Request? {
        guard let text = userInfo?["text"] as? String, !text.isEmpty else { return nil }
        let id = (userInfo?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let deadline = (userInfo?["deadline"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        return Request(text: text, id: id, deadline: deadline)
    }

    /// 记住最近这么多个编号（一句话最多补发十几次，远够用）。
    static let rememberCount = 64

    private enum Entry {
        case typing
        case done(ok: Bool, reason: String)
    }

    private let isEnabled: () -> Bool
    private let isTrusted: () -> Bool
    private let now: () -> Date
    private let insert: @MainActor (_ text: String, _ startBy: Date?) async -> Reason?
    private let postAck: (_ id: String, _ ok: Bool, _ reason: String) -> Void
    private var entries: [String: Entry] = [:]
    private var order: [String] = []

    /// `insert`：交给本机出字流程（带上最晚开始时刻，发按键前它还会再看一次），执行了打字返回 nil；没打返回原因。
    init(isEnabled: @escaping () -> Bool = { RemoteInsert.isReceiveEnabled() },
         isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
         now: @escaping () -> Date = Date.init,
         insert: @escaping @MainActor (_ text: String, _ startBy: Date?) async -> Reason?,
         postAck: @escaping (_ id: String, _ ok: Bool, _ reason: String) -> Void = RemoteInsertReceiver.postDistributedAck) {
        self.isEnabled = isEnabled
        self.isTrusted = isTrusted
        self.now = now
        self.insert = insert
        self.postAck = postAck
    }

    /// 生产用的回执：分布式通知，立即送达（远端脚本不是 App，不会被挂起，但别的观察者可能是）。
    nonisolated static func postDistributedAck(id: String, ok: Bool, reason: String) {
        DistributedNotificationCenter.default().postNotificationName(
            RemoteInsert.ackNotificationName, object: nil,
            userInfo: ["id": id, "ok": ok ? "1" : "0", "reason": reason], deliverImmediately: true)
    }

    func handle(_ userInfo: [AnyHashable: Any]?) {
        guard isEnabled() else {
            CrashLogger.log("[RemoteInsert] received but receiving is off, ignored")
            return
        }
        guard let request = Self.parse(userInfo) else { return }
        guard let id = request.id else {
            // 旧发送端：不带编号、不等回执，照旧打
            CrashLogger.log("[RemoteInsert] received \(request.text.count) chars (no id, no ack)")
            let insert = self.insert
            Task { @MainActor in _ = await insert(request.text, nil) }
            return
        }
        let tag = String(id.prefix(8))
        switch entries[id] {
        case .done(let ok, let reason)?:
            CrashLogger.log("[RemoteInsert] repeat id=\(tag), ack again ok=\(ok)")
            postAck(id, ok, reason)
            return
        case .typing?:
            CrashLogger.log("[RemoteInsert] repeat id=\(tag) while typing, ignored")
            return
        case nil:
            break
        }
        remember(id, .typing)
        CrashLogger.log("[RemoteInsert] received \(request.text.count) chars id=\(tag)")
        if isPastDeadline(request) {
            finish(id, ok: false, reason: .expired)
            return
        }
        guard isTrusted() else {
            finish(id, ok: false, reason: .noAccessibility)
            return
        }
        Task { @MainActor in
            // 真开始打的时候再看一次时限：排队这段主线程可能被占住，等轮到时发送端也许已经报了没应答、用户换了输入框。
            // 出字流程里还有一处会等（用户按着修饰键时等松开），它发按键前自己再看一次。
            if self.isPastDeadline(request) {
                self.finish(id, ok: false, reason: .expired)
                return
            }
            let why = await self.insert(request.text, request.deadline)
            self.finish(id, ok: why == nil, reason: why)
        }
    }

    private func isPastDeadline(_ request: Request) -> Bool {
        guard let deadline = request.deadline else { return false }
        return now() > deadline
    }

    private func finish(_ id: String, ok: Bool, reason: Reason?) {
        let why = reason?.rawValue ?? "-"
        remember(id, .done(ok: ok, reason: why))
        CrashLogger.log("[RemoteInsert] ack id=\(id.prefix(8)) ok=\(ok) reason=\(why)")
        postAck(id, ok, why)
    }

    private func remember(_ id: String, _ entry: Entry) {
        if entries[id] == nil { order.append(id) }
        entries[id] = entry
        while order.count > Self.rememberCount {
            entries.removeValue(forKey: order.removeFirst())
        }
    }
}
