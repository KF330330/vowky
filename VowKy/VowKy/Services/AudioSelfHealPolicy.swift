import Foundation

/// 音频层卡死后的自愈重启策略（纯逻辑，便于单测）。
///
/// 节流是硬约束：AppDelegate 的崩溃环检测阈值是「30 s 内 ≥3 次启动」，
/// 自愈每 `minInterval` 秒最多贡献 1 次启动，绝不可能把它触发。
enum AudioSelfHealPolicy {
    static let minInterval: TimeInterval = 600
    /// 决定重启到真正调用之间的缓冲：让「即将重启」的提示先被用户看见。
    static let relaunchDelay: TimeInterval = 1.5

    enum Decision: Equatable {
        case relaunch
        case throttled
    }

    /// 纯函数：从未重启过 → 重启；时钟回拨（elapsed < 0）→ 重启（宁可多重启一次也不要因为
    /// 一个坏时间戳把自愈永久卡死）；距上次不足 minInterval → 节流；否则重启。
    static func decide(now: Date, lastRelaunchAt: Date?, minInterval: TimeInterval = minInterval) -> Decision {
        guard let lastRelaunchAt else { return .relaunch }
        let elapsed = now.timeIntervalSince(lastRelaunchAt)
        if elapsed < 0 { return .relaunch }
        return elapsed < minInterval ? .throttled : .relaunch
    }
}

/// 自愈时间戳的持久化（跨进程存活，重启后仍能节流）。
enum AudioSelfHealStore {
    enum Keys {
        static let lastRelaunchAt = "audio.selfHeal.lastRelaunchAt"
    }

    static func loadLastRelaunchAt(defaults: UserDefaults = .standard) -> Date? {
        guard let raw = defaults.object(forKey: Keys.lastRelaunchAt) as? Double else { return nil }
        return Date(timeIntervalSince1970: raw)
    }

    static func saveLastRelaunchAt(_ date: Date, defaults: UserDefaults = .standard) {
        defaults.set(date.timeIntervalSince1970, forKey: Keys.lastRelaunchAt)
    }
}

/// 自愈请求的来由（共享同一份 600 s 节流）。
enum AudioSelfHealReason: Equatable {
    /// 采集后端卡死（看门狗上报）；phase ∈ {"start","stop"}
    case audioWedged(phase: String)
    /// 听写整段是数字全零
    case dictationDigitalZero
    /// 录音转写中麦克风全零；atStart = 开头即全零（整场无信号），false = 中途变全零
    case recordingDigitalZero(atStart: Bool)

    /// 匿名埋点用的短标签
    var analyticsTag: String {
        switch self {
        case .audioWedged: return "wedge"
        case .dictationDigitalZero: return "dict_zero"
        case .recordingDigitalZero(let atStart): return atStart ? "rec_zero_start" : "rec_zero_mid"
        }
    }

    /// 决定重启到真正调用之间的缓冲。听写停录后提示只在悬浮窗里短暂出现，多留 1 s 让它看得见。
    var relaunchDelay: TimeInterval {
        switch self {
        case .dictationDigitalZero: return 2.5
        case .audioWedged, .recordingDigitalZero: return AudioSelfHealPolicy.relaunchDelay
        }
    }
}

enum AudioSelfHealRequestOutcome: Equatable {
    /// 已排队，回到空闲后重启
    case scheduled
    /// 之前已排队，本次只并入（如重开录音的来源）
    case alreadyPending
    /// 距上次自愈不足节流间隔，不重启（调用方提示手动重启）
    case throttled
}

/// 听写停录后的信号判定（纯逻辑）：区分「麦克风数字全零」与「真实安静」。
///
/// 真实安静的房间总有微小底噪（非零），沿用原来的 noVoice 提示；
/// 只有足够长（≥ 2 s）且一个非零样本都没有才判数字全零——短按、蓝牙耳机预热这类短暂全零仍算安静。
enum DictationSignalVerdict: Equatable {
    case proceed
    case silent
    case digitalZero

    /// 与原静音检测同一阈值：峰值低于它即视为没有声音
    static let silenceAmplitude: Float = 0.0001
    /// 2 s @ 16 kHz
    static let minDigitalZeroSamples = 32_000

    static func classify(sampleCount: Int, preGainPeak: Float, nonZeroCount: Int) -> Self {
        if preGainPeak >= silenceAmplitude { return .proceed }
        if nonZeroCount == 0, sampleCount >= minDigitalZeroSamples { return .digitalZero }
        return .silent
    }

    /// 取不到会话统计（mock / 测试音频）时的兜底：峰值一旦 ≥ 阈值即提前退出，不扫全量。
    static func classify(samples: [Float]) -> Self {
        var peak: Float = 0
        var nonZero = 0
        for sample in samples {
            let magnitude = abs(sample)
            if magnitude >= silenceAmplitude { return .proceed }
            if magnitude != 0 { nonZero += 1 }
            if magnitude > peak { peak = magnitude }
        }
        return classify(sampleCount: samples.count, preGainPeak: peak, nonZeroCount: nonZero)
    }
}
