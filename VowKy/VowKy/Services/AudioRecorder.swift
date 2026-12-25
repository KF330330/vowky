import Foundation
import AVFoundation

/// 麦克风录音器。
///
/// 采集后端走 `MicCaptureBackend`（默认 AVCaptureSession），**不再触碰 AVAudioEngine**：
/// 2026-09-02 实锤 AVAudioEngine 的 inputNode 首次绑定存在框架内部锁序反转，会把整个 App 卡死。
/// 另加看门狗：后端 start/stop 都在控制队列上执行、主线程只做有界等待，超时即放弃该后端
/// （generation 自增让迟到 buffer 全丢）、换新控制队列，并通过 onWedged 上报。
///
/// 录到一半变数字全零时换进程接着录（2026-11-25 微信通话挂断实锤）：系统在 coreaudiod 里给每个用麦克风的
/// 进程挂一道「麦克风模式」处理（人声突显等）；微信通话开始/挂断重配内置麦时，这道处理会坏成「输入有声、
/// 输出恒 0」，同一进程里再开采集也复用这道坏的，只有新进程拿到好的。所以本场出现过真实信号后又连续
/// 3 s 全零，就在不打断本场的前提下把采集挪到 vowky-micd 辅助进程（`helperBackendFactory`），
/// 新来源出声即判本进程的处理已坏（`MicCaptureRoute`），之后各场直接用辅助进程。新来源仍全零 → 照旧上报全零。
/// 开场即全零（本场从没出过声）不在这里换：沿用上层「丢弃空录音 / 听写报错 → 重启 App」的原路径。
/// 等苹果修好这道处理（同一进程挂断后不再恒 0），换进程这块就可以整块拆掉。
final class AudioRecorder: AudioRecorderProtocol, MicCaptureStatsProviding, MicDigitalZeroReporting {

    private var recordedSamples: [Float] = []
    private let lock = NSLock()
    /// tap 回调只做 downmix/重采样后立刻把样本切到这条串行队列；
    /// 聚合、备份写盘、下游回调都不在 AVAudioEngine 实时线程上跑，且 FIFO 保序。
    private let processingQueue = DispatchQueue(label: "com.vowky.audio.processing")

    /// 仅在 processingQueue 上访问；每场 start 新建，stop 时取走统计后置 nil。只统计、不改样本。
    private var signalChain: MicSignalChain?

    private var _lastSessionStats: MicCaptureStats?
    /// 跨线程读安全（lock 保护）；会话进行中为 nil，stop 排空后才写入本场统计
    var lastSessionStats: MicCaptureStats? {
        lock.lock(); defer { lock.unlock() }
        return _lastSessionStats
    }

    /// Optional backup service for content protection
    var backupService: AudioBackupProtocol?

    private var _audioLevel: Float = 0
    /// 跨线程读安全（processingQueue 写 / 主线程 UI 轮询读）
    var audioLevel: Float {
        lock.lock(); defer { lock.unlock() }
        return _audioLevel
    }
    var onSamplesCaptured: (([Float]) -> Void)?
    /// 数字全零状态翻转时在 processingQueue 上回调（紧跟同一批样本的 onSamplesCaptured 之后）
    var onMicDigitalZeroChange: ((MicDigitalZeroEvent) -> Void)?

