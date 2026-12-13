import AVFoundation
import Darwin
import Foundation

// vowky-micd — VowKy 的麦克风采集辅助进程（按需起，一场采集一个进程）。
//
// 为什么要有它（2026-11-25 用微信通话挂断实锤）：系统给每个用麦克风的进程在 coreaudiod 里挂一道
// 「麦克风模式」处理（用户给 VowKy 选的是人声突显）。微信通话开始/挂断重配内置麦时，这道处理会坏：
// 输入一直有声，输出恒为数字 0；同一进程里再开采集也复用这道坏掉的处理，只有新进程才拿到好的。
// 所以主 app 平时照旧在自己进程里采集，录到一半变全零时起本进程接着采。
//
// 协议见 MicHelperWire：一起来就开采集，stdout 送 ready / audio 帧（失败送 failed 后退出）；
// stdin 读到 EOF（主 app 关了管道或主 app 已退出）→ 停采集、退出。绝不在主 app 不在时继续占着麦克风。

/// MicCaptureBackend.swift 里用到的两个错误（主 app 那份在 AudioRecorder.swift，带本地化，这里不需要）。
enum AudioRecorderError: Error {
    case noInputDevice
    case captureStartFailed(Error?)
}

// 真实 stdout 只给二进制帧；进程 stdout 指到 stderr，库里残留的打印不会污染帧通道（同 vowky-speechd）。
let frameOutFD = dup(STDOUT_FILENO)
_ = dup2(STDERR_FILENO, STDOUT_FILENO)
// 主 app 先走了，写帧拿到 EPIPE 就退出，不要被 SIGPIPE 直接杀掉（杀掉也行，但走不到 stop）
signal(SIGPIPE, SIG_IGN)

/// 采集回调（采集队列）与 ready（主线程）可能同时写，帧必须整帧串行写出。
let writeLock = NSLock()
let session = MicCaptureSession()

func send(_ payload: Data) -> Bool {
    writeLock.lock(); defer { writeLock.unlock() }
    return MicHelperWire.writeFrame(fd: frameOutFD, payload: payload)
}

func finish(_ code: Int32) -> Never {
    session.stop()
    exit(code)
}

let pid = getpid()
do {
    try session.start { buffer in
        guard let data = buffer.floatChannelData else { return }
        let payload = MicHelperWire.encodeAudio(
            sampleRate: buffer.format.sampleRate,
            channelCount: Int(buffer.format.channelCount),
            frameCount: Int(buffer.frameLength)
        ) { UnsafePointer(data[$0]) }
        if !send(payload) {
            // 主 app 不读了（已退出或已关管道）：不能留着麦克风不放
            DispatchQueue.global().async { finish(0) }
        }
    }
} catch {
    CrashLogger.log("[MicHelper] pid=\(pid) capture start failed: \(error)")
    _ = send(MicHelperWire.encodeFailed("\(error)"))
    exit(2)
}
CrashLogger.log("[MicHelper] pid=\(pid) capturing")
_ = send(MicHelperWire.encodeReady("pid=\(pid)"))

// 阻塞等 stdin 关闭；读到的字节一律忽略
var byte: UInt8 = 0
while read(STDIN_FILENO, &byte, 1) > 0 {}
CrashLogger.log("[MicHelper] pid=\(pid) stdin closed — stopping")
finish(0)
