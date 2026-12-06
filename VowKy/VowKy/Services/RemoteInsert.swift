import Foundation
import AppKit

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
