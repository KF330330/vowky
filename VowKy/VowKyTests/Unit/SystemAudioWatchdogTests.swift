import XCTest
@testable import VowKy

/// 系统声音启动、停止的时限：卡住时调用方按时脱身，迟到的 start 就地停掉，放弃以后送来的东西一律不收。
final class SystemAudioWatchdogTests: XCTestCase {

    /// 能让 start / stop 卡住的替身；放行信号给了才往下走。
    private final class HangingRecorder: AudioRecorderProtocol, SystemAudioSilenceReporting {
        var onSamplesCaptured: (([Float]) -> Void)?
        var onSystemAudioSilenceChange: ((Bool) -> Void)?
        var audioLevel: Float = 0.7
        var isPaused = false
        var hangStart = false, hangStop = false
        var startError: Error?
        let release = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)

        func startRecording() throws {
            if hangStart { release.wait() }
            if let startError { throw startError }
            isPaused = false   // 真的 tap 起来时也会清掉暂停
        }
        func stopRecording() -> [Float] {
            if hangStop { release.wait() }
            stopped.signal()
            return [0.1, 0.2]
        }
        func pauseRecording() { isPaused = true }
        func resumeRecording() { isPaused = false }
    }

    private func elapsed(_ body: () -> Void) -> TimeInterval {
        let t = Date()
        body()
        return Date().timeIntervalSince(t)
    }

    private func assertTimedOut(_ body: @autoclosure () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try body(), line: line) {
            guard case SystemAudioRecorderError.timedOut = $0 else { return XCTFail("\($0)", line: line) }
        }
    }

    private func assertStartTimesOut(_ dog: SystemAudioWatchdog, line: UInt = #line) {
        assertTimedOut(try dog.startRecording(), line: line)
    }

    func testNormal_passesEverythingThrough() throws {
        let inner = HangingRecorder()
        let dog = SystemAudioWatchdog(inner, timeout: 5)
        var got: [Float] = [], silence: [Bool] = []
        dog.onSamplesCaptured = { got += $0 }
        dog.onSystemAudioSilenceChange = { silence.append($0) }

        try dog.startRecording()
        inner.onSamplesCaptured?([0.5])
        inner.onSystemAudioSilenceChange?(true)
        XCTAssertEqual(got, [0.5])
        XCTAssertEqual(silence, [true])
        XCTAssertEqual(dog.audioLevel, 0.7)
        XCTAssertEqual(dog.stopRecording(), [0.1, 0.2])
    }

    func testStartError_isPassedOn_andCanStartAgain() throws {
        let inner = HangingRecorder()
        inner.startError = NSError(domain: "T", code: 3)
        let dog = SystemAudioWatchdog(inner, timeout: 5)
        XCTAssertThrowsError(try dog.startRecording()) { XCTAssertEqual(($0 as NSError).code, 3) }
        inner.startError = nil
        XCTAssertNoThrow(try dog.startRecording(), "报错不是卡住，不算放弃")
    }

    /// 启动卡住：按时抛超时；之后真起来了，要就地停掉，送来的样本不收。
    func testStartHangs_timesOut_lateStartIsStopped() {
        let inner = HangingRecorder()
        inner.hangStart = true
        let dog = SystemAudioWatchdog(inner, timeout: 0.2)
        var got = 0
        dog.onSamplesCaptured = { _ in got += 1 }

        let t = elapsed { assertStartTimesOut(dog) }
        XCTAssertGreaterThanOrEqual(t, 0.2)
        if !UnattendedRun.isActive { XCTAssertLessThan(t, 2) }

        inner.release.signal()
        XCTAssertEqual(inner.stopped.wait(timeout: .now() + 10), .success, "迟到的 start 必须被停掉，不能留着空转")
        inner.onSamplesCaptured?([0.5])
        XCTAssertEqual(got, 0)
        XCTAssertEqual(dog.audioLevel, 0)
        assertTimedOut(try dog.startRecording())
        XCTAssertEqual(dog.stopRecording(), [])
    }

    /// 等得起的（授权框还没点）：超时照抛，起来以后接着收；等的时候送来的不收，按过的暂停还算数。
    func testStartHangs_lateStartJoins_andKeepsPause() {
        let inner = HangingRecorder()
        inner.hangStart = true
        let dog = SystemAudioWatchdog(inner, timeout: 0.2)
        let joined = expectation(description: "接进来了")
        var got: [Float] = []
        dog.onSamplesCaptured = { got += $0 }
        dog.onLateStart = { joined.fulfill() }

        assertStartTimesOut(dog)
        inner.onSamplesCaptured?([0.9])
        XCTAssertEqual(dog.audioLevel, 0)
        dog.pauseRecording()
        inner.release.signal()
        wait(for: [joined], timeout: 10)
        waitUntil { dog.audioLevel == 0.7 }

        XCTAssertTrue(inner.isPaused, "等的时候按了暂停，起来以后要还是暂停的")
        dog.resumeRecording()
        XCTAssertFalse(inner.isPaused)
        inner.onSamplesCaptured?([0.5])
        XCTAssertEqual(got, [0.5])
        XCTAssertEqual(dog.stopRecording(), [0.1, 0.2])
    }

    /// 等着的时候就停了：马上返回，之后起来的要停掉，不能留着空转。
    func testStopWhileWaiting_returnsAtOnce_lateStartIsStopped() {
        let inner = HangingRecorder()
        inner.hangStart = true
        let dog = SystemAudioWatchdog(inner, timeout: 0.2)
        var joined = false
        dog.onLateStart = { joined = true }
        assertStartTimesOut(dog)
        XCTAssertEqual(dog.stopRecording(), [])
        inner.release.signal()
        XCTAssertEqual(inner.stopped.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(joined)
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(condition(), line: line)
    }

    /// 停止卡住：按时返回，不拖住保存和退出。
    func testStopHangs_returnsInTime() throws {
        let inner = HangingRecorder()
        inner.hangStop = true
        let dog = SystemAudioWatchdog(inner, timeout: 0.2)
        try dog.startRecording()
        let t = elapsed { XCTAssertEqual(dog.stopRecording(), []) }
        XCTAssertGreaterThanOrEqual(t, 0.2)
        if !UnattendedRun.isActive { XCTAssertLessThan(t, 2) }
        inner.release.signal()
    }

    /// 和混合录音接起来：系统声音卡住，麦克风照样录，已录的一个样本不丢。
    @available(macOS 14.4, *)
    func testComposite_systemHangs_microphoneStillRecorded() throws {
        let inner = HangingRecorder()
        inner.hangStart = true
        let mic = MockAudioRecorder()
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 10)]
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: SystemAudioWatchdog(inner, timeout: 0.2))
        var silence: [Bool] = []
        composite.onSystemAudioSilenceChange = { silence.append($0) }

        try composite.startRecording()
        XCTAssertEqual(composite.stopRecording(), Array(repeating: 0.1, count: 10))
        XCTAssertEqual(silence, [true])
        inner.release.signal()
    }

    /// 头一次录音，用户过了几秒才在系统弹的框里点「允许」：点之前麦克风照录，点之后对方的声音进同一段，提醒撤掉。
    @available(macOS 14.4, *)
    func testComposite_allowedLate_systemJoinsSameRecording() throws {
        let inner = HangingRecorder()
        inner.hangStart = true
        let mic = MockAudioRecorder()
        let dog = SystemAudioWatchdog(inner, timeout: 0.2)
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: dog)
        var silence: [Bool] = []
        composite.onSystemAudioSilenceChange = { silence.append($0) }

        let second = 16_000
        try composite.startRecording()
        for _ in 0..<5 { mic.onSamplesCaptured?(Array(repeating: 0.1, count: second)) }
        inner.release.signal()
        waitUntil { dog.audioLevel == 0.7 }
        for _ in 0..<3 {
            mic.onSamplesCaptured?(Array(repeating: 0.1, count: second))
            inner.onSamplesCaptured?(Array(repeating: 0.2, count: second))
        }
        let samples = composite.stopRecording()

        XCTAssertEqual(samples.count, 8 * second, "麦克风一秒不少，也不多")
        XCTAssertTrue(samples[..<(5 * second)].allSatisfy { abs($0 - 0.1) < 1e-6 }, "点之前只有麦克风")
        XCTAssertTrue(samples[(5 * second)...].allSatisfy { abs($0 - 0.3) < 1e-6 }, "点之后两路都在，而且对得齐")
        XCTAssertEqual(silence, [true, false])
    }

    /// 卡着点：超时刚抛出来，那一路就起来了。照样要两路一起混，提醒不能留在亮着。
    @available(macOS 14.4, *)
    func testComposite_allowedRightAtTimeout_stillMixesBoth() throws {
        final class JustLate: AudioRecorderProtocol, LateStartReporting {
            var onSamplesCaptured: (([Float]) -> Void)?
            var onLateStart: (() -> Void)?
            var audioLevel: Float = 0
            var isPaused = false
            func startRecording() throws {
                onLateStart?()
                throw SystemAudioRecorderError.timedOut
            }
            func stopRecording() -> [Float] { [] }
            func pauseRecording() {}
            func resumeRecording() {}
        }
        let system = JustLate(), mic = MockAudioRecorder()
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: system)
        var silence: [Bool] = []
        composite.onSystemAudioSilenceChange = { silence.append($0) }
        try composite.startRecording()
        mic.onSamplesCaptured?(Array(repeating: 0.1, count: 1_600))
        system.onSamplesCaptured?(Array(repeating: 0.2, count: 1_600))
        let samples = composite.stopRecording()
        XCTAssertEqual(samples.count, 1_600)
        XCTAssertTrue(samples.allSatisfy { abs($0 - 0.3) < 1e-6 })
        XCTAssertNotEqual(silence.last, true)
    }

    /// 等着的时候麦克风起不来：整场失败，迟到的系统声音也要停掉。
    @available(macOS 14.4, *)
    func testComposite_micFailsWhileWaiting_lateSystemIsStopped() {
        let inner = HangingRecorder()
        inner.hangStart = true
        let mic = MockAudioRecorder()
        mic.shouldThrowOnStart = true
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: SystemAudioWatchdog(inner, timeout: 0.2))
        XCTAssertThrowsError(try composite.startRecording())
        inner.release.signal()
        XCTAssertEqual(inner.stopped.wait(timeout: .now() + 10), .success)
    }

    /// 系统声音永远不回话（start 一直不返回）：录音照开、边录边出，停得下来，下一场换新的照样能混。
    @available(macOS 14.4, *)
    func testComposite_systemNeverAnswers_wholeSessionWorks() throws {
        let dead = HangingRecorder()
        dead.hangStart = true   // 整条用例都不放行
        let mic = MockAudioRecorder()
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: SystemAudioWatchdog(dead, timeout: 0.2))
        var delivered = 0
        composite.onSamplesCaptured = { delivered += $0.count }

        try composite.startRecording()
        for _ in 0..<30 { mic.onSamplesCaptured?(Array(repeating: 0.1, count: 16_000)) }
        composite.pauseRecording()
        composite.resumeRecording()
        let t = elapsed { XCTAssertEqual(composite.stopRecording().count, 30 * 16_000) }
        XCTAssertEqual(delivered, 30 * 16_000)
        if !UnattendedRun.isActive { XCTAssertLessThan(t, 2, "停止不能再等那一路") }

        let next = CompositeAudioRecorder(micRecorder: MockAudioRecorder(), systemRecorder: SystemAudioWatchdog(HangingRecorder(), timeout: 5))
        XCTAssertNoThrow(try next.startRecording())
        _ = next.stopRecording()
    }

    /// 停止时系统声音卡住：混音里已经录到的两路声音都还在。
    @available(macOS 14.4, *)
    func testComposite_systemStopHangs_keepsRecordedMix() throws {
        let inner = HangingRecorder()
        inner.hangStop = true
        let mic = MockAudioRecorder()
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 4)]
        let composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: SystemAudioWatchdog(inner, timeout: 0.2))

        try composite.startRecording()
        inner.onSamplesCaptured?(Array(repeating: 0.2, count: 4))
        let samples = composite.stopRecording()
        XCTAssertEqual(samples.count, 4)
        XCTAssertEqual(samples[0], 0.3, accuracy: 1e-6)
        inner.release.signal()
    }
}
