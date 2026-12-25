import XCTest
@testable import VowKy

/// 混合模式的组合 recorder:启动顺序与回滚、两路混音累积、暂停转发、静音上报转发。
/// 两路都是 MockAudioRecorder,不碰真实音频设备。
@available(macOS 14.4, *)
final class CompositeAudioRecorderTests: XCTestCase {

    private var mic: MockAudioRecorder!
    private var system: MockAudioRecorder!
    private var composite: CompositeAudioRecorder!

    override func setUp() {
        super.setUp()
        mic = MockAudioRecorder()
        system = MockAudioRecorder()
        composite = CompositeAudioRecorder(micRecorder: mic, systemRecorder: system)
    }

    override func tearDown() {
        composite = nil
        mic = nil
        system = nil
        super.tearDown()
    }

    func test01_systemStartFailure_recordsMicrophoneOnlyAndWarns() throws {
        // 没选过来源的人默认就是混合:系统声音起不来,麦克风照样录,界面亮「未检测到系统声音」
        system.shouldThrowOnStart = true
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 10)]
        var delivered: [Float] = []
        var silence: [Bool] = []
        composite.onSamplesCaptured = { delivered += $0 }
        composite.onSystemAudioSilenceChange = { silence.append($0) }

        try composite.startRecording()
        let samples = composite.stopRecording()

        XCTAssertEqual(system.startCallCount, 1)
        XCTAssertEqual(mic.startCallCount, 1)
        XCTAssertEqual(samples, Array(repeating: 0.1, count: 10))
        XCTAssertEqual(delivered.count, 10, "麦克风的声音要实时送出去,不能等一路根本不来的系统声音")
        XCTAssertEqual(silence, [true])
    }

    func test01b_bothFail_throwsMicError() {
        system.shouldThrowOnStart = true
        mic.shouldThrowOnStart = true
        mic.startError = NSError(domain: "Test", code: 7)
        XCTAssertThrowsError(try composite.startRecording()) { XCTAssertEqual(($0 as NSError).code, 7) }
        XCTAssertEqual(system.stopCallCount, 0, "没起来的不用停")
    }

    func test01c_systemBackNextSession_mixesAgain() throws {
        system.shouldThrowOnStart = true
        try composite.startRecording()
        _ = composite.stopRecording()

        system.shouldThrowOnStart = false
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 4)]
        system.samplesToEmitOnStart = [Array(repeating: 0.2, count: 4)]
        try composite.startRecording()
        let second = composite.stopRecording()
        XCTAssertEqual(second.count, 4)
        XCTAssertEqual(second[0], 0.3, accuracy: 1e-6)
    }

    /// 录到一半系统声音断了(一个样本都不再来):麦克风那份一个样本不少,边录边送出去,10 秒后亮提醒。
    func test01d_systemStopsMidway_microphoneLosesNothing_andWarns() throws {
        var delivered = 0
        var silence: [Bool] = []
        composite.onSamplesCaptured = { delivered += $0.count }
        composite.onSystemAudioSilenceChange = { silence.append($0) }
        try composite.startRecording()

        let second = 16_000
        for i in 0..<20 {   // 麦克风录 20 秒,系统声音只来了前 3 秒
            mic.onSamplesCaptured?(Array(repeating: 0.1, count: second))
            if i < 3 { system.onSamplesCaptured?(Array(repeating: 0.2, count: second)) }
        }
        let samples = composite.stopRecording()

        XCTAssertEqual(samples.count, 20 * second, "麦克风那份一秒不少")
        XCTAssertEqual(samples[0], 0.3, accuracy: 1e-6)
        XCTAssertEqual(samples[3 * second - 1], 0.3, accuracy: 1e-6)
        XCTAssertTrue(samples[(3 * second)...].allSatisfy { abs($0 - 0.1) < 1e-6 }, "断了以后只剩麦克风,时间轴不错位")
        XCTAssertEqual(delivered, samples.count, "实时送出去的和停止时交回的一样多")
        XCTAssertEqual(silence, [true])
    }

    /// 断了又接上:提醒撤掉,两路继续混。
    func test01e_systemComesBack_clearsWarning() throws {
        var silence: [Bool] = []
        composite.onSystemAudioSilenceChange = { silence.append($0) }
        try composite.startRecording()
        for _ in 0..<11 { mic.onSamplesCaptured?(Array(repeating: 0.1, count: 16_000)) }
        system.onSamplesCaptured?(Array(repeating: 0.2, count: 16_000))
        let samples = composite.stopRecording()
        XCTAssertEqual(silence, [true, false])
        XCTAssertEqual(samples.count, 11 * 16_000)
        XCTAssertEqual(samples[10 * 16_000 - 1], 0.1, accuracy: 1e-6)
        XCTAssertEqual(samples[10 * 16_000], 0.3, accuracy: 1e-6, "接回来的声音和麦克风的「现在」对上")
    }

    /// 系统声音先起、麦克风晚 1 秒才来:先来的那 1 秒照样录进去,之后两路对齐,不会一直错开 1 秒。
    func test01f_systemLeads_thenAligned() throws {
        try composite.startRecording()
        for _ in 0..<10 { system.onSamplesCaptured?(Array(repeating: 0.2, count: 1_600)) }
        for _ in 0..<10 {
            mic.onSamplesCaptured?(Array(repeating: 0.1, count: 1_600))
            system.onSamplesCaptured?(Array(repeating: 0.2, count: 1_600))
        }
        let samples = composite.stopRecording()
        XCTAssertEqual(samples[14_399], 0.2, accuracy: 1e-6)
        XCTAssertEqual(samples[14_400], 0.3, accuracy: 1e-6)
        XCTAssertLessThanOrEqual(samples.count, 14_400 + 11 * 1_600)
        XCTAssertGreaterThanOrEqual(samples.count, 14_400 + 10 * 1_600)
    }

    /// 录到一半麦克风断了(耳机没电、USB 拔了):有系统声音在,波形照动,要亮提醒;已录的留着,不能当空录音丢掉。
    func test01g_micStopsMidway_warns_andClearsWhenBack() throws {
        let (reported, box) = collectMicZeroEvents(expected: 2)
        try composite.startRecording()
        mic.onSamplesCaptured?(Array(repeating: 0.1, count: 16_000))
        for _ in 0..<12 { system.onSamplesCaptured?(Array(repeating: 0.2, count: 16_000)) }
        mic.onSamplesCaptured?(Array(repeating: 0.1, count: 16_000))
        wait(for: [reported], timeout: 5)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: false), .cleared])
        XCTAssertEqual(composite.stopRecording().count, 12 * 16_000, "系统声音一秒不少")
    }

    func test02_micStartFailure_rollsBackSystemAndRethrows() {
        mic.shouldThrowOnStart = true
        mic.startError = NSError(domain: "Test", code: 7, userInfo: [NSLocalizedDescriptionKey: "麦克风启动失败"])

        XCTAssertThrowsError(try composite.startRecording()) { error in
            XCTAssertEqual((error as NSError).code, 7)
        }
        XCTAssertEqual(system.startCallCount, 1)
        XCTAssertEqual(system.stopCallCount, 1, "麦克风失败必须把已启动的系统声音停掉")
    }

    func test03_mixesBothStreams_andAccumulatesForStop() throws {
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 10)]
        system.samplesToEmitOnStart = [Array(repeating: 0.2, count: 10)]

        var delivered: [[Float]] = []
        composite.onSamplesCaptured = { delivered.append($0) }

        try composite.startRecording()
        let samples = composite.stopRecording()

        XCTAssertEqual(samples.count, 10)
        for sample in samples {
            XCTAssertEqual(sample, 0.3, accuracy: 1e-6)
        }
        XCTAssertEqual(delivered.flatMap { $0 }.count, 10, "混音段必须实时回调出去(下游 AsyncStream 消费)")
    }

    func test04_unevenStreams_tailFlushedOnStop() throws {
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 10)]
        system.samplesToEmitOnStart = [Array(repeating: 0.2, count: 6)]

        try composite.startRecording()
        let samples = composite.stopRecording()

        XCTAssertEqual(samples.count, 10, "对齐段 6 个 + 清尾 4 个,一个样本都不丢")
        XCTAssertEqual(samples[0], 0.3, accuracy: 1e-6)
        XCTAssertEqual(samples[5], 0.3, accuracy: 1e-6)
        XCTAssertEqual(samples[6], 0.1, accuracy: 1e-6, "系统声音已尽,尾段按静音补齐只剩麦克风")
        XCTAssertEqual(samples[9], 0.1, accuracy: 1e-6)
    }

    func test05_stopReturnsCompositeAccumulation_notChildSamples() throws {
        mic.samplesResult = Array(repeating: 0.9, count: 100)
        system.samplesResult = Array(repeating: 0.9, count: 100)
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 4)]
        system.samplesToEmitOnStart = [Array(repeating: 0.2, count: 4)]

        try composite.startRecording()
        let samples = composite.stopRecording()

        XCTAssertEqual(samples.count, 4, "子 recorder 自己累积的返回值必须丢弃")
        XCTAssertEqual(mic.stopCallCount, 1)
        XCTAssertEqual(system.stopCallCount, 1)
    }

    func test06_secondSessionStartsClean() throws {
        mic.samplesToEmitOnStart = [Array(repeating: 0.1, count: 4)]
        system.samplesToEmitOnStart = [Array(repeating: 0.2, count: 4)]

        try composite.startRecording()
        _ = composite.stopRecording()
        try composite.startRecording()
        let second = composite.stopRecording()

        XCTAssertEqual(second.count, 4, "上一会话的样本不得残留")
    }

    func test07_pauseResume_forwardsToBothRecorders() throws {
        try composite.startRecording()

        composite.pauseRecording()
        XCTAssertTrue(composite.isPaused)
        XCTAssertEqual(mic.pauseCallCount, 1)
        XCTAssertEqual(system.pauseCallCount, 1)

        composite.resumeRecording()
        XCTAssertFalse(composite.isPaused)
        XCTAssertEqual(mic.resumeCallCount, 1)
        XCTAssertEqual(system.resumeCallCount, 1)
    }

    func test08_audioLevel_isMaxOfBothRecorders() {
        mic.audioLevel = 0.2
        system.audioLevel = 0.7
        XCTAssertEqual(composite.audioLevel, 0.7, accuracy: 1e-6)

        mic.audioLevel = 0.9
        XCTAssertEqual(composite.audioLevel, 0.9, accuracy: 1e-6)
    }

    func test09_silenceReportFromSystemRecorder_isForwarded() {
        var reported: [Bool] = []
        composite.onSystemAudioSilenceChange = { reported.append($0) }

        system.onSystemAudioSilenceChange?(true)
        system.onSystemAudioSilenceChange?(false)

        XCTAssertEqual(reported, [true, false])
    }

    func test10_silenceReportFromMicRecorder_isNotForwarded() {
        var reported: [Bool] = []
        composite.onSystemAudioSilenceChange = { reported.append($0) }

        // 麦克风一路不接静音告警(告警只描述系统声音路)
        XCTAssertNil(mic.onSystemAudioSilenceChange)
        XCTAssertTrue(reported.isEmpty)
    }

    // MARK: - 麦克风数字全零上报转发

    /// 收集转发出来的全零事件(本类 processingQueue 上回调)。
    private func collectMicZeroEvents(expected count: Int) -> (XCTestExpectation, ZeroEventBox) {
        let box = ZeroEventBox()
        let forwarded = expectation(description: "mic digital zero forwarded")
        forwarded.expectedFulfillmentCount = count
        forwarded.assertForOverFulfill = true
        composite.onMicDigitalZeroChange = { event in
            box.append(event)
            forwarded.fulfill()
        }
        return (forwarded, box)
    }

    func test11_micDigitalZeroFromMicRecorder_isForwarded() {
        let (forwarded, box) = collectMicZeroEvents(expected: 2)

        mic.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        mic.onMicDigitalZeroChange?(.cleared)

        wait(for: [forwarded], timeout: 1.0)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: true), .cleared])
    }

    func test12_micDigitalZeroFromSystemRecorder_isNotForwarded() {
        // 只订阅麦克风一路;系统声音一路的全零由它自己的静音告警描述
        XCTAssertNotNil(mic.onMicDigitalZeroChange)
        XCTAssertNil(system.onMicDigitalZeroChange)

        var reported: [MicDigitalZeroEvent] = []
        composite.onMicDigitalZeroChange = { reported.append($0) }
        system.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        _ = composite.stopRecording()  // 处理队列屏障
        XCTAssertTrue(reported.isEmpty)
    }

    func test13_systemHadSignalBeforeMicZero_forwardsHadSignal() throws {
        system.samplesToEmitOnStart = [[0, 0, 0.2, 0]]
        mic.samplesToEmitOnStart = [[0, 0, 0, 0]]
        let (forwarded, box) = collectMicZeroEvents(expected: 1)

        try composite.startRecording()
        mic.onMicDigitalZeroChange?(.detected(neverHadSignal: true))

        wait(for: [forwarded], timeout: 1.0)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: false)],
                       "系统声音一路已录到内容:不是「整场无信号」,绝不能被当成空录音丢弃")
    }

    func test14_bothStreamsAllZero_forwardsNeverHadSignal() throws {
        system.samplesToEmitOnStart = [[0, 0, 0, 0]]
        mic.samplesToEmitOnStart = [[0, 0, 0, 0]]
        let (forwarded, box) = collectMicZeroEvents(expected: 1)

        try composite.startRecording()
        mic.onMicDigitalZeroChange?(.detected(neverHadSignal: true))

        wait(for: [forwarded], timeout: 1.0)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: true)])
    }

    func test15_micHadSignal_staysHadSignal() throws {
        system.samplesToEmitOnStart = [[0, 0]]
        let (forwarded, box) = collectMicZeroEvents(expected: 1)

        try composite.startRecording()
        mic.onMicDigitalZeroChange?(.detected(neverHadSignal: false))

        wait(for: [forwarded], timeout: 1.0)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: false)])
    }

    func test16_systemSignalFlag_resetsOnNewSession() throws {
        system.samplesToEmitOnStart = [[0.3, 0.3]]
        try composite.startRecording()
        _ = composite.stopRecording()

        system.samplesToEmitOnStart = [[0, 0]]
        let (forwarded, box) = collectMicZeroEvents(expected: 1)
        try composite.startRecording()
        mic.onMicDigitalZeroChange?(.detected(neverHadSignal: true))

        wait(for: [forwarded], timeout: 1.0)
        XCTAssertEqual(box.events, [.detected(neverHadSignal: true)], "上一场系统声音的信号不得带进新一场")
    }
}

/// 跨线程收集全零事件。
private final class ZeroEventBox {
    private let lock = NSLock()
    private var _events: [MicDigitalZeroEvent] = []

    var events: [MicDigitalZeroEvent] { lock.lock(); defer { lock.unlock() }; return _events }

    func append(_ event: MicDigitalZeroEvent) {
        lock.lock(); _events.append(event); lock.unlock()
    }
}
