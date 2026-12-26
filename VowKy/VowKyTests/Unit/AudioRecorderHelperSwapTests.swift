import AVFoundation
import XCTest
@testable import VowKy

// MARK: - 录到一半变全零 → 换辅助进程接着录（不需要真麦克风，也不起真辅助进程）
//
// 2026-11-25 事故：微信通话挂断后，系统给 VowKy 进程的麦克风处理坏成「输入有声、输出恒 0」，同一进程里怎么重开都没用，
// 录音转写白录 35 分钟。修复不变量：
// 1) 本场出过声后又连续 3 s 全零 → 不上报、不打断本场，换到新的辅助进程后端，样本接着进同一场；
// 2) 新来源出声 → 判本进程处理已坏，之后各场直接用辅助进程；新来源仍全零 → 照常上报一次，不来回换；
// 3) 开场即全零不换（沿用上层原路径），没有辅助进程工厂时行为与改动前一致；
// 4) 换的途中本场停了 → 刚起的辅助进程必须收掉；辅助进程意外断流 → 再换一个新的。

// MARK: - 测试替身

/// 按剧本持续送样本的后端：先 `signalSeconds` 秒有声（signalSeconds = .infinity 即一直有声），之后全零；
/// 约 10 倍实时速度送 48 kHz 单声道，stop 前一直送。
private final class ScriptedStreamBackend: MicCaptureBackend, MicCaptureBackendFailureReporting {
    static let sampleRate: Double = 48_000
    static let blockFrames = 960

    let name: String
    private let signalSeconds: Double
    private let amplitude: Float
    private let startDelay: TimeInterval
    private let failStart: Bool
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var running = false
    private var _startCount = 0
    private var _stopCount = 0
    private var _framesSent = 0
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    var onUnexpectedStop: (() -> Void)?

    init(name: String, signalSeconds: Double, amplitude: Float = 0.3, startDelay: TimeInterval = 0, failStart: Bool = false) {
        self.name = name
        self.signalSeconds = signalSeconds
        self.amplitude = amplitude
        self.startDelay = startDelay
        self.failStart = failStart
        self.queue = DispatchQueue(label: "test.scripted.\(name)")
    }

    var startCount: Int { lock.lock(); defer { lock.unlock() }; return _startCount }
    var stopCount: Int { lock.lock(); defer { lock.unlock() }; return _stopCount }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var nativeFormat: AVAudioFormat? { format }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        lock.lock(); _startCount += 1; lock.unlock()
        if startDelay > 0 { Thread.sleep(forTimeInterval: startDelay) }
        if failStart { throw AudioRecorderError.captureStartFailed(nil) }
        lock.lock(); running = true; lock.unlock()
        let fmt = format
        let signalFrames = signalSeconds.isInfinite ? Int.max : Int(signalSeconds * Self.sampleRate)
        let level = amplitude
        queue.async { [weak self] in
            var phase = 0.0
            let increment = 2.0 * Double.pi * 440.0 / Self.sampleRate
            while let self, self.isRunning {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.blockFrames)),
                      let data = buffer.floatChannelData else { return }
                buffer.frameLength = AVAudioFrameCount(Self.blockFrames)
                self.lock.lock(); let sent = self._framesSent; self._framesSent += Self.blockFrames; self.lock.unlock()
                for i in 0..<Self.blockFrames {
                    data[0][i] = sent + i < signalFrames ? Float(sin(phase)) * level : 0
                    phase += increment
                }
                onBuffer(buffer)
                usleep(2_000)   // 960 帧 = 20 ms 音频，2 ms 送一块 ≈ 10 倍实时
            }
        }
    }

    func stop() {
        lock.lock(); _stopCount += 1; running = false; lock.unlock()
        queue.sync {}
    }

    /// 模拟辅助进程崩了：停止送样本并上报意外断流
    func crash() {
        lock.lock(); running = false; lock.unlock()
        queue.sync {}
        onUnexpectedStop?()
    }
}

/// 记下工厂造出的每个后端
private final class BackendLog {
    private let lock = NSLock()
    private var _made: [ScriptedStreamBackend] = []
    var made: [ScriptedStreamBackend] { lock.lock(); defer { lock.unlock() }; return _made }
    func add(_ b: ScriptedStreamBackend) -> ScriptedStreamBackend { lock.lock(); _made.append(b); lock.unlock(); return b }
}

