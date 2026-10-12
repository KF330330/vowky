import XCTest
@testable import VowKy

// MARK: - 麦克风信号链统计（只统计、不改样本）

final class MicSignalChainTests: XCTestCase {

    func test01_initialStats_allZero() {
        let chain = MicSignalChain()
        XCTAssertEqual(chain.stats, MicCaptureStats(sampleCount: 0, nonZeroCount: 0, preGainPeak: 0))
    }

    func test02_accumulatesAcrossIngests() {
        var chain = MicSignalChain()
        chain.ingest([0.1, 0.2, 0.3])
        chain.ingest([0.05, 0.4])
        chain.ingest([])
        XCTAssertEqual(chain.stats.sampleCount, 5)
        XCTAssertEqual(chain.stats.nonZeroCount, 5)
        XCTAssertEqual(chain.stats.preGainPeak, 0.4)
    }

    func test03_exactZerosNotCounted() {
        var chain = MicSignalChain()
        chain.ingest([0, 0, 0.5, 0, -0.0])
        chain.ingest([Float](repeating: 0, count: 100))
        XCTAssertEqual(chain.stats.sampleCount, 105)
        XCTAssertEqual(chain.stats.nonZeroCount, 1)
        XCTAssertEqual(chain.stats.preGainPeak, 0.5)
    }

    func test04_tinyValue_countsAsNonZero() {
        // 数字全零只可能是精确 0；真实底噪再小也算有信号
        var chain = MicSignalChain()
        chain.ingest([0, 1e-9, 0])
        XCTAssertEqual(chain.stats.nonZeroCount, 1)
        XCTAssertEqual(chain.stats.preGainPeak, 1e-9)
    }

    func test05_negativePeak_takesMagnitude() {
        var chain = MicSignalChain()
        chain.ingest([0.2, -0.7, 0.3])
        XCTAssertEqual(chain.stats.preGainPeak, 0.7)
        chain.ingest([-0.1])
        XCTAssertEqual(chain.stats.preGainPeak, 0.7, "峰值只增不减")
    }

    func test06_allZeroSession_peakZero() {
        var chain = MicSignalChain()
        chain.ingest([Float](repeating: 0, count: 1600))
        XCTAssertEqual(chain.stats, MicCaptureStats(sampleCount: 1600, nonZeroCount: 0, preGainPeak: 0))
    }
}
