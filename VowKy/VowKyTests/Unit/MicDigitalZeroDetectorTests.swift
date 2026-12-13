import AVFoundation
import XCTest
@testable import VowKy

// MARK: - 麦克风数字全零检测（只认精确 0，只在状态翻转时出事件）

final class MicDigitalZeroDetectorTests: XCTestCase {

    private func zeros(_ count: Int) -> [Float] {
        [Float](repeating: 0, count: count)
    }

    // MARK: - 检测器

    func test01_belowThreshold_noEvent_thenReachingThreshold_detectedNeverHadSignal() {
        var detector = MicDigitalZeroDetector()
        XCTAssertNil(detector.ingest(zeros(47_999)), "差 1 个样本不到 3 s，不报")
        XCTAssertEqual(detector.ingest(zeros(1)), .detected(neverHadSignal: true))
    }

    func test02_singleBufferAtThreshold_detected() {
        var detector = MicDigitalZeroDetector()
        XCTAssertEqual(MicDigitalZeroDetector.thresholdSamples, 48_000)
        XCTAssertEqual(detector.ingest(zeros(48_000)), .detected(neverHadSignal: true))
    }

    func test03_signalThenZeros_detectedHadSignal() {
        var detector = MicDigitalZeroDetector()
        XCTAssertNil(detector.ingest([0.2, -0.1, 0.05]))
        XCTAssertTrue(detector.hasSeenNonZero)
        XCTAssertNil(detector.ingest(zeros(47_999)))
        XCTAssertEqual(detector.ingest(zeros(1)), .detected(neverHadSignal: false))
    }

    func test04b_rearm_afterDetected_needsAnotherFullWindow_noCleared() {
        // 换了采集来源后重新计 3 s：不报 cleared，见过信号的记忆保留
        var detector = MicDigitalZeroDetector()
        XCTAssertNil(detector.ingest([0.2]))
        XCTAssertEqual(detector.ingest(zeros(48_000)), .detected(neverHadSignal: false))
        detector.rearm()
        XCTAssertNil(detector.ingest(zeros(47_999)), "重新计时后不到 3 s 不报")
        XCTAssertEqual(detector.ingest(zeros(1)), .detected(neverHadSignal: false))
        detector.rearm()
        XCTAssertNil(detector.ingest([0.1]), "重新计时后来了信号：本来就没在告警，不报 cleared")
    }

    func test04_trailingZerosOfSignalBuffer_countTowardRun() {
        // 有声 buffer 末尾的零也算进连续零：1 000 + 47 000 = 48 000
        var detector = MicDigitalZeroDetector()
        XCTAssertNil(detector.ingest([0.3] + zeros(1_000)))
        XCTAssertEqual(detector.ingest(zeros(47_000)), .detected(neverHadSignal: false))
    }

    func test05_singleNonZeroWhileReporting_clearedExactlyOnce() {
        var detector = MicDigitalZeroDetector()
        XCTAssertEqual(detector.ingest(zeros(48_000)), .detected(neverHadSignal: true))
        XCTAssertNil(detector.ingest(zeros(16_000)), "持续全零不重复报")

        XCTAssertEqual(detector.ingest(zeros(10) + [0.01] + zeros(10)), .cleared)
        XCTAssertNil(detector.ingest([0.2, 0.3]), "已恢复后不再重复报 cleared")
        XCTAssertNil(detector.ingest([0.01]))
    }

    func test06_tinyValue_isSignal_notZero() {
        var detector = MicDigitalZeroDetector()
        XCTAssertNil(detector.ingest([Float](repeating: 1e-9, count: 96_000)),
                     "1e-9 是真实底噪，不是数字全零")
        XCTAssertTrue(detector.hasSeenNonZero)
    }

    func test07_tinyValue_clearsReporting() {
        var detector = MicDigitalZeroDetector()
        XCTAssertEqual(detector.ingest(zeros(48_000)), .detected(neverHadSignal: true))
        XCTAssertEqual(detector.ingest([1e-9]), .cleared)
    }

    func test08_detectAgainAfterClear_reportsHadSignal() {
        var detector = MicDigitalZeroDetector()
        XCTAssertEqual(detector.ingest(zeros(48_000)), .detected(neverHadSignal: true))
        XCTAssertEqual(detector.ingest([0.1]), .cleared)
        XCTAssertNil(detector.ingest(zeros(47_999)))
        XCTAssertEqual(detector.ingest(zeros(1)), .detected(neverHadSignal: false))
    }

