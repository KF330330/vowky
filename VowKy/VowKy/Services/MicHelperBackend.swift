import AVFoundation
import Foundation

/// 后端意外停了（辅助进程崩了、被杀了）时的上报。只有辅助进程后端会用到：
/// 进程内的 AVCaptureSession 不会无声无息地断流，而辅助进程一死就再没有任何 buffer，全零检测也看不到。
protocol MicCaptureBackendFailureReporting: AnyObject {
    /// 在后端自己的读取线程上回调；stop() 主动停的不算。
    var onUnexpectedStop: (() -> Void)? { get set }
}

/// 在 vowky-micd 辅助进程里采集的后端：每次 start 起一个新进程，stop 关掉它的 stdin 让它自己退出。
///
/// 为什么换进程能好：系统在 coreaudiod 里给每个用麦克风的进程挂一道「麦克风模式」处理（人声突显等），
/// 微信通话开始/挂断重配内置麦时这道处理会坏成「输入有声、输出恒 0」，且同一进程里再开采集也复用它；
/// 新进程拿到新的一道（2026-11-25 挂断实测，见 `AudioRecorder` 里的换进程逻辑）。
final class HelperProcessMicBackend: MicCaptureBackend, MicCaptureBackendFailureReporting {

    static var defaultExecutableURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/vowky-micd")
    }

    static var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: defaultExecutableURL.path)
    }

    private let executableURL: URL
    private let readyTimeout: TimeInterval
    private let exitTimeout: TimeInterval

    private let lock = NSLock()
    /// lock 保护
    private var _nativeFormat: AVAudioFormat?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stopping = false
    /// 读取线程读完（EOF）时 signal
    private var readerFinished: DispatchSemaphore?

    /// 交付回调与 stop 之间的屏障：stop 拿到它并置空 onBuffer 之后，不会再有任何回调。
    private let deliveryLock = NSLock()
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    var onUnexpectedStop: (() -> Void)?

    /// 读取线程专用：按（采样率, 声道数）缓存格式
    private var cachedFormat: AVAudioFormat?

    init(executableURL: URL = HelperProcessMicBackend.defaultExecutableURL,
         readyTimeout: TimeInterval = 3,
         exitTimeout: TimeInterval = 1.5) {
        self.executableURL = executableURL
        self.readyTimeout = readyTimeout
        self.exitTimeout = exitTimeout
    }

    var nativeFormat: AVAudioFormat? {
        lock.lock(); defer { lock.unlock() }
        return _nativeFormat
    }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let process = Process()
        process.executableURL = executableURL
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        deliveryLock.lock(); self.onBuffer = onBuffer; deliveryLock.unlock()

        do {
            try process.run()
        } catch {
            deliveryLock.lock(); self.onBuffer = nil; deliveryLock.unlock()
            throw AudioRecorderError.captureStartFailed(error)
        }

        let finished = DispatchSemaphore(value: 0)
        lock.lock()
        self.process = process
        self.stdinPipe = input
        self.readerFinished = finished
        self.stopping = false
        lock.unlock()

        let ready = DispatchSemaphore(value: 0)
        let readyBox = ReadyBox()
        let fd = output.fileHandleForReading.fileDescriptor
        let thread = Thread { [weak self] in
            self?.readLoop(fd: fd, ready: ready, readyBox: readyBox)
            // 让 Pipe 的读端活到读完为止
            withExtendedLifetime(output) {}
            finished.signal()
        }
        thread.name = "com.vowky.audio.helper.reader"
        thread.start()

        if ready.wait(timeout: .now() + readyTimeout) == .timedOut || readyBox.failure != nil || !readyBox.isReady {
            let reason = readyBox.failure ?? (readyBox.isReady ? "?" : "no ready within \(readyTimeout)s")
            CrashLogger.log("[Audio] mic helper failed to start: \(reason)")
            stop()
            throw AudioRecorderError.captureStartFailed(nil)
        }
        CrashLogger.log("[Audio] mic helper capturing (\(readyBox.info)) path=\(executableURL.lastPathComponent)")
    }

    func stop() {
        lock.lock()
        stopping = true
        let process = self.process
        let input = self.stdinPipe
        let finished = self.readerFinished
        self.process = nil
        self.stdinPipe = nil
        self.readerFinished = nil
        lock.unlock()

        guard let process else {
            deliveryLock.lock(); onBuffer = nil; deliveryLock.unlock()
            return
        }
        // 关 stdin = 让辅助进程自己停采集、退出；先等它把管道里剩下的样本送完（读到 EOF），再断开回调
        try? input?.fileHandleForWriting.close()
        let drained = finished?.wait(timeout: .now() + exitTimeout) == .success
        deliveryLock.lock(); onBuffer = nil; deliveryLock.unlock()
        if !drained || process.isRunning {
            let deadline = Date().addingTimeInterval(exitTimeout)
            while process.isRunning, Date() < deadline { usleep(10_000) }
        }
        if process.isRunning {
            CrashLogger.log("[Audio] mic helper pid=\(process.processIdentifier) did not exit — terminating")
            process.terminate()
            let deadline = Date().addingTimeInterval(0.5)
            while process.isRunning, Date() < deadline { usleep(10_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    // MARK: - Private

    private final class ReadyBox {
        private let lock = NSLock()
        private var _ready = false
        private var _failure: String?
        private var _info = ""
        var isReady: Bool { lock.lock(); defer { lock.unlock() }; return _ready }
        var failure: String? { lock.lock(); defer { lock.unlock() }; return _failure }
        var info: String { lock.lock(); defer { lock.unlock() }; return _info }
        func markReady(_ info: String) { lock.lock(); _ready = true; _info = info; lock.unlock() }
        func markFailed(_ reason: String) { lock.lock(); _failure = reason; lock.unlock() }
    }

    private func readLoop(fd: Int32, ready: DispatchSemaphore, readyBox: ReadyBox) {
        var signaledReady = false
        while let frame = MicHelperWire.readFrame(fd: fd) {
            guard let message = MicHelperWire.decode(frame) else {
                CrashLogger.log("[Audio] mic helper sent a malformed frame — dropping connection")
                break
            }
            switch message {
            case .ready(let info):
                readyBox.markReady(info)
                if !signaledReady { signaledReady = true; ready.signal() }
            case .failed(let reason):
                readyBox.markFailed(reason)
                if !signaledReady { signaledReady = true; ready.signal() }
            case .audio(let chunk):
                deliver(chunk)
            }
        }
        if !signaledReady { ready.signal() }

        lock.lock()
        let unexpected = !stopping && readyBox.isReady
        lock.unlock()
        if unexpected {
            CrashLogger.log("[Audio] mic helper stream ended unexpectedly")
            onUnexpectedStop?()
        }
    }

    private func deliver(_ chunk: MicHelperAudioChunk) {
        let frames = chunk.frameCount
        guard frames > 0 else { return }
        let channelCount = chunk.channels.count
        if cachedFormat == nil
            || cachedFormat!.sampleRate != chunk.sampleRate
            || Int(cachedFormat!.channelCount) != channelCount {
            cachedFormat = Self.makeFormat(sampleRate: chunk.sampleRate, channels: channelCount)
            lock.lock(); _nativeFormat = cachedFormat; lock.unlock()
        }
        guard let format = cachedFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let dst = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for (channel, samples) in chunk.channels.enumerated() {
            samples.withUnsafeBufferPointer { src in
                dst[channel].update(from: src.baseAddress!, count: frames)
            }
        }
        deliveryLock.lock()
        onBuffer?(buffer)
        deliveryLock.unlock()
    }

    /// 非交织 Float32；>2 声道必须带布局才能建（同 MicCaptureSession 的说明）。
    static func makeFormat(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        if let standard = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                        channels: AVAudioChannelCount(channels), interleaved: false) {
            return standard
        }
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else {
            return nil
        }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
    }
}

/// 进程级的采集路线判定：本进程的系统麦克风处理是否已判坏。
/// 判坏后本进程之后的各场（听写、录音转写、混合模式的麦克风一路）都直接在辅助进程里采，直到 App 重启。
/// 代价是每场开录多约 0.2 s（起进程）；换来不必为一道坏掉的系统处理重启整个 App。
final class MicCaptureRoute {
    static let shared = MicCaptureRoute()

    private let lock = NSLock()
    private var _prefersHelper = false

    var prefersHelper: Bool {
        lock.lock(); defer { lock.unlock() }
        return _prefersHelper
    }

    func setPrefersHelper(_ value: Bool) {
        lock.lock(); _prefersHelper = value; lock.unlock()
    }
}