private final class EventLog {
    private let lock = NSLock()
    private var _events: [MicDigitalZeroEvent] = []
    var events: [MicDigitalZeroEvent] { lock.lock(); defer { lock.unlock() }; return _events }
    func add(_ e: MicDigitalZeroEvent) { lock.lock(); _events.append(e); lock.unlock() }
}

/// 收样本：总数、以及「出现过一段 ≥ minZeroRun 的全零之后又出现非零」
private final class StreamCollector {
    private let lock = NSLock()
    private var _count = 0
    private var _zeroRun = 0
    private var _maxZeroRun = 0
    private var _signalAfterZeroRun = false
    private let minZeroRun: Int

    init(minZeroRun: Int = 16_000) { self.minZeroRun = minZeroRun }

    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    var signalAfterZeroRun: Bool { lock.lock(); defer { lock.unlock() }; return _signalAfterZeroRun }

    func record(_ samples: [Float]) {
        lock.lock(); defer { lock.unlock() }
        _count += samples.count
        for v in samples {
            if v == 0 {
                _zeroRun += 1
                _maxZeroRun = max(_maxZeroRun, _zeroRun)
            } else {
                if _maxZeroRun >= minZeroRun { _signalAfterZeroRun = true }
                _zeroRun = 0
            }
        }
    }
}

// MARK: - 测试

final class AudioRecorderHelperSwapTests: XCTestCase {

    private func makeRecorder(
        route: MicCaptureRoute,
        inProcess: @escaping AudioRecorder.BackendFactory,
        helper: AudioRecorder.BackendFactory?
    ) -> AudioRecorder {
        AudioRecorder(
            backendFactory: inProcess,
            helperBackendFactory: helper,
            route: route,
            timeouts: .init(start: 2, stop: 2),
            authorizationStatusProvider: { .authorized },
            accessRequester: { $0(true) }
        )
    }

