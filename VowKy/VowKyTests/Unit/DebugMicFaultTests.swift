#if DEBUG
import AVFoundation
import XCTest
@testable import VowKy

// MARK: - DEBUG 麦克风故障注入（VOWKY_DEBUG_MIC_FAULT）

/// 由测试手动推送 buffer 的假后端：start 只记下回调，push 同步转发。
private final class ManualMicBackend: MicCaptureBackend {
    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    var nativeFormat: AVAudioFormat? { nil }

    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        self.onBuffer = onBuffer
    }

    func stop() {
        onBuffer = nil
    }

    func push(_ buffer: AVAudioPCMBuffer) {
        onBuffer?(buffer)
    }
}

final class DebugMicFaultTests: XCTestCase {

    // MARK: - 解析

    func test01_parse_validValues() {
        XCTAssertEqual(DebugMicFault.parse("zero"), .zero)
        XCTAssertEqual(DebugMicFault.parse("attenuate32"), .attenuate(db: 32))
        XCTAssertEqual(DebugMicFault.parse("zeroAfter10"), .zeroAfter(seconds: 10))
    }

    func test02_parse_nilAndInvalid_returnNil() {
        XCTAssertNil(DebugMicFault.parse(nil))
        for raw in ["", "none", "ZERO", "Zero", "attenuate", "attenuate20", "zeroAfter", "zeroAfter5", " zero", "zero "] {
            XCTAssertNil(DebugMicFault.parse(raw), "「\(raw)」不应被识别")
        }
    }

    func test03_label_matchesEnvValue() {
        XCTAssertEqual(DebugMicFault.zero.label, "zero")
        XCTAssertEqual(DebugMicFault.attenuate(db: 32).label, "attenuate32")
        XCTAssertEqual(DebugMicFault.zeroAfter(seconds: 10).label, "zeroAfter10")
    }

    // MARK: - 改写 buffer

    func test04_zero_clearsAllChannelsWithinFrameLength() throws {
        let (fault, inner, received) = try startFaultBackend(.zero)
        let buffer = makeBuffer(channels: 2, capacity: 10, frameLength: 8) { channel, i in Float(i + 1) * (channel == 0 ? 0.1 : -0.1) }
        inner.push(buffer)

        XCTAssertEqual(received.buffers.count, 1)
        for channel in 0..<2 {
            XCTAssertEqual(values(buffer, channel: channel, count: 8), [Float](repeating: 0, count: 8))
            // frameLength 之外不动
            XCTAssertEqual(buffer.floatChannelData![channel][8], Float(9) * (channel == 0 ? 0.1 : -0.1))
        }
        fault.stop()
    }

    func test05_attenuate32_scalesBy10PowMinus1_6() throws {
        let (fault, inner, _) = try startFaultBackend(.attenuate(db: 32))
        let original: (Int, Int) -> Float = { channel, i in (Float(i) - 4) * 0.1 + Float(channel) * 0.01 }
        let buffer = makeBuffer(channels: 3, capacity: 9, frameLength: 9, original)
        inner.push(buffer)

        let factor = Float(pow(10.0, -1.6))
        for channel in 0..<3 {
            for i in 0..<9 {
                let expected = original(channel, i) * factor
                XCTAssertEqual(buffer.floatChannelData![channel][i], expected, accuracy: abs(expected) * 1e-6 + 1e-12,
                               "ch\(channel)[\(i)]")
            }
        }
        fault.stop()
    }

    func test06_zeroAfter_keepsHeadZerosTail_acrossBuffers() throws {
        // 16 kHz 下 0.01 s = 160 帧：第 1 个 buffer（0–99）原样；第 2 个（100–199）前 60 帧原样、后 40 帧置 0；第 3 个全 0
        let (fault, inner, _) = try startFaultBackend(.zeroAfter(seconds: 0.01))
        let fill: (Int, Int) -> Float = { channel, i in 0.25 + Float(channel) * 0.25 + Float(i) * 0.001 }
        let first = makeBuffer(channels: 2, capacity: 100, frameLength: 100, fill)
        let second = makeBuffer(channels: 2, capacity: 100, frameLength: 100, fill)
        let third = makeBuffer(channels: 2, capacity: 100, frameLength: 100, fill)
        inner.push(first)
        inner.push(second)
        inner.push(third)

        for channel in 0..<2 {
            XCTAssertEqual(values(first, channel: channel, count: 100), (0..<100).map { fill(channel, $0) })
            let secondValues = values(second, channel: channel, count: 100)
            XCTAssertEqual(Array(secondValues[0..<60]), (0..<60).map { fill(channel, $0) })
            XCTAssertEqual(Array(secondValues[60..<100]), [Float](repeating: 0, count: 40))
            XCTAssertEqual(values(third, channel: channel, count: 100), [Float](repeating: 0, count: 100))
        }
        fault.stop()
    }

    func test07_zeroAfter_restartsTimingOnEachStart() throws {
        let inner = ManualMicBackend()
        let fault = DebugFaultMicBackend(wrapping: inner, fault: .zeroAfter(seconds: 0.01))
        let fill: (Int, Int) -> Float = { _, _ in 0.5 }

        try fault.start(onBuffer: { _ in })
        let late = makeBuffer(channels: 1, capacity: 200, frameLength: 200, fill)
        inner.push(late)
        XCTAssertEqual(values(late, channel: 0, count: 200).filter { $0 == 0 }.count, 40)
        fault.stop()

        // 新会话重新计时：前 160 帧原样
        try fault.start(onBuffer: { _ in })
        let fresh = makeBuffer(channels: 1, capacity: 160, frameLength: 160, fill)
        inner.push(fresh)
        XCTAssertEqual(values(fresh, channel: 0, count: 160), [Float](repeating: 0.5, count: 160))
        fault.stop()
    }

    func test08_forwardsSameBufferAfterRewrite() throws {
        let (fault, inner, received) = try startFaultBackend(.zero)
        let buffer = makeBuffer(channels: 1, capacity: 4, frameLength: 4) { _, _ in 0.3 }
        inner.push(buffer)
        XCTAssertEqual(received.buffers.count, 1)
        XCTAssertTrue(received.buffers.first === buffer, "应原地改写并转发同一个 buffer")
        XCTAssertEqual(values(received.buffers[0], channel: 0, count: 4), [0, 0, 0, 0])
        fault.stop()
    }

    // MARK: - 工具

    private final class Received {
        var buffers: [AVAudioPCMBuffer] = []
    }

    private func startFaultBackend(
        _ fault: DebugMicFault
    ) throws -> (DebugFaultMicBackend, ManualMicBackend, Received) {
        let inner = ManualMicBackend()
        let backend = DebugFaultMicBackend(wrapping: inner, fault: fault)
        let received = Received()
        try backend.start(onBuffer: { received.buffers.append($0) })
        return (backend, inner, received)
    }

    private func makeBuffer(
        channels: Int,
        capacity: Int,
        frameLength: Int,
        _ value: (Int, Int) -> Float
    ) -> AVAudioPCMBuffer {
        // 声道数 > 2 必须带布局才能构造（内置三麦阵列的 3 声道即如此）
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))!
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            interleaved: false,
            channelLayout: layout
        )
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity))!
        buffer.frameLength = AVAudioFrameCount(frameLength)
        for channel in 0..<channels {
            for i in 0..<capacity {
                buffer.floatChannelData![channel][i] = value(channel, i)
            }
        }
        return buffer
    }

    private func values(_ buffer: AVAudioPCMBuffer, channel: Int, count: Int) -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.floatChannelData![channel], count: count))
    }
}
#endif
