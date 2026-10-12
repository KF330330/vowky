import XCTest
@testable import VowKy

// MARK: - 听写停录判定：数字全零 vs 真实安静 vs 正常

final class DictationSignalVerdictTests: XCTestCase {

    // MARK: - 按会话统计判定

    func test01_rawPeakBelowSilence_nonZero_isSilent() {
        // 原始峰值 5e-5 但样本非零：真实安静的房间，维持原来的 noVoice
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 48_000, preGainPeak: 5e-5, nonZeroCount: 48_000),
            .silent
        )
    }

    func test02_allZero_1_9s_isSilent() {
        // 短按 / 蓝牙耳机预热的短暂全零仍算安静
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 30_400, preGainPeak: 0, nonZeroCount: 0),
            .silent
        )
    }

    func test03_allZero_2s_isDigitalZero() {
        XCTAssertEqual(DictationSignalVerdict.minDigitalZeroSamples, 32_000)
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 32_000, preGainPeak: 0, nonZeroCount: 0),
            .digitalZero
        )
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 31_999, preGainPeak: 0, nonZeroCount: 0),
            .silent
        )
    }

    func test04_singleTinyNonZero_inLongZeroRun_isSilent() {
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 160_000, preGainPeak: 1e-9, nonZeroCount: 1),
            .silent,
            "只要出现过一个非零样本就不是数字全零"
        )
    }

    func test05_peakAtThreshold_proceeds() {
        XCTAssertEqual(DictationSignalVerdict.silenceAmplitude, 0.0001)
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 16_000, preGainPeak: 0.0001, nonZeroCount: 10),
            .proceed
        )
        XCTAssertEqual(
            DictationSignalVerdict.classify(sampleCount: 16_000, preGainPeak: 0.3, nonZeroCount: 16_000),
            .proceed
        )
    }

    // MARK: - 按样本兜底判定（mock / 取不到统计时）

    func test06_samples_rawPeak5e5_nonZero_isSilent() {
        let samples = (0..<48_000).map { $0 % 2 == 0 ? Float(5e-5) : Float(-5e-5) }
        XCTAssertEqual(DictationSignalVerdict.classify(samples: samples), .silent)
    }

    func test07_samples_allZero_1_9s_isSilent_2s_isDigitalZero() {
        XCTAssertEqual(DictationSignalVerdict.classify(samples: [Float](repeating: 0, count: 30_400)), .silent)
        XCTAssertEqual(DictationSignalVerdict.classify(samples: [Float](repeating: 0, count: 32_000)), .digitalZero)
    }

    func test08_samples_tinyValue_isSilent() {
        var samples = [Float](repeating: 0, count: 48_000)
        samples[24_000] = 1e-9
        XCTAssertEqual(DictationSignalVerdict.classify(samples: samples), .silent)
    }

    func test09_samples_loudAnywhere_proceeds() {
        var samples = [Float](repeating: 0, count: 48_000)
        samples[47_999] = -0.2
        XCTAssertEqual(DictationSignalVerdict.classify(samples: samples), .proceed)
        XCTAssertEqual(DictationSignalVerdict.classify(samples: [Float](repeating: 0.1, count: 16_000)), .proceed)
    }

    func test10_samples_agreeWithStatsClassification() {
        let cases: [[Float]] = [
            [Float](repeating: 0, count: 40_000),
            [Float](repeating: 0, count: 10_000),
            (0..<40_000).map { $0 % 7 == 0 ? Float(3e-5) : 0 },
            (0..<40_000).map { _ in Float(0.05) },
        ]
        for samples in cases {
            let peak = samples.map { abs($0) }.max() ?? 0
            let nonZero = samples.filter { $0 != 0 }.count
            XCTAssertEqual(
                DictationSignalVerdict.classify(samples: samples),
                DictationSignalVerdict.classify(sampleCount: samples.count, preGainPeak: peak, nonZeroCount: nonZero)
            )
        }
    }
}