    private func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(timeout))
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }

    // MARK: - #01 录到一半变全零：换到辅助进程，不上报，样本接着进同一场

    func test01_midSessionZero_movesToHelper_noEventReported_samplesContinue() throws {
        let route = MicCaptureRoute()
        let inLog = BackendLog(), helperLog = BackendLog(), events = EventLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { inLog.add(ScriptedStreamBackend(name: "in", signalSeconds: 1)) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: .infinity)) }
        )
        let collector = StreamCollector()
        recorder.onSamplesCaptured = { collector.record($0) }
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { collector.signalAfterZeroRun }, "换过去之后必须又有声音进同一场")
        // 旧后端收完才开始认新来源的声音，一出声就停会抢在前面
        XCTAssertTrue(waitUntil(5) { route.prefersHelper }, "辅助进程出声 → 判本进程处理已坏")
        _ = recorder.stopRecording()

        XCTAssertEqual(inLog.made.count, 1)
        XCTAssertEqual(helperLog.made.count, 1, "只换一次")
        XCTAssertEqual(inLog.made.first?.stopCount, 1, "进程内后端换下来要收掉")
        XCTAssertEqual(helperLog.made.first?.stopCount, 1, "stop 收的是换上来的辅助进程")
        XCTAssertEqual(events.events, [], "换成功就不该上报全零（上层不弹告警、不重启）")
        XCTAssertTrue(route.prefersHelper, "辅助进程出声 → 判本进程处理已坏")
        let stats = try XCTUnwrap(recorder.lastSessionStats)
        XCTAssertGreaterThan(stats.nonZeroCount, 0)
    }

    // MARK: - #02 辅助进程也全零：照常上报一次，不来回换

    func test02_helperAlsoZero_reportsDetectedOnce_noSecondSwap() throws {
        let route = MicCaptureRoute()
        let helperLog = BackendLog(), events = EventLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { ScriptedStreamBackend(name: "in", signalSeconds: 1) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: 0)) }
        )
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { !events.events.isEmpty }, "辅助进程也全零 → 必须上报")
        // 再等一个检测窗口，确认既不重复上报也不再换
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        _ = recorder.stopRecording()

        XCTAssertEqual(events.events, [.detected(neverHadSignal: false)])
        XCTAssertEqual(helperLog.made.count, 1)
        XCTAssertFalse(route.prefersHelper, "辅助进程没出过声，不能判本进程处理已坏")
    }

    // MARK: - #03 开场即全零：不换，照旧上报（上层走丢弃空录音 / 听写报错的原路径）

    func test03_zeroFromStart_notSwapped_reportedNeverHadSignal() throws {
        let route = MicCaptureRoute()
        let helperLog = BackendLog(), events = EventLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { ScriptedStreamBackend(name: "in", signalSeconds: 0) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: .infinity)) }
        )
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { !events.events.isEmpty })
        _ = recorder.stopRecording()

        XCTAssertEqual(events.events, [.detected(neverHadSignal: true)])
        XCTAssertEqual(helperLog.made.count, 0)
    }

    // MARK: - #04 没有辅助进程工厂：与改动前一致

    func test04_noHelperFactory_midSessionZero_reportedAsBefore() throws {
        let events = EventLog()
        let recorder = makeRecorder(
            route: MicCaptureRoute(),
            inProcess: { ScriptedStreamBackend(name: "in", signalSeconds: 1) },
            helper: nil
        )
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { !events.events.isEmpty })
        _ = recorder.stopRecording()

        XCTAssertEqual(events.events, [.detected(neverHadSignal: false)])
    }

    // MARK: - #05 判坏之后：下一场直接用辅助进程

    func test05_afterSwap_nextSessionStartsOnHelper() throws {
        let route = MicCaptureRoute()
        let inLog = BackendLog(), helperLog = BackendLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { inLog.add(ScriptedStreamBackend(name: "in", signalSeconds: 1)) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: .infinity)) }
        )
        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { route.prefersHelper })
        _ = recorder.stopRecording()

        let collector = StreamCollector(minZeroRun: 1)
        recorder.onSamplesCaptured = { collector.record($0) }
        try recorder.startRecording()
        XCTAssertTrue(waitUntil(3) { collector.count >= 16_000 })
        _ = recorder.stopRecording()

        XCTAssertEqual(inLog.made.count, 1, "第二场不再碰进程内后端")
        XCTAssertEqual(helperLog.made.count, 2)
        XCTAssertGreaterThan(try XCTUnwrap(recorder.lastSessionStats).nonZeroCount, 0)
    }

    // MARK: - #06 换的途中停了：刚起的辅助进程必须收掉，不留占着麦克风的进程

    func test06_stopWhileHelperStarting_helperStoppedAndNotInstalled() throws {
        let route = MicCaptureRoute()
        let inLog = BackendLog(), helperLog = BackendLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { inLog.add(ScriptedStreamBackend(name: "in", signalSeconds: 1)) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: .infinity, startDelay: 0.6)) }
        )
        try recorder.startRecording()
        XCTAssertTrue(waitUntil(5) { helperLog.made.first?.startCount == 1 }, "等到换进程开始")
        _ = recorder.stopRecording()

        XCTAssertTrue(waitUntil(3) { helperLog.made.first?.stopCount == 1 }, "辅助进程起好后发现本场已停 → 收掉")
        XCTAssertEqual(helperLog.made.first?.isRunning, false)
        XCTAssertEqual(inLog.made.first?.stopCount, 1)
        XCTAssertFalse(route.prefersHelper)
    }

    // MARK: - #07 辅助进程意外断流：再换一个新的，样本接着来

    func test07_helperCrash_swapsToAnotherHelper() throws {
        let route = MicCaptureRoute()
        route.setPrefersHelper(true)
        let helperLog = BackendLog(), events = EventLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { XCTFail("判坏后不该再用进程内后端"); return ScriptedStreamBackend(name: "in", signalSeconds: 0) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper\(helperLog.made.count)", signalSeconds: .infinity)) }
        )
        let collector = StreamCollector(minZeroRun: 1)
        recorder.onSamplesCaptured = { collector.record($0) }
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(3) { collector.count >= 16_000 })
        helperLog.made[0].crash()
        let before = collector.count
        XCTAssertTrue(waitUntil(5) { helperLog.made.count == 2 && collector.count >= before + 16_000 },
                      "断流后要换新的辅助进程并接着出样本")
        _ = recorder.stopRecording()

        XCTAssertEqual(events.events, [])
        XCTAssertEqual(helperLog.made[1].stopCount, 1)
    }

    /// 辅助进程断了、换新的又起不来：再也不会有样本，全零检测看不到，必须报出来，不能静悄悄地录不到。
    func test07b_helperCrash_replacementFails_isReported() throws {
        let route = MicCaptureRoute()
        route.setPrefersHelper(true)
        let helperLog = BackendLog(), events = EventLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { ScriptedStreamBackend(name: "in", signalSeconds: 0) },
            helper: { helperLog.add(ScriptedStreamBackend(name: "helper", signalSeconds: .infinity, failStart: !helperLog.made.isEmpty)) }
        )
        let collector = StreamCollector(minZeroRun: 1)
        recorder.onSamplesCaptured = { collector.record($0) }
        recorder.onMicDigitalZeroChange = { events.add($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(3) { collector.count >= 16_000 })
        helperLog.made[0].crash()
        XCTAssertTrue(waitUntil(5) { !events.events.isEmpty })
        _ = recorder.stopRecording()
        XCTAssertEqual(events.events, [.detected(neverHadSignal: false)])
    }

    // MARK: - #08 判坏后辅助进程起不来：退回进程内，且以后不再优先用它

    func test08_helperPrimaryFailsToStart_fallsBackToInProcess() throws {
        let route = MicCaptureRoute()
        route.setPrefersHelper(true)
        let inLog = BackendLog()
        let recorder = makeRecorder(
            route: route,
            inProcess: { inLog.add(ScriptedStreamBackend(name: "in", signalSeconds: .infinity)) },
            helper: { ScriptedStreamBackend(name: "helper", signalSeconds: .infinity, failStart: true) }
        )
        let collector = StreamCollector(minZeroRun: 1)
        recorder.onSamplesCaptured = { collector.record($0) }

        try recorder.startRecording()
        XCTAssertTrue(waitUntil(3) { collector.count >= 16_000 })
        _ = recorder.stopRecording()

        XCTAssertEqual(inLog.made.count, 1)
        XCTAssertFalse(route.prefersHelper)
    }
}

