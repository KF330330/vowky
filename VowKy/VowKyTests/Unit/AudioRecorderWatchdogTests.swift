import AVFoundation
import XCTest
@testable import VowKy

// MARK: - AudioRecorder 看门狗 / AVCaptureSession 后端（不需要真麦克风）
//
// 覆盖 2026-09-02 卡死事故的修复不变量：
// 1) 后端 start/stop 卡死时，调用方有界返回，绝不把 App 拖死；
// 2) 卡死后下一次录音换新后端，仍能正常出样本；
// 3) stop 卡死时已录到的样本不丢；
// 4) 后端送来的多声道 buffer 仍走原有 downmix + 重采样链路。

// MARK: - 测试替身

/// 指定阶段永久阻塞的后端，模拟 AVFoundation 框架级卡死。
private final class HangingMicBackend: MicCaptureBackend {
    enum Phase { case start, stop }

    private let phase: Phase

    init(hangOn phase: Phase) {
        self.phase = phase
    }

    var nativeFormat: AVAudioFormat? { nil }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        if phase == .start {
            DispatchSemaphore(value: 0).wait()
        }
    }

    func stop() {
        if phase == .stop {
            DispatchSemaphore(value: 0).wait()
        }
    }
}

/// 合成后端：在自己的串行队列上送出 48 kHz 双声道非交织 Float32 的 440 Hz 正弦。
private final class SyntheticMicBackend: MicCaptureBackend {
    static let totalFrames = 48_000
    static let blockFrames = 1024
    static let sampleRate: Double = 48_000
    static let amplitude: Float = 0.5

    private let queue = DispatchQueue(label: "test.synthetic.mic")
    private let hangOnStop: Bool
    private let amplitude: Float
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: SyntheticMicBackend.sampleRate,
        channels: 2,
        interleaved: false
    )!

    init(hangOnStop: Bool = false, amplitude: Float = SyntheticMicBackend.amplitude) {
        self.hangOnStop = hangOnStop
        self.amplitude = amplitude
    }

    var nativeFormat: AVAudioFormat? { format }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let fmt = format
        let level = amplitude
        queue.async {
            var phase = 0.0
            let increment = 2.0 * Double.pi * 440.0 / SyntheticMicBackend.sampleRate
            var emitted = 0
            while emitted < SyntheticMicBackend.totalFrames {
                let frames = min(SyntheticMicBackend.blockFrames, SyntheticMicBackend.totalFrames - emitted)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
                      let channels = buffer.floatChannelData else { return }
                buffer.frameLength = AVAudioFrameCount(frames)
                for i in 0..<frames {
                    let value = Float(sin(phase)) * level
                    channels[0][i] = value
                    channels[1][i] = value
                    phase += increment
                    if phase > 2.0 * Double.pi { phase -= 2.0 * Double.pi }
                }
                emitted += frames
                onBuffer(buffer)
            }
        }
    }

    func stop() {
        queue.sync {}
        if hangOnStop {
            DispatchSemaphore(value: 0).wait()
        }
    }
}

/// 真麦克风的块大小：48 kHz、每块 512 帧，一口气送完 `seconds` 秒。
private final class SmallBlockBackend: MicCaptureBackend {
    private let queue = DispatchQueue(label: "test.smallblock.mic")
    private let blocks: Int
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    init(seconds: Int) { blocks = seconds * 48_000 / 512 }
    var nativeFormat: AVAudioFormat? { format }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        queue.async { [format, blocks] in
            for _ in 0..<blocks {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512), let data = buffer.floatChannelData else { return }
                buffer.frameLength = 512
                for i in 0..<512 { data[0][i] = 0.3 }
                onBuffer(buffer)
            }
        }
    }
    func stop() { queue.sync {} }
}

/// 跨线程累计 onSamplesCaptured 的小工具。
private final class SampleCollector {
    private let lock = NSLock()
    private var _count = 0
    private var _callbackCount = 0
    private var _sawMainThreadCallback = false

    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    var callbackCount: Int { lock.lock(); defer { lock.unlock() }; return _callbackCount }
    var sawMainThreadCallback: Bool { lock.lock(); defer { lock.unlock() }; return _sawMainThreadCallback }

    func record(_ samples: [Float]) {
        let onMain = Thread.isMainThread
        lock.lock()
        _count += samples.count
        _callbackCount += 1
        if onMain { _sawMainThreadCallback = true }
        lock.unlock()
    }
}

// MARK: - 测试

final class AudioRecorderWatchdogTests: XCTestCase {

