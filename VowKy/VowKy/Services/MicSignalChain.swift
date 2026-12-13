import Foundation

/// 一场麦克风会话的原始样本统计，供「数字全零」与「真实安静」的区分。
///
/// 背景（2026-10-09）：微信残留的语音处理单元把内置麦切成 3 声道原始模式后，长寿 VowKy 进程
/// 新开的采集样本恒为精确 0；真实安静的房间则总有微小底噪。故零只认精确 `== 0`。
struct MicCaptureStats: Equatable {
    var sampleCount: Int
    /// 只认精确 `!= 0`：1e-9 这类极小值也算非零。
    var nonZeroCount: Int
    /// 原始样本绝对值的最大值。名字沿用计划里的「增益前峰值」；本版本不加增益，即原始峰值。
    var preGainPeak: Float
}

protocol MicCaptureStatsProviding: AnyObject {
    /// 最近一场已结束会话的统计；会话进行中、尚未开始或走测试音频时为 nil。
    var lastSessionStats: MicCaptureStats? { get }
}

/// 麦克风「数字全零」状态翻转事件。
enum MicDigitalZeroEvent: Equatable {
    /// 连续精确 0 达到阈值。`neverHadSignal == true`：本场至今从未出现过任何非零样本
    /// （混合模式下由 `CompositeAudioRecorder` 改写为「整场所有声源都还没有过任何真实信号」）。
    case detected(neverHadSignal: Bool)
    /// 告警期间又收到非零样本。
    case cleared
}

/// 麦克风全零上报通道。与 `SystemAudioSilenceReporting` 同理，故意**不**并进 `AudioRecorderProtocol`。
protocol MicDigitalZeroReporting: AnyObject {
    /// 只在状态翻转时回调；`AudioRecorder` 在其处理队列上回调（不在主线程）。
    var onMicDigitalZeroChange: ((MicDigitalZeroEvent) -> Void)? { get set }
}

/// 数字全零检测（纯逻辑，仿 `SystemAudioTapRecorder.updateSilenceState`）：
/// 只认精确 `== 0`，1e-9 这类极小值也算有信号；只在状态翻转时返回事件。
struct MicDigitalZeroDetector {
    /// 3 s @ 16 kHz
    static let thresholdSamples = 48_000

    private var consecutiveZeroSamples = 0
    private var isReporting = false
    private(set) var hasSeenNonZero = false

    /// 重新计连续全零：不报 `.cleared`、不清「本场见过信号」。
    /// 换了采集来源后用它重新给新来源 3 s 的判定窗口（见 `AudioRecorder` 的换进程逻辑）。
    mutating func rearm() {
        consecutiveZeroSamples = 0
        isReporting = false
    }

    mutating func ingest(_ samples: [Float]) -> MicDigitalZeroEvent? {
        if let lastNonZero = samples.lastIndex(where: { $0 != 0 }) {
            hasSeenNonZero = true
            consecutiveZeroSamples = samples.count - 1 - lastNonZero
            if isReporting {
                isReporting = false
                return .cleared
            }
            return nil
        }
        consecutiveZeroSamples += samples.count
        if !isReporting, consecutiveZeroSamples >= Self.thresholdSamples {
            isReporting = true
            return .detected(neverHadSignal: !hasSeenNonZero)
        }
        return nil
    }
}

/// 麦克风信号链（纯逻辑）：本版本只累计统计与检测数字全零，**绝不改样本**。
struct MicSignalChain {
    private(set) var stats: MicCaptureStats
    private var zeroDetector = MicDigitalZeroDetector()
    /// 最近一批样本里有没有任何非零样本
    private(set) var lastBatchHadSignal = false

    /// 本场至今是否见过任何非零样本
    var hasSeenNonZero: Bool { zeroDetector.hasSeenNonZero }

    mutating func rearmZeroDetection() {
        zeroDetector.rearm()
    }

    init() {
        stats = MicCaptureStats(sampleCount: 0, nonZeroCount: 0, preGainPeak: 0)
    }

    /// 返回数字全零状态翻转事件（无翻转为 nil）。
    @discardableResult
    mutating func ingest(_ samples: [Float]) -> MicDigitalZeroEvent? {
        var nonZero = 0
        var peak = stats.preGainPeak
        for sample in samples {
            if sample != 0 { nonZero += 1 }
            let magnitude = abs(sample)
            if magnitude > peak { peak = magnitude }
        }
        stats.sampleCount += samples.count
        stats.nonZeroCount += nonZero
        stats.preGainPeak = peak
        lastBatchHadSignal = nonZero > 0
        return zeroDetector.ingest(samples)
    }
}