// MARK: - 线协议

final class MicHelperWireTests: XCTestCase {

    func test01_audioRoundTrip_threeChannels() {
        let chunk = MicHelperAudioChunk(sampleRate: 48_000, channels: [[0.1, -0.2, 0.3], [0, 0, 0], [1e-9, -1, 0.5]])
        XCTAssertEqual(MicHelperWire.decode(MicHelperWire.encodeAudio(chunk)), .audio(chunk))
    }

    func test02_readyAndFailed_roundTrip() {
        XCTAssertEqual(MicHelperWire.decode(MicHelperWire.encodeReady("pid=42")), .ready("pid=42"))
        XCTAssertEqual(MicHelperWire.decode(MicHelperWire.encodeFailed("没有麦克风")), .failed("没有麦克风"))
    }

    func test03_malformed_returnsNil() {
        var truncated = MicHelperWire.encodeAudio(MicHelperAudioChunk(sampleRate: 16_000, channels: [[0.1, 0.2]]))
        truncated.removeLast()
        XCTAssertNil(MicHelperWire.decode(truncated))
        XCTAssertNil(MicHelperWire.decode(Data([0x7F])))
        XCTAssertNil(MicHelperWire.decode(Data()))
    }

    func test04_framesOverPipe_inOrder_thenEOF() {
        let pipe = Pipe()
        let out = pipe.fileHandleForWriting.fileDescriptor
        let chunk = MicHelperAudioChunk(sampleRate: 44_100, channels: [[Float](repeating: 0.25, count: 4_096)])
        XCTAssertTrue(MicHelperWire.writeFrame(fd: out, payload: MicHelperWire.encodeReady("x")))
        XCTAssertTrue(MicHelperWire.writeFrame(fd: out, payload: MicHelperWire.encodeAudio(chunk)))
        try? pipe.fileHandleForWriting.close()

        let fd = pipe.fileHandleForReading.fileDescriptor
        XCTAssertEqual(MicHelperWire.readFrame(fd: fd).flatMap(MicHelperWire.decode), .ready("x"))
        XCTAssertEqual(MicHelperWire.readFrame(fd: fd).flatMap(MicHelperWire.decode), .audio(chunk))
        XCTAssertNil(MicHelperWire.readFrame(fd: fd), "写端关了 → EOF")
    }
}