    /// 重采样不能每块少给零头：原来每秒少约 62 个样本，混合录音的两路约 8.5 分钟就差满 2 秒。
    func testResampling_smallBlocks_noSamplesLost() throws {
        let recorder = AudioRecorder(
            backendFactory: { SmallBlockBackend(seconds: 60) },
            timeouts: .init(start: 60, stop: 60),
            authorizationStatusProvider: { .authorized },
            accessRequester: { $0(true) }
        )
        try recorder.startRecording()
        XCTAssertEqual(recorder.stopRecording().count, 60 * 16_000, accuracy: 100)
    }

    /// 权限状态一律注入，本类不碰宿主真实 TCC 状态（宿主刚启动的头几十毫秒
    /// AVCaptureDevice.authorizationStatus 会先回 .notDetermined，实测会把注入假后端的用例也挡掉）。
    private func makeRecorder(
        status: AVAuthorizationStatus = .authorized,
        accessRequester: @escaping (@escaping (Bool) -> Void) -> Void = { $0(true) },
        _ factory: @escaping AudioRecorder.BackendFactory
    ) -> AudioRecorder {
        AudioRecorder(
            backendFactory: factory,
            timeouts: .init(start: 0.3, stop: 0.3),
            authorizationStatusProvider: { status },
            accessRequester: accessRequester
        )
    }

    /// 等待收集器累计到指定样本数（轮询，避免依赖回调时序）。
    private func waitForSamples(_ collector: SampleCollector, atLeast target: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(timeout))
        while Date() < deadline {
            if collector.count >= target { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return collector.count >= target
    }

    // MARK: - #01 start 卡死：有界抛错 + 主线程上报

    func test01_startHang_throwsStartTimedOut_firesOnWedgedOnMain() {
        let recorder = makeRecorder { HangingMicBackend(hangOn: .start) }

        let wedged = expectation(description: "onWedged fired")
        var wedgedPhase: String?
        var wedgedOnMain = false
        recorder.onWedged = { phase in
            wedgedPhase = phase
            wedgedOnMain = Thread.isMainThread
            wedged.fulfill()
        }

        let started = Date()
        var caught: Error?
        XCTAssertThrowsError(try recorder.startRecording()) { caught = $0 }
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 1.3, "start 卡死时必须有界返回，实际耗时 \(elapsed)s")
        guard case .startTimedOut? = caught as? AudioRecorderError else {
            return XCTFail("应抛 startTimedOut，实际 \(String(describing: caught))")
        }

        wait(for: [wedged], timeout: 2.0)
        XCTAssertEqual(wedgedPhase, "start")
        XCTAssertTrue(wedgedOnMain, "onWedged 必须在主队列回调")
    }

    // MARK: - #02 卡死之后下一次录音换新后端且正常出样本

    func test02_afterStartWedge_nextStartUsesFreshBackend() throws {
        let callCount = NSCounter()
        let recorder = makeRecorder {
            if callCount.increment() == 1 {
                return HangingMicBackend(hangOn: .start)
            }
            return SyntheticMicBackend()
        }

        XCTAssertThrowsError(try recorder.startRecording())

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "换新后端后应能正常出样本，实际 \(collector.count)")

