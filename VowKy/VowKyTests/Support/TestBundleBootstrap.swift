import XCTest
@testable import VowKy

/// 测试包的主类（project.yml 里 VowKyTests 的 NSPrincipalClass）：XCTest 加载测试包后、跑任何用例之前建一个实例。
@objc(VowKyTestBundleBootstrap)
final class TestBundleBootstrap: NSObject, XCTestObservation {

    override init() {
        super.init()
        // 不起 App、由 xctest 直接加载测试包时没有 VowKyApp 那个入口，隔离在这里装；宿主里已经装过，这次调用不做事。
        TestHostSandbox.installIfNeeded()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    /// 等宿主 App 启动完再开跑。直接启动宿主并注入测试包时，用例会抢在 App 的启动任务（AppState.setup、语音辅助进程加载模型、
    /// 新手引导窗口）之前开始，主线程被启动工作占着，排在最前面、只等 100 毫秒的用例会挂。xcodebuild 拉起时连测试服务本身要几秒，碰不到。
    /// 判据是语音辅助进程就绪（启动任务里最重的一步）；上限 60 秒，和 App 自己等辅助进程握手的时限一样，到了照常开跑。
    func testBundleWillStart(_ testBundle: Bundle) {
        guard Bundle.main.bundleIdentifier == "com.vowky.app" else { return }   // 不起 App 的跑法没有宿主
        let started = Date()
        let deadline = started.addingTimeInterval(60)
        while !HelperTransport.shared.speechReady, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1))   // 就绪后的收尾（回到空闲状态、弹新手引导）也让它走完
        let outcome = HelperTransport.shared.speechReady ? "启动完成" : "到上限仍未就绪，照常开跑"
        print("[VowKyTests] 等宿主 App \(outcome)，用时 \(String(format: "%.1f", Date().timeIntervalSince(started))) 秒")
    }
}

/// 无人值守的跑法（tools/test-unattended.sh、tools/test-quick.sh、tools/ui-shots.sh 设 VOWKY_TEST_UNATTENDED=1）：
/// 没人在场点授权框，测试进程也不该去探系统授权、抢前台。发版前上线闸那一遍不设这个变量，照旧全跑、全判。
enum UnattendedRun {
    static let isActive = ProcessInfo.processInfo.environment["VOWKY_TEST_UNATTENDED"] == "1"

    /// 无人值守时跑不了的用例（要辅助功能或麦克风授权、要抢前台）在第一行调用。
    static func skip(_ reason: String) throws {
        if isActive { throw XCTSkip("无人值守不跑：\(reason)") }
    }

    /// 「等到条件成立为止」的上限，无人值守时放宽到十倍。各用例里的上限是照空闲机器定的（一两秒）；无人值守那一遍降档跑，
    /// 机器上还常常同时压着别的整套测试，同样的事要多花好几倍时间。条件一成立就返回，放宽上限不拖慢正常的运行，
    /// 真卡住的照样到点报超时。各测试文件里的 waitUntil 一类辅助函数算截止时间时都过这里。
    static func patience(_ seconds: TimeInterval) -> TimeInterval {
        isActive ? seconds * 10 : seconds
    }
}
