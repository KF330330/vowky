import Foundation

/// 混合模式(会议主路径):麦克风收自己 + 系统声音收对方,两路在 16k 域 FIFO 对齐求和。
/// 麦克风一路传**新建的** `AudioRecorder()` 实例而不是共享单例——共享单例是热键听写在用的,
/// 给它加状态就是碰红线;新实例复用已验证的权限/下混/重采样/暂停语义,且 backupService 为 nil 不写备份。
@available(macOS 14.4, *)
final class CompositeAudioRecorder: AudioRecorderProtocol, SystemAudioSilenceReporting, MicDigitalZeroReporting {

    private var micRecorder: AudioRecorderProtocol
    private var systemRecorder: AudioRecorderProtocol

    private let lock = NSLock()
    /// 两路回调都投到这条队列上再 push/drain:混音器因此始终单线程访问,不需要自己加锁。
    private let processingQueue = DispatchQueue(label: "com.vowky.audio.composite")
    /// 只在 processingQueue 上访问。每次 start 全新建(不跨会话残留)。
    private var mixer = StreamFIFOMixer(streamCount: 2)
    /// 只在 processingQueue 上访问。系统声音一路本场出现过任一非零样本即置 true,每次 start 重置。
    private var systemHadSignal = false
    /// 以下四个只在 processingQueue 上访问。一路还在来、另一路却一个样本都没来,攒了多少个样本。
    /// 没声音时两路照样送全零样本(那种由各自的全零检测管);连样本都不来 = 中途断了(换设备、耳机没电、tap 失效)。
    private var micSamplesSinceSystem = 0
    private var systemSamplesSinceMic = 0
    private var isReportingSystemStall = false
    private var isReportingMicStall = false
    /// 只在 processingQueue 上访问。系统声音启动超时以后又起来、已经接进本场,每次 start 重置。
    private var systemHasJoinedLate = false

    private var recordedSamples: [Float] = []
    private var _isPaused = false

    private static let micStreamIndex = 0
    private static let systemStreamIndex = 1
    /// 断流多久亮提醒:10 秒(16k),和系统声音自己的静音告警一致。
    private static let stallSamples = 160_000

    var onSamplesCaptured: (([Float]) -> Void)?
    var onSystemAudioSilenceChange: ((Bool) -> Void)?
    /// 只转发**麦克风一路**的全零事件,在本类 processingQueue 上回调。
    /// `.detected(neverHadSignal: true)` 语义为「整场录音所有声源都还没有过任何真实信号」。
    var onMicDigitalZeroChange: ((MicDigitalZeroEvent) -> Void)?

    init(micRecorder: AudioRecorderProtocol, systemRecorder: AudioRecorderProtocol) {
        self.micRecorder = micRecorder
        self.systemRecorder = systemRecorder

        self.micRecorder.onSamplesCaptured = { [weak self] samples in
            self?.ingest(streamIndex: CompositeAudioRecorder.micStreamIndex, samples: samples)
        }
        self.systemRecorder.onSamplesCaptured = { [weak self] samples in
            self?.ingest(streamIndex: CompositeAudioRecorder.systemStreamIndex, samples: samples)
        }
        (self.systemRecorder as? SystemAudioSilenceReporting)?.onSystemAudioSilenceChange = { [weak self] silent in
            self?.onSystemAudioSilenceChange?(silent)
        }
        (self.systemRecorder as? LateStartReporting)?.onLateStart = { [weak self] in
            self?.systemJoinedLate()
        }
        (self.micRecorder as? MicDigitalZeroReporting)?.onMicDigitalZeroChange = { [weak self] event in
            self?.forwardMicDigitalZero(event)
        }
    }

    /// 波形取两路较响的一路:任一路有声音都要动起来。
    var audioLevel: Float {
        max(micRecorder.audioLevel, systemRecorder.audioLevel)
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isPaused
    }

    func startRecording() throws {
        lock.lock()
        recordedSamples = []
        _isPaused = false
        lock.unlock()
        processingQueue.sync {
            mixer = StreamFIFOMixer(streamCount: 2)
            systemHadSignal = false
            micSamplesSinceSystem = 0
            systemSamplesSinceMic = 0
            isReportingSystemStall = false
            isReportingMicStall = false
            systemHasJoinedLate = false
        }

        // 系统声音先起。起不来(没授权、输出设备不支持、卡住超时)不能连累麦克风:没选过来源的人默认就是混合,
        // 原来只录麦克风好好的,不该因此一段都录不了。改成只录麦克风,并点亮「未检测到系统声音」。
        // 超时多半是用户还没点系统弹的授权框:麦克风先录,那一路起来了再接进来(见 systemJoinedLate)。
        var systemStarted = true
        var systemMayJoinLate = false
        do {
            try systemRecorder.startRecording()
        } catch {
            systemStarted = false
            if case SystemAudioRecorderError.timedOut = error { systemMayJoinLate = true }
            CrashLogger.log("[Composite] system audio unavailable, recording microphone only: \(error)")
            processingQueue.sync {
                guard !systemHasJoinedLate else { return }   // 抛错到这里的工夫它已经起来、接进来了
                mixer = StreamFIFOMixer(streamCount: 1)  // 只剩麦克风一路,不等系统声音对齐
                isReportingSystemStall = true            // 下面直接亮提醒,10 秒后不用再报一次
            }
        }
        // 麦克风失败就把系统声音停掉,错误原样上抛。
        do {
            try micRecorder.startRecording()
        } catch {
            NSLog("[VowKy][Composite] mic start failed — rolling back system audio: \(error.localizedDescription)")
            if systemStarted || systemMayJoinLate { _ = systemRecorder.stopRecording() }
            throw error
        }
        if !systemStarted {
            // 在队列里报:麦克风启动的工夫系统声音可能已经接进来、把提醒撤了,不能再亮回去
            processingQueue.sync {
                if isReportingSystemStall { onSystemAudioSilenceChange?(true) }
            }
        }
    }