        let samples = recorder.stopRecording()
        XCTAssertGreaterThanOrEqual(samples.count, 15_000, "实际 \(samples.count)")
        XCTAssertLessThanOrEqual(samples.count, 17_000, "实际 \(samples.count)")
    }

    // MARK: - #03 stop 卡死：样本不丢 + 上报 stop

    func test03_stopHang_returnsAggregatedSamples_firesOnWedgedStop() throws {
        let recorder = makeRecorder { SyntheticMicBackend(hangOnStop: true) }

        let wedged = expectation(description: "onWedged fired")
        var wedgedPhase: String?
        recorder.onWedged = { phase in
            wedgedPhase = phase
            wedged.fulfill()
        }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "合成后端应能出满样本，实际 \(collector.count)")

        let started = Date()
        let samples = recorder.stopRecording()
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 1.3, "stop 卡死时必须有界返回，实际耗时 \(elapsed)s")
        XCTAssertGreaterThanOrEqual(samples.count, 15_000, "stop 卡死也不能丢样本，实际 \(samples.count)")
        XCTAssertLessThanOrEqual(samples.count, 17_000, "实际 \(samples.count)")

        wait(for: [wedged], timeout: 2.0)
        XCTAssertEqual(wedgedPhase, "stop")
    }

    // MARK: - #04 双声道 48 kHz → 单声道 16 kHz 的 downmix + 重采样

    func test04_syntheticStereo48k_downmixResample_nonZero_callbackFired() throws {
        let recorder = makeRecorder { SyntheticMicBackend() }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")

        let samples = recorder.stopRecording()
        XCTAssertGreaterThanOrEqual(samples.count, 15_000, "实际 \(samples.count)")
        XCTAssertLessThanOrEqual(samples.count, 17_000, "实际 \(samples.count)")

        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertGreaterThan(peak, 0.3, "downmix/重采样后不能衰减到近零，实际峰值 \(peak)")

        XCTAssertGreaterThanOrEqual(collector.callbackCount, 1)
        XCTAssertFalse(collector.sawMainThreadCallback, "onSamplesCaptured 不应在主线程触发")
    }

    // MARK: - #05 麦克风权限被拒：可读错误，不碰后端

    func test05_deniedAuthorization_throwsMicrophoneAccessDenied() {
        let factoryCalls = NSCounter()
        let recorder = makeRecorder(status: .denied) {
            factoryCalls.increment()
            return SyntheticMicBackend()
        }

        var caught: Error?
        XCTAssertThrowsError(try recorder.startRecording()) { caught = $0 }
        guard case .microphoneAccessDenied? = caught as? AudioRecorderError else {
            return XCTFail("应抛 microphoneAccessDenied，实际 \(String(describing: caught))")
        }
        XCTAssertEqual(factoryCalls.value, 0, "权限被拒时不应创建采集后端")
        XCTAssertEqual(recorder.stopRecording(), [], "权限被拒后 stop 应返回空")
    }

    // MARK: - #07 权限未决：不拦截，照常启动

    func test07_notDeterminedAuthorization_proceedsToStart() throws {
        let factoryCalls = NSCounter()
        let recorder = makeRecorder(status: .notDetermined, accessRequester: { $0(true) }) {
            factoryCalls.increment()
            return SyntheticMicBackend()
        }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        XCTAssertNoThrow(try recorder.startRecording(), "TCC 状态未解析时不能误报权限错误")
        XCTAssertEqual(factoryCalls.value, 1, "权限未决也应照常创建采集后端")

        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")
        let samples = recorder.stopRecording()
        XCTAssertGreaterThanOrEqual(samples.count, 15_000, "实际 \(samples.count)")
        XCTAssertLessThanOrEqual(samples.count, 17_000, "实际 \(samples.count)")
    }

    // MARK: - #08 权限未决且用户不理弹窗：0.5 s 后有界报错，不带未授权设备去采集

    func test08_notDetermined_noAnswerWithin500ms_throwsPermissionPending() {
        let factoryCalls = NSCounter()
        // 永不回调 = 系统授权弹窗挂在那儿等用户操作
        let recorder = makeRecorder(status: .notDetermined, accessRequester: { _ in }) {
            factoryCalls.increment()
            return SyntheticMicBackend()
        }

        let started = Date()
        var caught: Error?
        XCTAssertThrowsError(try recorder.startRecording()) { caught = $0 }
        let elapsed = Date().timeIntervalSince(started)

        guard case .microphonePermissionPending? = caught as? AudioRecorderError else {
            return XCTFail("应抛 microphonePermissionPending，实际 \(String(describing: caught))")
        }
        XCTAssertGreaterThan(elapsed, 0.4, "应等满 0.5 s 再报错，实际 \(elapsed)s")
        XCTAssertLessThan(elapsed, 1.5, "等待必须有界，实际 \(elapsed)s")
        XCTAssertEqual(factoryCalls.value, 0, "没拿到授权就不该创建采集后端")
    }

    // MARK: - #09 权限未决且用户在弹窗里拒绝

    func test09_notDetermined_deniedInPrompt_throwsAccessDenied() {
        let factoryCalls = NSCounter()
        let recorder = makeRecorder(status: .notDetermined, accessRequester: { $0(false) }) {
            factoryCalls.increment()
            return SyntheticMicBackend()
        }

        var caught: Error?
        XCTAssertThrowsError(try recorder.startRecording()) { caught = $0 }
        guard case .microphoneAccessDenied? = caught as? AudioRecorderError else {
            return XCTFail("应抛 microphoneAccessDenied，实际 \(String(describing: caught))")
        }
        XCTAssertEqual(factoryCalls.value, 0, "被拒时不该创建采集后端")
    }

    // MARK: - #06 未启动时的并发 stop（镜像 ThreadSafetyTests #45）

    func test06_stopWithoutStart_10Concurrent_returnsEmptyFast() {
        let recorder = makeRecorder { SyntheticMicBackend() }

        let started = Date()
        let results = NSResultBox()
        DispatchQueue.concurrentPerform(iterations: 10) { _ in
            let samples = recorder.stopRecording()
            results.append(samples.isEmpty)
        }
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 0.5, "未启动时 stop 必须立即返回，实际耗时 \(elapsed)s")
        XCTAssertEqual(results.values.count, 10)
        XCTAssertTrue(results.values.allSatisfy { $0 }, "未启动时 stop 应返回空样本")
    }

    // MARK: - #10 麦克风统计：弱信号原样录下（不放大），统计基于同一份样本

    func test10_weakSignal_notAmplified_statsMatchRecordedSamples() throws {
        let recorder = makeRecorder { SyntheticMicBackend(amplitude: 0.005) }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")
        let samples = recorder.stopRecording()

        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        XCTAssertEqual(peak, 0.005, accuracy: 0.0005, "样本不得被放大，实际峰值 \(peak)")

        let stats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertEqual(stats.sampleCount, samples.count)
        XCTAssertEqual(stats.preGainPeak, peak, "统计必须与录到的样本同源")
        XCTAssertEqual(stats.preGainPeak, 0.005, accuracy: 0.0005)
        XCTAssertEqual(stats.nonZeroCount, samples.filter { $0 != 0 }.count)
    }

    // MARK: - #11 全零后端：nonZeroCount == 0

    func test11_allZeroBackend_nonZeroCountIsZero() throws {
        let recorder = makeRecorder { SyntheticMicBackend(amplitude: 0) }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")
        let samples = recorder.stopRecording()

        let stats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertGreaterThanOrEqual(stats.sampleCount, 15_000)
        XCTAssertEqual(stats.sampleCount, samples.count)
        XCTAssertEqual(stats.nonZeroCount, 0)
        XCTAssertEqual(stats.preGainPeak, 0)
    }

    // MARK: - #12 会话进行中统计为 nil；连续两场互不串

    func test12_statsNilDuringSession_independentAcrossSessions() throws {
        let callCount = NSCounter()
        let recorder = makeRecorder {
            callCount.increment() == 1 ? SyntheticMicBackend() : SyntheticMicBackend(amplitude: 0)
        }
        XCTAssertNil(recorder.lastSessionStats, "从未录过时应为 nil")

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertNil(recorder.lastSessionStats, "开始后、停止前应为 nil")
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")
        XCTAssertNil(recorder.lastSessionStats, "录音进行中应为 nil")
        let first = recorder.stopRecording()
        let firstStats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertEqual(firstStats.sampleCount, first.count)
        XCTAssertGreaterThan(firstStats.nonZeroCount, 0)
        XCTAssertGreaterThan(firstStats.preGainPeak, 0.3)

        try recorder.startRecording()
        XCTAssertNil(recorder.lastSessionStats, "新一场开始后上一场的统计必须清掉")
        XCTAssertTrue(waitForSamples(collector, atLeast: first.count + 15_000, timeout: 5.0),
                      "实际 \(collector.count)")
        let second = recorder.stopRecording()
        let secondStats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertEqual(secondStats.sampleCount, second.count, "第二场只统计自己的样本")
        XCTAssertEqual(secondStats.nonZeroCount, 0)
        XCTAssertEqual(secondStats.preGainPeak, 0)
    }

    // MARK: - #13 未 stop 就再次 start：内部收掉的旧场统计不得留到新场

    func test13_restartWithoutStop_statsStayNilUntilStop() throws {
        let recorder = makeRecorder { SyntheticMicBackend() }

        let collector = SampleCollector()
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitForSamples(collector, atLeast: 15_000, timeout: 5.0),
                      "实际 \(collector.count)")

        try recorder.startRecording()
        XCTAssertNil(recorder.lastSessionStats, "重复 start 后仍处于会话中，应为 nil")

        let samples = recorder.stopRecording()
        let stats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertEqual(stats.sampleCount, samples.count)
    }
}

// MARK: - 小工具

private final class NSCounter {
    private let lock = NSLock()
    private var _value = 0

    var value: Int { lock.lock(); defer { lock.unlock() }; return _value }

    @discardableResult
    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        _value += 1
        return _value
    }
}

private final class NSResultBox {
    private let lock = NSLock()
    private var _values: [Bool] = []

    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return _values }

    func append(_ value: Bool) {
        lock.lock(); _values.append(value); lock.unlock()
    }
}