    func test09_negativeZero_countsAsZero() {
        var detector = MicDigitalZeroDetector()
        XCTAssertEqual(detector.ingest([Float](repeating: -0.0, count: 48_000)),
                       .detected(neverHadSignal: true))
    }

    // MARK: - 信号链接线：ingest 返回事件，统计不受影响

    func test10_chainIngest_returnsDetectorEvents_statsUnchanged() {
        var chain = MicSignalChain()
        XCTAssertNil(chain.ingest(zeros(47_999)))
        XCTAssertEqual(chain.ingest(zeros(1)), .detected(neverHadSignal: true))
        XCTAssertNil(chain.ingest(zeros(1_600)))
        XCTAssertEqual(chain.ingest([0, 0.4, 0]), .cleared)
        XCTAssertEqual(chain.stats, MicCaptureStats(sampleCount: 49_603, nonZeroCount: 1, preGainPeak: 0.4))
    }

    // MARK: - AudioRecorder：处理队列上、紧跟同批 onSamplesCaptured 之后回调

    func test11_audioRecorder_reportsDetectedThenCleared_afterSamplesDelivered() throws {
        let recorder = AudioRecorder(
            backendFactory: { ZeroThenToneMicBackend() },
            timeouts: .init(start: 0.3, stop: 0.3),
            authorizationStatusProvider: { .authorized },
            accessRequester: { $0(true) }
        )
        let log = EventLog()
        recorder.onSamplesCaptured = { log.recordSamples($0) }
        recorder.onMicDigitalZeroChange = { log.recordEvent($0) }

        try recorder.startRecording()
        XCTAssertTrue(log.waitForEvents(count: 2, timeout: 5.0), "实际事件 \(log.events)")
        let samples = recorder.stopRecording()

        XCTAssertEqual(log.events.map(\.event), [.detected(neverHadSignal: true), .cleared])
        let detected = log.events[0]
        XCTAssertGreaterThanOrEqual(detected.samplesDeliveredBefore, MicDigitalZeroDetector.thresholdSamples,
                                    "触发事件的那批样本必须先经 onSamplesCaptured 送出")
        XCTAssertFalse(detected.onMain, "回调在处理队列上，不在主线程")
        XCTAssertFalse(log.events[1].onMain)

        let stats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertEqual(stats.sampleCount, samples.count, "统计与样本同源")
        XCTAssertGreaterThan(stats.nonZeroCount, 0)
    }
}

// MARK: - 测试替身

/// 48 kHz 单声道：先 4 s 精确 0，再 1 s 0.3 幅度的 440 Hz 正弦。
private final class ZeroThenToneMicBackend: MicCaptureBackend {
    private static let sampleRate: Double = 48_000
    private static let zeroFrames = 192_000
    private static let toneFrames = 48_000
    private static let blockFrames = 1024

    private let queue = DispatchQueue(label: "test.zeroThenTone.mic")
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: ZeroThenToneMicBackend.sampleRate,
        channels: 1,
        interleaved: false
    )!

    var nativeFormat: AVAudioFormat? { format }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let fmt = format
        queue.async {
            let total = Self.zeroFrames + Self.toneFrames
            let increment = 2.0 * Double.pi * 440.0 / Self.sampleRate
            var emitted = 0
            while emitted < total {
                let frames = min(Self.blockFrames, total - emitted)
                guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames)),
                      let channels = buffer.floatChannelData else { return }
                buffer.frameLength = AVAudioFrameCount(frames)
                for i in 0..<frames {
                    let index = emitted + i
                    channels[0][i] = index < Self.zeroFrames
                        ? 0
                        : Float(sin(Double(index - Self.zeroFrames) * increment)) * 0.3
                }
                emitted += frames
                onBuffer(buffer)
            }
        }
    }

    func stop() {
        queue.sync {}
    }
}

/// 跨线程记录样本回调与全零事件的先后。
private final class EventLog {
    struct Entry {
        let event: MicDigitalZeroEvent
        let samplesDeliveredBefore: Int
        let onMain: Bool
    }

    private let lock = NSLock()
    private var delivered = 0
    private var _events: [Entry] = []

    var events: [Entry] { lock.lock(); defer { lock.unlock() }; return _events }

    func recordSamples(_ samples: [Float]) {
        lock.lock(); delivered += samples.count; lock.unlock()
    }

    func recordEvent(_ event: MicDigitalZeroEvent) {
        let onMain = Thread.isMainThread
        lock.lock()
        _events.append(Entry(event: event, samplesDeliveredBefore: delivered, onMain: onMain))
        lock.unlock()
    }

    func waitForEvents(count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(timeout))
        while Date() < deadline {
            if events.count >= count { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return events.count >= count
    }
}
