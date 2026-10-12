import Foundation

/// 录音窗「麦克风全零」自愈重启后，以同一来源自动重新开录的一次性标记（跨进程，存 UserDefaults）。
///
/// 写入时机 = 真正重启前一刻（`AppState.attemptSelfHealIfIdle`，时间戳取重启时刻）；
/// 新进程在 `AppState.setup()` 开头同步消费。消费**无论新旧一律删除**，只有足够新鲜才返回来源——
/// 残留的旧标记绝不能让某次普通启动突然自己开始录音。
enum RecordingAutoRestartStore {
    enum Keys {
        static let marker = "recording.autoRestart.marker"
    }

    private enum Field {
        static let source = "source"
        static let createdAt = "createdAt"
    }

    /// 重启到新进程消费之间允许的最大间隔
    static let maxAge: TimeInterval = 120
    /// 允许的时钟回拨（标记时间略晚于「现在」）
    static let maxFutureSkew: TimeInterval = 5

    static func save(source: RecordingAudioSource, at date: Date, defaults: UserDefaults = .standard) {
        defaults.set(
            [Field.source: source.rawValue, Field.createdAt: date.timeIntervalSince1970],
            forKey: Keys.marker
        )
    }

    /// 一次性读取：先删后判，脏数据 / 过期 / 未来偏差过大一律返回 nil。
    static func consume(now: Date = Date(), defaults: UserDefaults = .standard) -> RecordingAudioSource? {
        let raw = defaults.object(forKey: Keys.marker)
        defaults.removeObject(forKey: Keys.marker)
        guard let marker = raw as? [String: Any],
              let rawSource = marker[Field.source] as? String,
              let source = RecordingAudioSource(rawValue: rawSource),
              let createdAt = (marker[Field.createdAt] as? NSNumber)?.doubleValue,
              isFresh(createdAt: Date(timeIntervalSince1970: createdAt), now: now) else {
            return nil
        }
        return source
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: Keys.marker)
    }

    /// 0 ≤ 年龄 ≤ maxAge，或标记时间晚于现在但不超过 maxFutureSkew。
    static func isFresh(createdAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        return age >= -maxFutureSkew && age <= maxAge
    }
}
