import AppKit
import ObjectiveC

/// 单测宿主保护：VowKyTests 的宿主就是整个 App，启动即读写偏好、打开历史库、做录音崩溃恢复，曾把测试数据写进用户真实历史库。
/// 检测到在跑单测时，凡是会落到这次运行之外的东西都换成临时的：
/// - UserDefaults.standard 换成临时偏好域，历史库开在临时目录，跳过启动录音恢复。
/// - NSPasteboard.general 换成测试专用的剪贴板：用例和被测代码照常读写，系统剪贴板不动。
/// - TextOutputService 合成的按键只发给本进程（它的 post 看 isActive）：发到系统事件流的话，测试进程拿得到辅助功能授权时
///   （从有授权的终端直接启动就拿得到）这些字会真的打进用户当时在用的窗口。
/// - 不碰系统登录项，连状态也不问（LaunchAtLogin 看 isActive）；也不弹新手引导窗口（OnboardingWindowController.showWindow 看 isActive）：
///   引导窗口会抢走用户的键盘焦点，被回车推着走完就登记开机自启、启动全局快捷键监听。
/// 两个入口：宿主 App 启动（VowKyApp 的第一个存储属性）；不起 App、由 xctest 直接加载测试包（VowKyTests 的主类 TestBundleBootstrap）。
/// 生产环境里没有这两个环境变量、也没加载 XCTest，这里什么都不做。
enum TestHostSandbox {
    /// XCTestConfigurationFilePath：xcodebuild 拉起的宿主；XCInjectBundleInto：直接启动宿主并注入测试包；
    /// 宿主启动时 XCTest 还没加载，所以前两个看环境变量；不起 App 时本模块是被测试包带进来的，XCTest 已在。
    static let isActive = ["XCTestConfigurationFilePath", "XCInjectBundleInto"]
        .contains { ProcessInfo.processInfo.environment[$0] != nil } || NSClassFromString("XCTestCase") != nil

    /// 这次运行的临时目录。家目录被 CFFIXED_USER_HOME 换掉时（上线闸和 tools/ 下的测试脚本都这样跑）建在那个家目录里，
    /// 跟着工作副本一起清；否则在系统临时目录。
    static let directory: URL = {
        let base = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] != nil
            ? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Caches", isDirectory: true)
            : URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("vowky-testhost-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }()

    /// 临时偏好域的名字：directory 里的一个文件路径（CFPreferences 把绝对路径当文件位置，写到「路径.plist」）。
    /// 按普通名字建的域归 cfprefsd 管，文件一律落在真实的 ~/Library/Preferences（CFFIXED_USER_HOME 管不到），
    /// removePersistentDomain 之后还留一个空文件。用例要自己的偏好域时也用这个取名。
    static func scratchSuiteName(_ name: String) -> String {
        let folder = directory.appendingPathComponent("Preferences", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name).path
    }

    private static var installed = false

    /// 须在任何 UserDefaults.standard、NSPasteboard.general 访问之前调用。两个入口都会调，只生效一次；返回 Void 以便用作属性初值。
    static func installIfNeeded() {
        guard isActive, !installed else { return }
        installed = true

        let suiteName = scratchSuiteName("com.vowky.tests.host")
        if let sandbox = UserDefaults(suiteName: suiteName),
           let method = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) {
            sandbox.removePersistentDomain(forName: suiteName)
            sandbox.set(Date(), forKey: "SULastCheckTime")   // 临时偏好没有上次检查时间，免得 Sparkle 一启动就去取线上 appcast
            let replacement: @convention(block) (AnyObject) -> UserDefaults = { _ in sandbox }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }

        if let method = class_getClassMethod(NSPasteboard.self, NSSelectorFromString("generalPasteboard")) {
            let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in TestHostSandbox.pasteboard }
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
    }

    /// 测试专用的剪贴板。第一次用到才向剪贴板服务要：不起 App 的跑法在会话沙箱里连不上这个服务，没碰剪贴板的用例不该跟着卡住。
    private static let pasteboard: NSPasteboard = {
        atexit { TestHostSandbox.pasteboard.releaseGlobally() }
        return NSPasteboard.withUniqueName()
    }()
}
