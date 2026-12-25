import XCTest
@testable import VowKy

/// 录到一半输出设备换了采样率（AirPods 一开麦就会）：换采样器跟着变，对方的声音不变速、两路不越错越开。
final class SystemAudioResamplingTests: XCTestCase {

    /// 一秒 440 Hz 正弦，按每块 480 个样本喂进去。
    @available(macOS 14.4, *)
    private func feed(_ resampling: SystemAudioTapRecorder.Resampling, rate: Double, seconds: Int) -> [Float] {
        let total = Int(rate) * seconds
        let wave = (0..<total).map { Float(sin(2 * Double.pi * 440 * Double($0) / rate)) * 0.5 }
        return stride(from: 0, to: total, by: 480).flatMap { start in
            resampling.convert(Array(wave[start..<min(start + 480, total)])) ?? []
        }
    }

    private func crossings(_ samples: ArraySlice<Float>) -> Int {
        zip(samples, samples.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
    }

    func testRateChangeMidSession_keepsSpeedAndPitch() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("系统声音要 macOS 14.4") }
        let resampling = try XCTUnwrap(SystemAudioTapRecorder.Resampling(sourceRate: 48_000, targetRate: 16_000))
        let before = feed(resampling, rate: 48_000, seconds: 2)
        XCTAssertEqual(before.count, 32_000, accuracy: 200)

        XCTAssertTrue(resampling.switchSource(to: 24_000))
        let after = feed(resampling, rate: 24_000, seconds: 2)
        XCTAssertEqual(after.count, 32_000, accuracy: 200, "还是两秒的声音，不能变成一秒")
        XCTAssertEqual(crossings(after[8_000..<24_000]), 440, accuracy: 3, "音高不能变")
    }

    func testSameOrBadRate_isIgnored() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("系统声音要 macOS 14.4") }
        let resampling = try XCTUnwrap(SystemAudioTapRecorder.Resampling(sourceRate: 48_000, targetRate: 16_000))
        XCTAssertFalse(resampling.switchSource(to: 48_000))
        XCTAssertFalse(resampling.switchSource(to: 0))
    }
}
