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