    private var _isPaused = false
    /// 跨线程读安全（主线程写 / tap 实时线程读）
    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isPaused
    }

    func pauseRecording() {
        lock.lock()
        _isPaused = true
        _audioLevel = 0
        lock.unlock()
        NSLog("[VowKy][Audio] pauseRecording() — dropping samples, engine stays alive")
    }

    func resumeRecording() {
        lock.lock()
        _isPaused = false
        lock.unlock()
        NSLog("[VowKy][Audio] resumeRecording()")
    }

    private let targetSampleRate: Double = 16000

    private lazy var targetFormat: AVAudioFormat? = {
        AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        )
    }()

    // 换进程状态：仅在 processingQueue 上访问，每场 start 重置
    /// 本场还能不能再换一次进程（换一次置 false，新来源送来真实信号后再置 true，杜绝全零时来回换）
    private var helperSwapArmed = false
    private var helperSwapInFlight = false
    /// 刚换到辅助进程、还没见到它的信号
    private var awaitingHelperSignal = false
    /// 本场的目标格式（16 kHz 单声道），换进程时给新后端用
    private var sessionTargetFormat: AVAudioFormat?

    // MARK: - 采集后端与看门狗

    typealias BackendFactory = () -> MicCaptureBackend

    struct Timeouts {
        var start: TimeInterval = 4
        var stop: TimeInterval = 4
    }

    /// 看门狗超时后在主队列回调一次；phase ∈ {"start","stop"}。
    var onWedged: ((String) -> Void)?

    /// 默认后端工厂。DEBUG 下 VOWKY_DEBUG_WEDGE=start|stop 返回故意卡死的后端，供端到端验证看门狗；
    /// VOWKY_DEBUG_MIC_FAULT=zero|attenuate32|zeroAfter10 返回改写样本的后端，供端到端复现麦克风故障。
    static let defaultBackendFactory: BackendFactory = {
        let session = MicCaptureSession()
        #if DEBUG
        if let wedge = ProcessInfo.processInfo.environment["VOWKY_DEBUG_WEDGE"],
           wedge == "start" || wedge == "stop" {
            // 卡死模拟优先，不与故障注入叠加
            CrashLogger.log("[Debug] micFault=none")
            return DebugHangingMicBackend(wrapping: session, hangOn: wedge)
        }
        let micFault = DebugMicFault.parse(ProcessInfo.processInfo.environment["VOWKY_DEBUG_MIC_FAULT"])
        CrashLogger.log("[Debug] micFault=\(micFault?.label ?? "none")")
        if let micFault {
            return DebugFaultMicBackend(wrapping: session, fault: micFault)
        }
        #endif
        return session
    }

    private let backendFactory: BackendFactory
    /// 换进程用的后端工厂（vowky-micd）。nil = 不换：单测默认 nil，绝不在测试里起真辅助进程碰麦克风。
    private let helperBackendFactory: BackendFactory?
    /// 进程级的采集路线判定（本进程的系统麦克风处理是否已判坏）
    private let route: MicCaptureRoute
    private let timeouts: Timeouts
    /// 麦克风授权状态提供者。可注入，好让单测在不碰宿主真实 TCC 状态的前提下跑权限门。
    private let authorizationStatusProvider: () -> AVAuthorizationStatus
    /// 麦克风授权请求器。同样可注入，单测据此模拟「立刻允许 / 立刻拒绝 / 用户不理弹窗」三种结果。
    private let accessRequester: (@escaping (Bool) -> Void) -> Void

    /// lock 保护；活动后端，空闲时 nil
    private var backend: MicCaptureBackend?
    /// lock 保护；当前后端的代际号。每次 start、每次 wedge、每次换进程都换新号，
    /// 迟到/卡死/被换下的后端送来的 buffer 靠它甄别丢弃。
    private var generation: UInt64 = 0
    /// lock 保护；代际号分配器（只增不减），保证换进程时预先发给新后端的号不会和别人撞
    private var generationCounter: UInt64 = 0
    /// lock 保护；wedge 时整条换新——旧队列上还压着一个永不返回的调用
    private var controlQueue = DispatchQueue(label: "com.vowky.audio.control.0")
    /// lock 保护；卡死对象故意持有不释放（卡死 AVCaptureSession 的 dealloc 可能再阻塞）
    private var abandoned: [MicCaptureBackend] = []

    /// 每次 start 一份，仅在后端 capture 队列上访问
    private final class ConversionState {
        var converter: AVAudioConverter?
        var monoInputFormat: AVAudioFormat?
        var sampleRate: Double = 0
        var didLogFailure = false
        /// 多声道诊断：本场已收到的帧数，满 2 s 后记一次各声道 RMS
        var capturedFrames = 0
        var didLogPerChannelRMS = false
    }

    private final class ErrorBox {
        var error: Error?
    }

    /// 跨 requestAccess 闭包回传授权结果（nil = 回调还没来）
    private final class AuthorizationResultBox {
        var value: Bool?
    }

    /// 生产构造点用：辅助进程在包里才给。单测宿主（Debug 构建）里也有这个文件，所以不做成 init 默认值。
    static var liveHelperBackendFactory: BackendFactory? {
        HelperProcessMicBackend.isAvailable ? { HelperProcessMicBackend() } : nil
    }

    init(
        backendFactory: @escaping BackendFactory = AudioRecorder.defaultBackendFactory,
        helperBackendFactory: BackendFactory? = nil,
        route: MicCaptureRoute = .shared,
        timeouts: Timeouts = Timeouts(),
        authorizationStatusProvider: @escaping () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .audio)
        },
        accessRequester: @escaping (@escaping (Bool) -> Void) -> Void = {
            AVCaptureDevice.requestAccess(for: .audio, completionHandler: $0)
        }
    ) {
        self.backendFactory = backendFactory
        self.helperBackendFactory = helperBackendFactory
        self.route = route
        self.timeouts = timeouts
        self.authorizationStatusProvider = authorizationStatusProvider
        self.accessRequester = accessRequester
    }

    func startRecording() throws {
        NSLog("[VowKy][Audio] startRecording() called")
        lock.lock()
        _lastSessionStats = nil
        lock.unlock()

        // Support VOWKY_TEST_AUDIO env var for testing
        if let testAudioDir = ProcessInfo.processInfo.environment["VOWKY_TEST_AUDIO"] {
            try startFromTestAudio(directory: testAudioDir)
            return
        }

        // 权限门在调用线程上、看门狗之外：只有 .notDetermined 分支会做一次 0.5 s 的有界等待。
        switch authorizationStatusProvider() {
        case .authorized:
            break
        case .notDetermined:
            // 已授权但 TCC 状态短暂未解析（宿主/冷启动竞态，2026-09-02 实测）时，requestAccess 会立刻
            // 回 true（不弹窗）；真未决时会弹系统授权框，回调要等用户操作——只等 0.5 s，等不到就报
            // 「请在弹窗中允许后重试」，绝不带着未授权的设备去启动采集（否则只录到静音）。
            // requestAccess 的回调不在主队列，故主线程上这段有界等待不会自锁。
            let sem = DispatchSemaphore(value: 0)
            let grantedBox = AuthorizationResultBox()
            accessRequester { granted in
                grantedBox.value = granted
                CrashLogger.log("[Audio] mic permission result: \(granted)")
                sem.signal()
            }
            if sem.wait(timeout: .now() + 0.5) == .timedOut {
                CrashLogger.log("[Audio] mic permission still pending after 0.5s — prompt likely showing")
                throw AudioRecorderError.microphonePermissionPending
            }
            if grantedBox.value != true {
                throw AudioRecorderError.microphoneAccessDenied
            }
        case .denied, .restricted:
            throw AudioRecorderError.microphoneAccessDenied
        @unknown default:
            break
        }

        guard let targetFmt = targetFormat else {
            throw AudioRecorderError.formatCreationFailed
        }

        // 重复 start：先把上一个后端收掉（stopRecording 自带超时保护，不会在这里卡住）
        lock.lock()
        let hasActiveBackend = backend != nil
        lock.unlock()
        if hasActiveBackend {
            _ = stopRecording()
        }

        // 本进程的系统麦克风处理之前已判坏 → 这一场直接在辅助进程里采
        let helperFirst = helperBackendFactory != nil && route.prefersHelper
        if helperFirst {
            CrashLogger.log("[Audio] in-process mic chain was judged dead earlier — capturing via helper")
        }

        // 后端起来之前把本场信号链就位，首个 buffer 就能被统计
        processingQueue.sync {
            self.signalChain = MicSignalChain()
            self.helperSwapArmed = true
            self.helperSwapInFlight = false
            self.awaitingHelperSignal = false
            self.sessionTargetFormat = targetFmt
        }

        do {
            try startBackend(helperFirst ? helperBackendFactory! : backendFactory, targetFormat: targetFmt)
        } catch AudioRecorderError.captureStartFailed(let underlying) where helperFirst {
            // 辅助进程起不来：退回进程内采集（坏了的话由全零检测与上层原路径兜底），以后也不再优先用它
            CrashLogger.log("[Audio] helper capture failed to start (\(underlying?.localizedDescription ?? "-")) — falling back to in-process")
            route.setPrefersHelper(false)
            try startBackend(backendFactory, targetFormat: targetFmt)
        }
    }

    /// 起一个后端并接管为本场的活动后端（带 start 看门狗）。
    private func startBackend(_ factory: BackendFactory, targetFormat targetFmt: AVAudioFormat) throws {
        lock.lock()
        recordedSamples = []
        _audioLevel = 0
        _isPaused = false
        // 上面「重复 start」收掉旧后端时会写入旧场统计，新场开始后必须重新为 nil
        _lastSessionStats = nil
        generationCounter += 1
        generation = generationCounter
        let gen = generation
        let queue = controlQueue
        let newBackend = factory()
        backend = newBackend
        lock.unlock()
        attachFailureReporting(newBackend, generation: gen)

        let conversion = ConversionState()
        let box = ErrorBox()
        let sem = DispatchSemaphore(value: 0)

        queue.async { [weak self] in
            do {
                try newBackend.start(onBuffer: { [weak self] buffer in
                    self?.handleCaptured(buffer, generation: gen, state: conversion, targetFormat: targetFmt)
                })
            } catch {
                box.error = error
            }
            sem.signal()
            // 已被看门狗放弃的 start 迟到完成时，在这条废弃队列上尽力收尾，绝不回主线程
            if self?.isCurrentGeneration(gen) == false {
                newBackend.stop()
            }
        }

        if sem.wait(timeout: .now() + timeouts.start) == .timedOut {
            wedge(phase: "start", generation: gen, backend: newBackend)
            throw AudioRecorderError.startTimedOut
        }

        if let startError = box.error {
            lock.lock()
            if backend === newBackend { backend = nil }
            lock.unlock()
            throw (startError as? AudioRecorderError) ?? AudioRecorderError.captureStartFailed(startError)
        }

        let nativeDesc = newBackend.nativeFormat.map { "\($0.sampleRate)Hz/\($0.channelCount)ch" } ?? "pending"
        CrashLogger.log("[Audio] capture started gen=\(gen) native=\(nativeDesc)")
    }

    func stopRecording() -> [Float] {
        NSLog("[VowKy][Audio] stopRecording() called")

        lock.lock()
        let activeBackend = backend
        let gen = generation
        let queue = controlQueue
        backend = nil
        lock.unlock()

        guard let activeBackend else {
            NSLog("[VowKy][Audio] No backend — returning empty samples")
            return []
        }

        let sem = DispatchSemaphore(value: 0)
        queue.async {
            activeBackend.stop()
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeouts.stop) == .timedOut {
            // 不提前返回：仍要走排空屏障，把已捕获的样本收割回去（用户说的话不能丢）
            wedge(phase: "stop", generation: gen, backend: activeBackend)
        }

        // 排空处理队列：确保所有已捕获的 buffer 都完成聚合与备份写盘，避免截尾；
        // 同一道屏障里取走本场信号链的统计（信号链只在 processingQueue 上访问）
        let sessionStats: MicCaptureStats? = processingQueue.sync {
            let stats = self.signalChain?.stats
            self.signalChain = nil
            return stats
        }

        lock.lock()
        let samples = recordedSamples
        recordedSamples = []
        _audioLevel = 0
        _isPaused = false
        _lastSessionStats = sessionStats
        lock.unlock()

        if let sessionStats {
            CrashLogger.log("[Audio] micStats: samples=\(sessionStats.sampleCount) nonZero=\(sessionStats.nonZeroCount) peak=\(String(format: "%.6f", sessionStats.preGainPeak))")
        }

        // 统计音频采样信息，帮助诊断是否录到有效音频（单次遍历，不建中间数组）
        var maxVal: Float = 0
        var sumVal: Float = 0
        for s in samples {
            let a = abs(s)
            if a > maxVal { maxVal = a }
            sumVal += a
        }
        let avgVal = samples.isEmpty ? 0 : sumVal / Float(samples.count)
        let duration = Double(samples.count) / targetSampleRate
        NSLog("[VowKy][Audio] Returning \(samples.count) samples (duration=\(String(format: "%.1f", duration))s, maxAmp=\(String(format: "%.4f", maxVal)), avgAmp=\(String(format: "%.6f", avgVal)))")
        CrashLogger.log("[Audio] samples=\(samples.count) duration=\(String(format: "%.1f", duration))s maxAmp=\(String(format: "%.4f", maxVal)) avgAmp=\(String(format: "%.6f", avgVal))")
        return samples
    }

    // MARK: - 看门狗

    private func isCurrentGeneration(_ gen: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return generation == gen
    }

    /// 后端 capture 队列上的入口：甄别代际 → 按采样率惰性建/重建转换器 → 交给原有 processBuffer。
    private func handleCaptured(
        _ buffer: AVAudioPCMBuffer,
        generation gen: UInt64,
        state: ConversionState,
        targetFormat: AVAudioFormat
    ) {
        // 卡死或迟到后端送来的 buffer 一律丢弃
        guard isCurrentGeneration(gen) else { return }

        guard buffer.format.commonFormat == .pcmFormatFloat32, !buffer.format.isInterleaved else {
            if !state.didLogFailure {
                state.didLogFailure = true
                CrashLogger.log("[Audio] backend delivered unsupported buffer format: \(buffer.format)")
            }
            return
        }

        logPerChannelRMSIfDue(buffer, state: state)

        if state.converter == nil || state.sampleRate != buffer.format.sampleRate {
            guard let monoFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: buffer.format.sampleRate,
                channels: 1,
                interleaved: false
            ), let conv = AVAudioConverter(from: monoFormat, to: targetFormat) else {
                if !state.didLogFailure {
                    state.didLogFailure = true
                    CrashLogger.log("[Audio] converter build failed for \(buffer.format.sampleRate) Hz")
                }
                return
            }
            state.monoInputFormat = monoFormat
            state.converter = conv
            state.sampleRate = buffer.format.sampleRate
            CrashLogger.log("[Audio] converter (re)built for \(buffer.format.sampleRate) Hz")
        }

        guard let converter = state.converter, let monoInputFormat = state.monoInputFormat else { return }
        processBuffer(buffer, converter: converter, monoInputFormat: monoInputFormat, targetFormat: targetFormat)
    }

    /// 多声道诊断（只读不改）：每场会话收满 2 s 后，对当时这个 buffer 记一次各声道 RMS，
    /// 用来判断 3 声道原始模式下是否「一路有声、其余死路」。
    private func logPerChannelRMSIfDue(_ buffer: AVAudioPCMBuffer, state: ConversionState) {
        let frameLength = Int(buffer.frameLength)
        state.capturedFrames += frameLength
        let channelCount = Int(buffer.format.channelCount)
        guard channelCount > 1, !state.didLogPerChannelRMS, frameLength > 0,
              Double(state.capturedFrames) >= 2 * buffer.format.sampleRate,
              let data = buffer.floatChannelData else { return }
        state.didLogPerChannelRMS = true
        let perChannel = (0..<channelCount).map { channel -> String in
            var sumOfSquares: Float = 0
            for i in 0..<frameLength {
                let value = data[channel][i]
                sumOfSquares += value * value
            }
            return String(format: "%.6f", sqrt(sumOfSquares / Float(frameLength)))
        }
        CrashLogger.log("[Audio] perChannelRMS ch=\(channelCount): [\(perChannel.joined(separator: ", "))]")
    }

    /// 后端调用超时：放弃它（不再等、不再收它的样本），换新控制队列，上报主队列。
    private func wedge(phase: String, generation gen: UInt64, backend wedgedBackend: MicCaptureBackend) {
        let timeout = phase == "start" ? timeouts.start : timeouts.stop
        CrashLogger.log("[Audio] WATCHDOG: \(phase) timed out after \(timeout)s gen=\(gen) — abandoning backend")

        lock.lock()
        generationCounter += 1
        generation = generationCounter
        abandoned.append(wedgedBackend)
        if backend === wedgedBackend { backend = nil }
        controlQueue = DispatchQueue(label: "com.vowky.audio.control.\(generation)")
        lock.unlock()

        let callback = onWedged
        DispatchQueue.main.async { callback?(phase) }
    }

    // MARK: - Private

    private func processBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        monoInputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat
    ) {
        // 暂停期间在 downmix/重采样之前直接丢弃，tap 回调近零开销
        if isPaused { return }

        // Step 1: 手动 downmix 多声道到 mono（求所有声道平均值）
        guard let inputData = buffer.floatChannelData else { return }
        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return }

        guard let monoBuffer = AVAudioPCMBuffer(
            pcmFormat: monoInputFormat,
            frameCapacity: AVAudioFrameCount(frameLength)
        ) else { return }
        monoBuffer.frameLength = AVAudioFrameCount(frameLength)
        guard let monoOut = monoBuffer.floatChannelData else { return }

        if channelCount == 1 {
            memcpy(monoOut[0], inputData[0], frameLength * MemoryLayout<Float>.size)
        } else {
            let invChannels = 1.0 / Float(channelCount)
            for i in 0..<frameLength {
                var sum: Float = 0
                for c in 0..<channelCount {
                    sum += inputData[c][i]
                }
                monoOut[0][i] = sum * invChannels
            }
        }

        // Step 2: 走 converter 做单声道→16kHz 单声道重采样
        let ratio = targetSampleRate / buffer.format.sampleRate
        // 向上取整再留 2 帧，和系统声音那路一样：48k 每块 512 帧本该出 170.67 个样本，向下取整每秒少约 62 个，
        // 混合录音里两路就越录越偏（约每 8.5 分钟差满 2 秒）。多给的余量让残帧在下一块一并吐出。
        let outputFrameCount = UInt32(ceil(Double(frameLength) * ratio)) + 2
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputFrameCount
        ) else { return }

        var error: NSError?
        var hasProvided = false
        converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if hasProvided {
                outStatus.pointee = .noDataNow
                return nil
            }
            hasProvided = true
            outStatus.pointee = .haveData
            return monoBuffer
        }

        if let error = error {
            NSLog("[VowKy][Audio] Converter error: \(error)")
            return
        }

        guard let data = outputBuffer.floatChannelData else { return }

        let samples = Array(UnsafeBufferPointer(
            start: data[0],
            count: Int(outputBuffer.frameLength)
        ))

        // 实时 tap 线程到此为止：加锁、数组扩容、磁盘写全部转移到串行队列
        processingQueue.async { [weak self] in
            guard let self else { return }
            // 与下面送往 recordedSamples / 备份 / 下游的是同一份样本，只统计、不改写
            let zeroEvent = self.signalChain?.ingest(samples)
            let rms = self.computeRMS(samples)

            self.lock.lock()
            self.recordedSamples.append(contentsOf: samples)
            self._audioLevel = rms
            self.lock.unlock()

            // Write to backup file for content protection
            self.backupService?.appendSamples(samples)
            self.onSamplesCaptured?(samples)

            if self.signalChain?.lastBatchHadSignal == true {
                self.noteSignalAfterHelperSwap()
            }
            if let zeroEvent {
                CrashLogger.log("[Audio] micDigitalZero: \(zeroEvent)")
                if !self.moveCaptureToHelperIfPossible(after: zeroEvent) {
                    self.onMicDigitalZeroChange?(zeroEvent)
                }
            }
        }
    }

    // MARK: - 换进程接着录

    /// processingQueue 上调用。本场出过声后又连续全零 → 不上报，改为把采集挪到新的辅助进程；返回是否接手了这次全零。
    /// `sourceStopped`：旧来源已经断流（不是送全零）。那样换不成就再没有样本、全零检测也看不到，要把这次事件补报出去。
    private func moveCaptureToHelperIfPossible(after event: MicDigitalZeroEvent, sourceStopped: Bool = false) -> Bool {
        guard case .detected(let neverHadSignal) = event, !neverHadSignal,
              helperBackendFactory != nil, helperSwapArmed, !helperSwapInFlight,
              let targetFmt = sessionTargetFormat else { return false }
        lock.lock()
        let current = backend
        let queue = controlQueue
        lock.unlock()
        guard let current else { return false }

        helperSwapArmed = false
        helperSwapInFlight = true
        // 给新来源重新计 3 s：它也全零，下一次检测就照常上报
        signalChain?.rearmZeroDetection()
        CrashLogger.log("[Audio] mic went digital-zero mid-session — moving capture to a fresh helper process")
        queue.async { [weak self] in
            self?.swapToHelper(replacing: current, targetFormat: targetFmt, reportOnFailure: sourceStopped ? event : nil)
        }
        return true
    }

    /// 控制队列上调用：先把辅助进程起好，再原子地换成活动后端，最后收掉旧后端。
    /// 期间本场可能已经 stop 了——那就把刚起的辅助进程收掉，绝不留一个占着麦克风的进程。
    private func swapToHelper(replacing old: MicCaptureBackend, targetFormat targetFmt: AVAudioFormat,
                              reportOnFailure: MicDigitalZeroEvent?) {
        guard let factory = helperBackendFactory else { return }
        lock.lock()
        let stillCurrent = backend === old
        generationCounter += 1
        let newGen = generationCounter
        lock.unlock()
        guard stillCurrent else {
            processingQueue.async { self.helperSwapInFlight = false }
            return
        }

        let helper = factory()
        let conversion = ConversionState()
        attachFailureReporting(helper, generation: newGen)
        do {
            // 新号此刻还不是当前代际：起好之前送来的 buffer 会被丢弃，旧后端照旧在送
            try helper.start(onBuffer: { [weak self] buffer in
                self?.handleCaptured(buffer, generation: newGen, state: conversion, targetFormat: targetFmt)
            })
        } catch {
            CrashLogger.log("[Audio] helper swap failed: \(error.localizedDescription) — staying in-process")
            processingQueue.async {
                self.helperSwapInFlight = false
                guard let reportOnFailure else { return }
                // 起辅助进程要几秒，这期间可能已经停了又开了新一场：上一场的事件不能落到新一场头上
                self.lock.lock()
                let sameSession = self.backend === old
                self.lock.unlock()
                if sameSession { self.onMicDigitalZeroChange?(reportOnFailure) }
            }
            return
        }

        lock.lock()
        let installed = backend === old
        if installed {
            generation = newGen
            backend = helper
        }
        lock.unlock()
        guard installed else {
            helper.stop()
            processingQueue.async { self.helperSwapInFlight = false }
            return
        }
        old.stop()
        CrashLogger.log("[Audio] capture moved to helper gen=\(newGen)")
        processingQueue.async {
            self.helperSwapInFlight = false
            self.awaitingHelperSignal = true
        }
    }

    /// processingQueue 上调用：换过去的辅助进程出声了 → 本场可再换；本进程的系统麦克风处理判坏，之后各场直接用辅助进程。
    private func noteSignalAfterHelperSwap() {
        guard awaitingHelperSignal else { return }
        awaitingHelperSignal = false
        helperSwapArmed = true
        if !route.prefersHelper {
            route.setPrefersHelper(true)
            CrashLogger.log("[Audio] helper capture has signal — in-process mic chain judged dead; later sessions use the helper")
            AnalyticsService.shared.track("mic_helper_swap", data: ["result": "signal"])
        } else {
            CrashLogger.log("[Audio] helper capture has signal again")
        }
    }

    /// 辅助进程后端意外断流（崩了/被杀）时再也不会有 buffer，全零检测看不到——按全零处理。
    private func attachFailureReporting(_ backend: MicCaptureBackend, generation gen: UInt64) {
        guard let reporting = backend as? MicCaptureBackendFailureReporting else { return }
        reporting.onUnexpectedStop = { [weak self] in
            guard let self else { return }
            self.processingQueue.async {
                guard self.isCurrentGeneration(gen), let chain = self.signalChain else { return }
                let event = MicDigitalZeroEvent.detected(neverHadSignal: !chain.hasSeenNonZero)
                CrashLogger.log("[Audio] capture backend stopped unexpectedly gen=\(gen)")
                if !self.moveCaptureToHelperIfPossible(after: event, sourceStopped: true) {
                    self.onMicDigitalZeroChange?(event)
                }
            }
        }
    }

    private func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sumOfSquares = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return sqrt(sumOfSquares / Float(samples.count))
    }

    /// Load test audio from a directory (for VOWKY_TEST_AUDIO env var support)
    private func startFromTestAudio(directory: String) throws {
        let url = URL(fileURLWithPath: directory)
        let wavFiles = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?.filter { $0.pathExtension == "wav" } ?? []

        guard let firstWav = wavFiles.first else {
            throw AudioRecorderError.testAudioNotFound(directory)
        }

        guard let audioFile = try? AVAudioFile(forReading: firstWav) else {
            throw AudioRecorderError.testAudioNotFound(directory)
        }

        let format = audioFile.processingFormat
        let frameCount = UInt32(audioFile.length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioRecorderError.formatCreationFailed
        }

        try audioFile.read(into: buffer)

        guard let channelData = buffer.floatChannelData else {
            throw AudioRecorderError.formatCreationFailed
        }

        let samples = Array(UnsafeBufferPointer(
            start: channelData[0],
            count: Int(buffer.frameLength)
        ))

        lock.lock()
        recordedSamples = samples
        lock.unlock()
    }
}

enum AudioRecorderError: Error, LocalizedError {
    case formatCreationFailed
    case converterCreationFailed(sourceSampleRate: Double, sourceChannels: UInt32)
    case captureStartFailed(Error?)
    case testAudioNotFound(String)
    case noInputDevice
    case microphonePermissionPending
    case microphoneAccessDenied
    case startTimedOut

    var errorDescription: String? {
        switch self {
        case .formatCreationFailed:
            return LL("audioRecorder.error.formatCreationFailed")
        case .converterCreationFailed(let rate, let channels):
            return LL("audioRecorder.error.converterCreationFailed", Int(rate), Int(channels))
        case .captureStartFailed(let underlying):
            return LL("audioRecorder.error.captureStartFailed", underlying?.localizedDescription ?? "-")
        case .testAudioNotFound(let path):
            return LL("audioRecorder.error.testAudioNotFound", path)
        case .noInputDevice:
            return LL("audioRecorder.error.noInputDevice")
        case .microphonePermissionPending:
            return LL("audioRecorder.error.microphonePermissionPending")
        case .microphoneAccessDenied:
            return LL("audioRecorder.error.microphoneAccessDenied")
        case .startTimedOut:
            return LL("audioRecorder.error.startTimedOut")
        }
    }
}
