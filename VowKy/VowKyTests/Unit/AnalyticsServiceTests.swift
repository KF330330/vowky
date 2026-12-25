import XCTest
@testable import VowKy

/// 匿名统计开关：关着时一个请求都不发、不留随机编号；打开后照发，且每条都带编号。发送换成记录器，不碰网络。
final class AnalyticsServiceTests: XCTestCase {

    private var defaults: UserDefaults!
    private let deviceKey = "analytics_device_id"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: TestHostSandbox.scratchSuiteName("analytics.\(UUID().uuidString)"))
    }

    private final class Recorder {
        var bodies: [[String: Any]] = []
        var events: [String] { bodies.compactMap { $0["event"] as? String } }
    }

    private func makeService() -> (AnalyticsService, Recorder) {
        let recorder = Recorder()
        let service = AnalyticsService(defaults: defaults) { data, completion in
            recorder.bodies.append((try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
            completion(true)
        }
        return (service, recorder)
    }

    /// 把每一种入口都走一遍，新加的入口也该加进来。
    private func fireEverything(_ s: AnalyticsService) {
        s.trackInstall(); s.trackDAU(); s.trackRecognition()
        s.trackVoiceStart(); s.trackVoiceComplete(durationMs: 1200, charCount: 8); s.trackVoiceCancel(); s.trackVoiceFailure()
        s.trackRecovery(); s.trackHotkeyChange(); s.trackHistorySearch(); s.trackHistoryCopy()
        s.track("rec_transcribe_done", data: ["duration_s": 60])
    }

    func testDefaultIsOff_nothingSent_noDeviceIdCreated() {
        let (service, recorder) = makeService()
        fireEverything(service)
        XCTAssertFalse(AnalyticsService.isEnabled(defaults))
        XCTAssertEqual(recorder.bodies.count, 0)
        XCTAssertNil(defaults.string(forKey: deviceKey))
    }

    /// 从旧版升上来：旧版已经存了编号，没动过开关 → 不再发，编号也清掉。
    func testUpgradeFromOldVersion_clearsStoredIdAndStaysSilent() {
        defaults.set("OLD-ID", forKey: deviceKey)
        defaults.set(true, forKey: "analytics_install_sent")
        let (service, recorder) = makeService()
        fireEverything(service)
        XCTAssertEqual(recorder.bodies.count, 0)
        XCTAssertNil(defaults.string(forKey: deviceKey))
    }

    func testTurnedOn_everyEventCarriesTheSameId() {
        AnalyticsService.setEnabled(true, defaults)
        let (service, recorder) = makeService()
        fireEverything(service)
        let ids = Set(recorder.bodies.compactMap { $0["device_id"] as? String })
        XCTAssertEqual(ids.count, 1)
        XCTAssertEqual(recorder.bodies.filter { $0["device_id"] == nil }.count, 0)
        XCTAssertTrue(Set(recorder.events).isSuperset(of: [
            "install", "dau", "recognition", "voice_start", "voice_complete", "voice_cancel", "voice_failure",
            "recovery", "hotkey_change", "history_search", "history_copy", "rec_transcribe_done",
        ]))
    }

    /// 每条里只有这几样，别的键一个都不许多（多了要先改隐私政策）。
    func testPayloadHasOnlyDocumentedKeys() {
        AnalyticsService.setEnabled(true, defaults)
        let (service, recorder) = makeService()
        fireEverything(service)
        let keys = Set(recorder.bodies.flatMap(\.keys))
        XCTAssertEqual(keys, ["event", "device_id", "app_version", "os_version", "data"])
    }

    /// 首次启动时开关关着，以后再打开也不补发「安装」。
    func testInstallWhileOff_isNeverSentLater() {
        makeService().0.trackInstall()
        AnalyticsService.setEnabled(true, defaults)
        let (service, recorder) = makeService()
        service.trackInstall()
        XCTAssertFalse(recorder.events.contains("install"))
    }

    /// 有的事件在别的线程上报（麦克风换进程那条在音频队列上）：关掉一返回，就不能再发、也不能再冒出编号。
    func testTurnedOffWhileOtherThreadsReport_nothingAfterReturn() {
        let lock = NSLock()
        var sent = 0
        let service = AnalyticsService(defaults: defaults) { _, completion in
            lock.lock(); sent += 1; lock.unlock()
            completion(true)
        }
        for _ in 0..<50 {
            AnalyticsService.setEnabled(true, defaults)
            let group = DispatchGroup()
            for _ in 0..<8 { DispatchQueue.global().async(group: group) { service.track("mic_helper_swap", data: ["result": "signal"]) } }
            AnalyticsService.setEnabled(false, defaults)
            lock.lock(); let atOff = sent; lock.unlock()
            group.wait()
            lock.lock(); let atEnd = sent; lock.unlock()
            XCTAssertEqual(atOff, atEnd)
            XCTAssertNil(defaults.string(forKey: deviceKey))
        }
    }

    func testTurnedOffMidway_stopsAtOnce_andNextTimeIsANewId() {
        AnalyticsService.setEnabled(true, defaults)
        let (service, recorder) = makeService()
        service.trackVoiceStart()
        let first = recorder.bodies.last?["device_id"] as? String
        let sent = recorder.bodies.count

        AnalyticsService.setEnabled(false, defaults)
        fireEverything(service)
        XCTAssertEqual(recorder.bodies.count, sent)
        XCTAssertNil(defaults.string(forKey: deviceKey))

        AnalyticsService.setEnabled(true, defaults)
        service.trackVoiceStart()
        let second = recorder.bodies.last?["device_id"] as? String
        XCTAssertNotNil(first); XCTAssertNotNil(second)
        XCTAssertNotEqual(first, second)
    }
}