    /// 迟到的系统声音起来了(用户刚点了「允许」):从这一刻起两路一起混,之前录的麦克风照旧。
    /// 先撤提醒;真没声音的话,10 秒后系统声音自己的静音检测会再亮。
    private func systemJoinedLate() {
        processingQueue.async { [weak self] in
            guard let self else { return }
            self.systemHasJoinedLate = true
            self.emit(self.mixer.flushRemainder())
            self.mixer = StreamFIFOMixer(streamCount: 2)
            self.micSamplesSinceSystem = 0
            self.isReportingSystemStall = false
            self.onSystemAudioSilenceChange?(false)
        }
    }

    func stopRecording() -> [Float] {
        // 子 recorder 自己累积的样本直接丢弃:混音累积以本类为准。
        // 两者的 stopRecording 都会同步排空自己的处理队列,故其回调此刻已全部投递到本类队列。
        _ = micRecorder.stopRecording()
        _ = systemRecorder.stopRecording()

        processingQueue.sync {
            emit(mixer.flushRemainder())
        }

        lock.lock()
        let samples = recordedSamples
        recordedSamples = []
        _isPaused = false
        lock.unlock()

        let duration = Double(samples.count) / 16000
        NSLog("[VowKy][Composite] Returning \(samples.count) mixed samples (duration=\(String(format: "%.1f", duration))s)")
        return samples
    }

    func pauseRecording() {
        lock.lock()
        _isPaused = true
        lock.unlock()
        micRecorder.pauseRecording()
        systemRecorder.pauseRecording()
    }

    func resumeRecording() {
        lock.lock()
        _isPaused = false
        lock.unlock()
        micRecorder.resumeRecording()
        systemRecorder.resumeRecording()
    }

    // MARK: - Private

    private func ingest(streamIndex: Int, samples: [Float]) {
        processingQueue.async { [weak self] in
            guard let self else { return }
            if streamIndex == CompositeAudioRecorder.systemStreamIndex, !self.systemHadSignal,
               samples.contains(where: { $0 != 0 }) {
                self.systemHadSignal = true
            }
            self.trackStall(streamIndex: streamIndex, samples: samples)
            self.emit(self.mixer.alignBeforePush(streamIndex: streamIndex, incoming: samples.count))
            self.mixer.push(streamIndex: streamIndex, samples: samples)
            self.emit(self.mixer.drainMixed())
        }
    }

    /// 只在 processingQueue 上调用。一路中途断流时亮提醒,又来了真声音才撤掉(接回来的还是全零,提醒照旧成立)。
    /// 断流不影响另一路:混音器等满 2 秒就按静音补齐放行,停止时再清尾,在录的那路一个样本都不丢。
    private func trackStall(streamIndex: Int, samples: [Float]) {
        guard !samples.isEmpty else { return }
        let hasSignal = { samples.contains { $0 != 0 } }
        if streamIndex == Self.systemStreamIndex {
            micSamplesSinceSystem = 0
            systemSamplesSinceMic += samples.count
            if isReportingSystemStall, hasSignal() {
                isReportingSystemStall = false
                onSystemAudioSilenceChange?(false)
            }
            // 有系统声音在,波形照样动,麦克风断了从界面上看不出来。已录到的内容要留着,所以恒报「录到过」
            if !isReportingMicStall, systemSamplesSinceMic >= Self.stallSamples {
                isReportingMicStall = true
                CrashLogger.log("[Composite] microphone stream stopped mid-session — system audio keeps recording")
                onMicDigitalZeroChange?(.detected(neverHadSignal: false))
            }
        } else {
            systemSamplesSinceMic = 0
            micSamplesSinceSystem += samples.count
            if isReportingMicStall, hasSignal() {
                isReportingMicStall = false
                onMicDigitalZeroChange?(.cleared)
            }
            if !isReportingSystemStall, micSamplesSinceSystem >= Self.stallSamples {
                isReportingSystemStall = true
                CrashLogger.log("[Composite] system audio stream stopped mid-session — microphone keeps recording")
                onSystemAudioSilenceChange?(true)
            }
        }
    }

    /// 麦克风全零事件一律投到本类队列再转发:与两路样本同队列,`systemHadSignal` 读写不需要加锁。
    /// 系统声音一路已录到内容时,把 `neverHadSignal` 改写为 false——会议对方的内容绝不能被当成空录音丢弃。
    private func forwardMicDigitalZero(_ event: MicDigitalZeroEvent) {
        processingQueue.async { [weak self] in
            guard let self else { return }
            let forwarded: MicDigitalZeroEvent
            switch event {
            case .detected(let neverHadSignal):
                forwarded = .detected(neverHadSignal: neverHadSignal && !self.systemHadSignal)
            case .cleared:
                forwarded = .cleared
            }
            self.onMicDigitalZeroChange?(forwarded)
        }
    }

    /// 只在 processingQueue 上调用。
    private func emit(_ mixed: [Float]) {
        guard !mixed.isEmpty else { return }
        lock.lock()
        recordedSamples.append(contentsOf: mixed)
        lock.unlock()
        onSamplesCaptured?(mixed)
    }
}
