import Foundation
import CoreGraphics

/// 插入文字前等用户松开修饰键（纯逻辑 + 可注入依赖，便于单测）。
///
/// 停止快捷键常带 ⌘：识别很快时，CGEvent 合成按键在用户松手之前就发出，会继承仍按着的 ⌘，
/// 在苹果拼音等输入法下整句被当成快捷键吃掉、只剩字母「a」（合成键的 virtualKey 0 = A 键）。
/// 首次轮询就没有相关修饰键时零延迟返回；否则按 `pollInterval` 轮询，最多等 `timeout`。
enum ModifierReleaseWaiter {
    /// 只等这四个；CapsLock / fn 不会把合成按键变成快捷键，不等。
    static let relevant: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    struct Result: Equatable {
        let released: Bool
        /// 名义等待时长 = 轮询次数 × pollInterval（与注入的 sleep 无关，便于单测断言）。
        let waitedMs: Int
        let initialFlags: UInt64
        let finalFlags: UInt64
    }

    /// 异步等待：sleep 期间挂起而非阻塞，调用方在主线程上也不会卡 UI。
    static func wait(
        timeout: TimeInterval = 0.5,
        pollInterval: TimeInterval = 0.01,
        currentFlags: () -> CGEventFlags = { CGEventSource.flagsState(.hidSystemState) },
        sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> Result {
        let initial = currentFlags()
        var flags = initial
        let maxPolls = pollInterval > 0 ? Int((timeout / pollInterval).rounded()) : 0
        let pollNanos = UInt64((max(pollInterval, 0) * 1_000_000_000).rounded())
        var polls = 0
        while !flags.intersection(relevant).isEmpty && polls < maxPolls {
            await sleep(pollNanos)
            polls += 1
            flags = currentFlags()
        }
        return Result(
            released: flags.intersection(relevant).isEmpty,
            waitedMs: Int((Double(polls) * pollInterval * 1000).rounded()),
            initialFlags: initial.rawValue,
            finalFlags: flags.rawValue
        )
    }
}
