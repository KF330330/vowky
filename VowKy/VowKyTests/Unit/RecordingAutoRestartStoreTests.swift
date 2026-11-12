import XCTest
@testable import VowKy

/// 「自愈重启后自动重新开录」一次性标记：新鲜度窗口、一次性消费、脏数据清除。
final class RecordingAutoRestartStoreTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        suiteName = TestHostSandbox.scratchSuiteName("recording.autoRestart.test.\(UUID().uuidString)")
        // 绝不碰真实 UserDefaults：标记会让用户下次启动自己开录
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func consumeMarker(savedSecondsAgo age: TimeInterval) -> RecordingAudioSource? {
        RecordingAutoRestartStore.save(source: .mixed, at: now.addingTimeInterval(-age), defaults: defaults)
        return RecordingAutoRestartStore.consume(now: now, defaults: defaults)
    }

    // MARK: - 新鲜度窗口

    func testAgeZero_returnsSource() {
        XCTAssertEqual(consumeMarker(savedSecondsAgo: 0), .mixed)
    }

    func testAge120_returnsSource() {
        XCTAssertEqual(consumeMarker(savedSecondsAgo: 120), .mixed)
    }

    func testAge121_returnsNil() {
        XCTAssertNil(consumeMarker(savedSecondsAgo: 121))
    }

    func testCreatedTenSecondsInFuture_returnsNil() {
        XCTAssertNil(consumeMarker(savedSecondsAgo: -10), "时钟回拨超过 5 s 不认")
    }

    func testCreatedThreeSecondsInFuture_returnsSource() {
        XCTAssertEqual(consumeMarker(savedSecondsAgo: -3), .mixed, "5 s 内的时钟回拨容忍")
    }

    func testIsFreshBoundaries() {
        XCTAssertTrue(RecordingAutoRestartStore.isFresh(createdAt: now, now: now))
        XCTAssertTrue(RecordingAutoRestartStore.isFresh(createdAt: now.addingTimeInterval(-120), now: now))
        XCTAssertFalse(RecordingAutoRestartStore.isFresh(createdAt: now.addingTimeInterval(-121), now: now))
        XCTAssertTrue(RecordingAutoRestartStore.isFresh(createdAt: now.addingTimeInterval(5), now: now))
        XCTAssertFalse(RecordingAutoRestartStore.isFresh(createdAt: now.addingTimeInterval(6), now: now))
    }

    // MARK: - 一次性消费

    func testConsumeIsOneShot() {
        RecordingAutoRestartStore.save(source: .microphone, at: now, defaults: defaults)
        XCTAssertEqual(RecordingAutoRestartStore.consume(now: now, defaults: defaults), .microphone)
        XCTAssertNil(RecordingAutoRestartStore.consume(now: now, defaults: defaults), "第二次读不到")
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker))
    }

    func testStaleMarkerIsDeletedToo() {
        RecordingAutoRestartStore.save(source: .system, at: now.addingTimeInterval(-600), defaults: defaults)
        XCTAssertNil(RecordingAutoRestartStore.consume(now: now, defaults: defaults))
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker), "过期标记无论新旧一律删除")
    }

    func testConsumeWithoutMarker_returnsNil() {
        XCTAssertNil(RecordingAutoRestartStore.consume(now: now, defaults: defaults))
    }

    func testEverySourceRoundTrips() {
        for source in RecordingAudioSource.allCases {
            RecordingAutoRestartStore.save(source: source, at: now, defaults: defaults)
            XCTAssertEqual(RecordingAutoRestartStore.consume(now: now, defaults: defaults), source)
        }
    }

    func testClearRemovesMarker() {
        RecordingAutoRestartStore.save(source: .microphone, at: now, defaults: defaults)
        RecordingAutoRestartStore.clear(defaults: defaults)
        XCTAssertNil(RecordingAutoRestartStore.consume(now: now, defaults: defaults))
    }

    // MARK: - 脏数据

    func testGarbageValue_returnsNilAndClears() {
        let key = RecordingAutoRestartStore.Keys.marker
        let garbage: [Any] = [
            "microphone",
            42,
            ["source": "bogus", "createdAt": now.timeIntervalSince1970],
            ["source": "microphone"],
            ["source": "microphone", "createdAt": "yesterday"],
            ["createdAt": now.timeIntervalSince1970],
        ]
        for value in garbage {
            defaults.set(value, forKey: key)
            XCTAssertNil(RecordingAutoRestartStore.consume(now: now, defaults: defaults), "\(value)")
            XCTAssertNil(defaults.object(forKey: key), "脏数据也要清除：\(value)")
        }
    }
}
