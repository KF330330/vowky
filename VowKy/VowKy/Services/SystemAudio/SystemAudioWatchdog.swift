import Foundation

/// 给系统声音录制的启动、停止加时限，和 `AudioRecorder` 对麦克风后端的做法一样。
/// 录音窗口在主线程上同步调 start/stop，Core Audio 的 tap、聚合设备一旦卡住，整个 App 就跟着卡死；
/// 1.7.0 起没选过来源的人默认也录系统声音，这条路不能没有时限。
///
/// 真正的调用放到自己的控制队列上，调用方最多等 `timeout` 秒。超时就放弃这个 recorder：
/// 它之后送来的样本和静音上报一律不收；迟到的 start 做完后就地停掉，不留着 tap 空转。
/// 每场录音新建一个（见 `RecordingTranscriptionViewModel` 的 recorderFactory）；放弃过的不能再用，再 start 直接报超时。
final class SystemAudioWatchdog: AudioRecorderProtocol, SystemAudioSilenceReporting {

    /// 控制队列上的闭包也要用，单独成一个对象，好让闭包不必持有本类。
    private final class State {
        let lock = NSLock()
        /// lock 保护。
        var abandoned = false
        var isAbandoned: Bool { lock.lock(); defer { lock.unlock() }; return abandoned }
    }

    /// 控制队列上的一次调用。
    private final class Call {
        /// `State.lock` 保护：「做完了」和「等不及放弃了」谁先到，只在锁里定一次。
        var done = false
        /// signal 之前写、等到 signal 之后才读。
        var error: Error?
        var samples: [Float] = []
        let finished = DispatchSemaphore(value: 0)
    }

    private var inner: AudioRecorderProtocol
    private let timeout: TimeInterval
    private let state = State()
    private let controlQueue = DispatchQueue(label: "com.vowky.systemaudio.control")

    var onSamplesCaptured: (([Float]) -> Void)?
    var onSystemAudioSilenceChange: ((Bool) -> Void)?

    init(_ inner: AudioRecorderProtocol, timeout: TimeInterval = 4) {
        self.inner = inner
        self.timeout = timeout
        self.inner.onSamplesCaptured = { [weak self] samples in
            guard let self, !self.state.isAbandoned else { return }
            self.onSamplesCaptured?(samples)
        }
        (self.inner as? SystemAudioSilenceReporting)?.onSystemAudioSilenceChange = { [weak self] silent in
            guard let self, !self.state.isAbandoned else { return }
            self.onSystemAudioSilenceChange?(silent)
        }
    }

    var audioLevel: Float { state.isAbandoned ? 0 : inner.audioLevel }
    var isPaused: Bool { inner.isPaused }
    func pauseRecording() { inner.pauseRecording() }
    func resumeRecording() { inner.resumeRecording() }

    func startRecording() throws {
        guard !state.isAbandoned else { throw SystemAudioRecorderError.timedOut }
        let call = Call()
        controlQueue.async { [inner, state] in
            do { try inner.startRecording() } catch { call.error = error }
            // 迟到的 start：已经没人要了，就地停掉
            if !Self.markDone(call, state), call.error == nil { _ = inner.stopRecording() }
            call.finished.signal()
        }
        guard waitUntilDone(call, phase: "start") else { throw SystemAudioRecorderError.timedOut }
        if let error = call.error { throw error }
    }

    func stopRecording() -> [Float] {
        guard !state.isAbandoned else { return [] }
        let call = Call()
        controlQueue.async { [inner, state] in
            call.samples = inner.stopRecording()
            _ = Self.markDone(call, state)
            call.finished.signal()
        }
        // 超时只丢掉这个 recorder 自己攒的那份返回值；录音窗口和混合模式用的都是实时送出去的样本，已录的不丢
        return waitUntilDone(call, phase: "stop") ? call.samples : []
    }

    /// 返回 false = 调用方已经等不及放弃了。
    private static func markDone(_ call: Call, _ state: State) -> Bool {
        state.lock.lock(); defer { state.lock.unlock() }
        guard !state.abandoned else { return false }
        call.done = true
        return true
    }

    /// 做完返回 true；超时放弃返回 false。
    private func waitUntilDone(_ call: Call, phase: String) -> Bool {
        if call.finished.wait(timeout: .now() + timeout) == .success { return true }
        state.lock.lock()
        let done = call.done
        if !done { state.abandoned = true }
        state.lock.unlock()
        if done {   // 恰好在超时这一刻做完：signal 马上就到，照成功算
            call.finished.wait()
            return true
        }
        CrashLogger.log("[SysAudio] WATCHDOG: \(phase) timed out after \(timeout)s — abandoning system audio")
        return false
    }
}
