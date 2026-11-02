import AppKit
import ObjectiveC

/// 单测宿主保护：VowKyTests 的宿主就是整个 App，启动即读写偏好、打开历史库、做录音崩溃恢复，曾把测试数据写进用户真实历史库。
/// 检测到在跑单测（XCTestConfigurationFilePath，或 xctestrun 给宿主注入的 XCInjectBundleInto）时：UserDefaults.standard 换成
/// 每次启动清空的临时 suite（偏好归 cfprefsd 管，CFFIXED_USER_HOME 管不到）、历史库开在临时目录、跳过启动录音恢复。
/// 测试还会直接写 NSPasteboard.general 且不恢复：启动时把剪贴板全部 item、全部类型整份存下，宿主退出（atexit）时还原。
/// 挡不住：测试进行中剪贴板被占用，这期间用户复制的内容退出时会被还原覆盖；宿主崩溃或被杀时不还原。
/// 生产环境没有这两个变量，这里什么都不做。
enum TestHostSandbox {
    static let isActive = ["XCTestConfigurationFilePath", "XCInjectBundleInto"]
        .contains { ProcessInfo.processInfo.environment[$0] != nil }
    static let suiteName = "com.vowky.tests.host"
    static let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("vowky-testhost-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    /// 须在任何 UserDefaults.standard 访问之前调用（VowKyApp 的第一个存储属性）。返回 Void 以便用作属性初值。
    static func installIfNeeded() {
        guard isActive else { return }
        preservePasteboard()
        guard let sandbox = UserDefaults(suiteName: suiteName),
              let method = class_getClassMethod(UserDefaults.self, NSSelectorFromString("standardUserDefaults")) else { return }
        sandbox.removePersistentDomain(forName: suiteName)
        sandbox.set(Date(), forKey: "SULastCheckTime")   // 临时偏好没有上次检查时间，免得 Sparkle 一启动就去取线上 appcast
        let replacement: @convention(block) (AnyObject) -> UserDefaults = { _ in sandbox }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static var savedPasteboard: [[(NSPasteboard.PasteboardType, Data)]] = []

    private static func preservePasteboard() {
        savedPasteboard = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        atexit { TestHostSandbox.restorePasteboard() }
    }

    private static func restorePasteboard() {
        let items: [NSPasteboardItem] = savedPasteboard.map { entries in
            let item = NSPasteboardItem()
            for (type, data) in entries { item.setData(data, forType: type) }
            return item
        }
        NSPasteboard.general.clearContents()
        if !items.isEmpty { NSPasteboard.general.writeObjects(items) }
    }
}
