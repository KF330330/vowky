import Foundation

// 主 app 与 vowky-micd（麦克风采集辅助进程）之间的线协议。同一份文件编进两端，保证编解码一致。
//
// 方向只有一个：辅助进程 stdout → 主 app。主 app 关掉它的 stdin 就是「停」。
// 帧格式与 SpeechIPCWire 相同（[UInt32 大端 长度][payload]），payload 首字节为 opcode；
// 帧读写这里单写一份，免得辅助进程为了它把识别协议的类型也编进来。
// 音频以原始 Float32 字节（host 序）直拷：两端同机同架构。

enum MicHelperOpcode: UInt8 {
    /// 采集已开始（AVCaptureSession 在跑）；body = UTF-8 说明（设备名等，只进日志）
    case ready = 0x01
    /// 一段非交织 Float32 音频；body = [Float64 位模式 采样率][UInt32 声道数][UInt32 帧数][声道 0 的帧…][声道 1 的帧…]…
    case audio = 0x02
    /// 采集起不来；body = UTF-8 原因。发完即退出
    case failed = 0x03
}

/// 一段解码后的音频：非交织，`channels[c]` 是第 c 声道，各声道等长。
struct MicHelperAudioChunk: Equatable {
    var sampleRate: Double
    var channels: [[Float]]

    var frameCount: Int { channels.first?.count ?? 0 }
}

enum MicHelperMessage: Equatable {
    case ready(String)
    case audio(MicHelperAudioChunk)
    case failed(String)
}

enum MicHelperWire {

    /// 单段音频上限：声道数与帧数都远超真实设备（48 kHz 下 1 s 的 buffer 也才 48 000 帧）。
    static let maxChannels = 64
    static let maxFrames = 1 << 20

    static func encodeReady(_ info: String) -> Data {
        var data = Data([MicHelperOpcode.ready.rawValue])
        data.append(Data(info.utf8))
        return data
    }

    static func encodeFailed(_ reason: String) -> Data {
        var data = Data([MicHelperOpcode.failed.rawValue])
        data.append(Data(reason.utf8))
        return data
    }

    /// 直接从非交织声道指针编码，避免中间数组。
    static func encodeAudio(sampleRate: Double,
                            channelCount: Int,
                            frameCount: Int,
                            channelData: (Int) -> UnsafePointer<Float>) -> Data {
        var data = audioHeader(sampleRate: sampleRate, channelCount: channelCount, frameCount: frameCount)
        for channel in 0..<channelCount {
            data.append(UnsafeBufferPointer(start: channelData(channel), count: frameCount))
        }
        return data
    }

    static func encodeAudio(_ chunk: MicHelperAudioChunk) -> Data {
        var data = audioHeader(sampleRate: chunk.sampleRate, channelCount: chunk.channels.count, frameCount: chunk.frameCount)
        for channel in chunk.channels {
            channel.withUnsafeBufferPointer { data.append($0) }
        }
        return data
    }

    /// 解码一帧 payload；格式不对返回 nil（调用方按「辅助进程坏了」处理）。
    static func decode(_ payload: Data) -> MicHelperMessage? {
        let bytes = [UInt8](payload)
        guard let first = bytes.first, let op = MicHelperOpcode(rawValue: first) else { return nil }
        switch op {
        case .ready:
            return .ready(String(decoding: bytes[1...], as: UTF8.self))
        case .failed:
            return .failed(String(decoding: bytes[1...], as: UTF8.self))
        case .audio:
            let headerSize = 1 + 8 + 4 + 4
            guard bytes.count >= headerSize else { return nil }
            let rateBits = readBigEndianUInt64(bytes, at: 1)
            let channelCount = Int(readBigEndianUInt32(bytes, at: 9))
            let frameCount = Int(readBigEndianUInt32(bytes, at: 13))
            guard channelCount >= 1, channelCount <= maxChannels,
                  frameCount >= 0, frameCount <= maxFrames,
                  bytes.count == headerSize + channelCount * frameCount * MemoryLayout<Float>.size else { return nil }
            let sampleRate = Double(bitPattern: rateBits)
            guard sampleRate.isFinite, sampleRate > 0 else { return nil }
            var channels: [[Float]] = []
            channels.reserveCapacity(channelCount)
            bytes.withUnsafeBytes { raw in
                for channel in 0..<channelCount {
                    let offset = headerSize + channel * frameCount * MemoryLayout<Float>.size
                    var samples = [Float](repeating: 0, count: frameCount)
                    samples.withUnsafeMutableBytes { dst in
                        dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + dst.count)]))
                    }
                    channels.append(samples)
                }
            }
            return .audio(MicHelperAudioChunk(sampleRate: sampleRate, channels: channels))
        }
    }

    // MARK: - 帧读写（阻塞，长度前缀）

    /// 单帧上限：一段 64 声道 × 2^20 帧的音频也装得下，防失步时狂分配内存
    static let maxFrameBytes = 1 + 8 + 4 + 4 + maxChannels * maxFrames * MemoryLayout<Float>.size

    /// 写一帧；任何 IO 错误（含对端已关）返回 false。
    static func writeFrame(fd: Int32, payload: Data) -> Bool {
        var frame = Data(capacity: payload.count + 4)
        appendBigEndian(&frame, UInt32(payload.count))
        frame.append(payload)
        return frame.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            guard var ptr = raw.baseAddress else { return true }
            var remaining = raw.count
            while remaining > 0 {
                let n = write(fd, ptr, remaining)
                if n > 0 {
                    ptr = ptr.advanced(by: n); remaining -= n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// 阻塞读一帧；EOF / 错误 / 超长返回 nil。
    static func readFrame(fd: Int32) -> Data? {
        guard let header = readExactly(fd: fd, count: 4) else { return nil }
        let length = Int(readBigEndianUInt32(header, at: 0))
        guard length > 0, length <= maxFrameBytes, let body = readExactly(fd: fd, count: length) else { return nil }
        return Data(body)
    }

    private static func readExactly(fd: Int32, count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            guard let base = raw.baseAddress else { return false }
            while got < count {
                let n = read(fd, base.advanced(by: got), count - got)
                if n > 0 { got += n }
                else if n == 0 { return false }       // EOF
                else { if errno == EINTR { continue }; return false }
            }
            return true
        }
        return ok ? buf : nil
    }

    // MARK: - Private

    private static func audioHeader(sampleRate: Double, channelCount: Int, frameCount: Int) -> Data {
        var data = Data(capacity: 1 + 8 + 4 + 4 + channelCount * frameCount * MemoryLayout<Float>.size)
        data.append(MicHelperOpcode.audio.rawValue)
        appendBigEndian(&data, sampleRate.bitPattern)
        appendBigEndian(&data, UInt32(channelCount))
        appendBigEndian(&data, UInt32(frameCount))
        return data
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ b: [UInt8], at i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    private static func readBigEndianUInt64(_ b: [UInt8], at i: Int) -> UInt64 {
        (UInt64(readBigEndianUInt32(b, at: i)) << 32) | UInt64(readBigEndianUInt32(b, at: i + 4))
    }
}
