import XCTest
@testable import VowKy

final class SpeechAnalyzerTextCleanerTests: XCTestCase {

    // MARK: - clean

    func test01_removesSpaceBeforeCJKPunctuation() {
        XCTAssertEqual(
            SpeechAnalyzerTextCleaner.clean("今天天气很好 ，适合出门 。"),
            "今天天气很好，适合出门。"
        )
    }

    func test02_removesSpaceBetweenHanAndDigit() {
        XCTAssertEqual(SpeechAnalyzerTextCleaner.clean("第 10页"), "第10页")
        XCTAssertEqual(SpeechAnalyzerTextCleaner.clean("共 3 章"), "共3章")
    }

    func test03_keepsEnglishWordSpacing() {
        XCTAssertEqual(
            SpeechAnalyzerTextCleaner.clean("我在用 GitHub Actions 部署"),
            "我在用 GitHub Actions 部署"
        )
    }

    func test04_pureEnglishUntouched() {
        let english = "It costs 23 dollars , really ."
        XCTAssertEqual(SpeechAnalyzerTextCleaner.clean(english), english)
    }

    func test05_collapsesRepeatedSpaces() {
        XCTAssertEqual(SpeechAnalyzerTextCleaner.clean("你好  世界"), "你好 世界")
    }

    func test06_emptyString() {
        XCTAssertEqual(SpeechAnalyzerTextCleaner.clean(""), "")
    }

    // MARK: - assembleParagraphs

    private func piece(_ text: String, _ start: Double, _ end: Double) -> SpeechAnalyzerTextCleaner.TimedText {
        .init(text: text, start: start, end: end)
    }

    func test07_insertsNewlineAtLongGap() {
        let output = SpeechAnalyzerTextCleaner.assembleParagraphs([
            piece("第一句。", 0, 3),
            piece("第二句。", 3.5, 6),      // 间隙 0.5s < 1.5s → 拼接
            piece("新段落。", 8.0, 10),     // 间隙 2.0s > 1.5s → 换行
        ])
        XCTAssertEqual(output, "第一句。第二句。\n新段落。")
    }

    func test08_skipsEmptyPiecesAndTrimsEdges() {
        let output = SpeechAnalyzerTextCleaner.assembleParagraphs([
            piece("", 0, 1),
            piece(" Hello world", 1.2, 3),
        ])
        XCTAssertEqual(output, "Hello world")
    }

    func test09_emptyInput() {
        XCTAssertEqual(SpeechAnalyzerTextCleaner.assembleParagraphs([]), "")
    }

    // MARK: - assembleTimedTranscript（快速引擎录音终稿时间块）

    private func block(_ start: TimeInterval, _ text: String, _ afterNewline: Bool) -> TimedTranscriptBlock {
        TimedTranscriptBlock(start: start, text: text, afterNewline: afterNewline)
    }

    /// 由 run 列表拼一个片段：(run 文本, start, end)；片段 start/end 缺省取首个/末个有时间的 run。
    private func runPiece(
        _ runs: [(String, TimeInterval?, TimeInterval?)],
        start: TimeInterval? = nil,
        end: TimeInterval? = nil
    ) -> SpeechAnalyzerTextCleaner.TimedText {
        var timedRuns: [SpeechAnalyzerTextCleaner.TimedRun] = []
        var text = ""
        var offset = 0
        for (runText, runStart, runEnd) in runs {
            let length = runText.unicodeScalars.count
            timedRuns.append(.init(scalarOffset: offset, scalarLength: length, start: runStart, end: runEnd))
            offset += length
            text += runText
        }
        let pieceStart = start ?? runs.compactMap { $0.1 }.first ?? 0
        let pieceEnd = end ?? runs.compactMap { $0.2 }.last ?? pieceStart
        return .init(text: text, start: pieceStart, end: pieceEnd, runs: timedRuns)
    }

    /// 装配并断言拼回不变量：joined(blocks) == text == clean(assembleParagraphs(input)).trim
    @discardableResult
    private func timed(
        _ input: [SpeechAnalyzerTextCleaner.TimedText],
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> TimedTranscript {
        let transcript = SpeechAnalyzerTextCleaner.assembleTimedTranscript(input)
        let expectedText = SpeechAnalyzerTextCleaner.clean(SpeechAnalyzerTextCleaner.assembleParagraphs(input))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(transcript.text, expectedText, "text 必须与改动前公式逐字节相同 \(message)", file: file, line: line)
        XCTAssertEqual(TimedTranscript.joined(transcript.blocks), transcript.text, "拼回不变量 \(message)", file: file, line: line)
        return transcript
    }

    func test10_timedTranscript_cjkQuirksAlignAndMergeSentences() {
        let transcript = timed([
            piece("今天天气很好 ，", 0, 2),
            piece("适合出门 。", 2.1, 4),
            piece("明天呢？", 4.2, 6),
        ])
        XCTAssertEqual(transcript.text, "今天天气很好，适合出门。明天呢？")
        // 第一片段以「，」结尾不封块（跨度不足 8 s），句末「。」封块
        XCTAssertEqual(transcript.blocks, [
            block(0, "今天天气很好，适合出门。", false),
            block(4.2, "明天呢？", false),
        ])
    }

    func test11_timedTranscript_paragraphGapStartsNewBlock() {
        let transcript = timed([
            piece("第一句。", 0, 3),
            piece("第二句。", 3.5, 6),
            piece("新段落。", 8, 10),
        ])
        XCTAssertEqual(transcript.text, "第一句。第二句。\n新段落。")
        XCTAssertEqual(transcript.blocks, [
            block(0, "第一句。", false),
            block(3.5, "第二句。", false),
            block(8, "新段落。", true),
        ])
    }

    func test12_timedTranscript_mixedScriptCollapsesDoubleSpaceAcrossPieces() {
        let transcript = timed([
            piece("你好。 ", 0, 1),
            piece(" Hi there.", 1.2, 3),
        ])
        XCTAssertEqual(transcript.text, "你好。 Hi there.")
        XCTAssertEqual(transcript.blocks, [
            block(0, "你好。 ", false),
            block(1.2, "Hi there.", false),
        ])
    }

    func test13_timedTranscript_whitespacePiecesAndEdgeTrimKeepJoinInvariant() {
        let inputs: [[SpeechAnalyzerTextCleaner.TimedText]] = [
            [piece(" ", 0, 1), piece("A", 1.1, 2)],                                  // 无间隙
            [piece("A", 0, 1), piece("  ", 3, 4), piece("B", 6, 7)],                 // 两次间隙
            [piece(" ", 0, 1), piece("B", 3, 4)],                                    // 间隙
            [piece("A", 0, 1), piece(" ", 3, 4)],                                    // 间隙
            [piece("", 0, 1), piece("A", 1.1, 2), piece("", 2.1, 3)],
            [piece("Hello world. ", 0, 2), piece(" It is fine.", 2.2, 4)],          // 纯英文，clean 原样
            [piece("第 10页 ，", 0, 2), piece("共 3 章 。", 4, 6)],                    // 间隙
        ]
        for (index, input) in inputs.enumerated() {
            let transcript = timed(input, "case \(index)")
            XCTAssertFalse(transcript.text.isEmpty, "case \(index)")
            XCTAssertFalse(transcript.blocks.isEmpty, "case \(index)")
        }
    }

    func test14_cleanedOffsets_subsequenceAndFailure() {
        XCTAssertNil(SpeechAnalyzerTextCleaner.cleanedOffsets(
            assembled: Array("ab".unicodeScalars),
            cleaned: Array("abc".unicodeScalars),
            entries: [0]
        ))
        XCTAssertEqual(SpeechAnalyzerTextCleaner.cleanedOffsets(
            assembled: Array("a  b".unicodeScalars),
            cleaned: Array("a b".unicodeScalars),
            entries: [0, 1, 3]
        ), [0, 1, 2])
    }

    func test15_timedTranscript_hardTerminatorBeforeClosingQuoteSeals() {
        let transcript = timed([
            piece("他说“好。”", 0, 1),
            piece("然后走了", 1.1, 2),
        ])
        XCTAssertEqual(transcript.blocks, [
            block(0, "他说“好。”", false),
            block(1.1, "然后走了", false),
        ])
    }

    func test16_timedTranscript_softTerminatorWithShortSpanDoesNotSeal() {
        let transcript = timed([
            piece("A，", 0, 1),
            piece("B，", 1.1, 2),
            piece("C", 2.1, 3),
        ])
        XCTAssertEqual(transcript.blocks, [block(0, "A，B，C", false)])
    }

    func test17_timedTranscript_runLevelSplitInsideSingleResult() {
        // 单个 isFinal 结果，逐字 run、每字 0.2 s 首尾相接；「。」run 无时间
        let characters = Array("今天我们开始讨论。然后继续说")
        let runs: [(String, TimeInterval?, TimeInterval?)] = characters.enumerated().map { index, character in
            character == "。"
                ? (String(character), nil, nil)
                : (String(character), Double(index * 2) / 10, Double((index + 1) * 2) / 10)
        }
        let transcript = timed([runPiece(runs, start: 0, end: 2.8)])
        XCTAssertEqual(transcript.text, "今天我们开始讨论。然后继续说")
        XCTAssertEqual(transcript.blocks, [
            block(0, "今天我们开始讨论。", false),
            block(1.8, "然后继续说", false),
        ])
    }

    func test18_timedTranscript_noPunctuationRunLevelCapsBlockAt30Seconds() {
        // 60 个汉字、每字 0.6 s（0–36 s），无任何标点、无停顿
        let characters = Array(String(repeating: "一二三四五六七八九十", count: 6))
        XCTAssertEqual(characters.count, 60)
        let runs: [(String, TimeInterval?, TimeInterval?)] = characters.enumerated().map { index, character in
            (String(character), Double(index * 6) / 10, Double((index + 1) * 6) / 10)
        }
        let transcript = timed([runPiece(runs)])
        XCTAssertEqual(transcript.blocks.count, 2)
        // 第 51 个字（30.0–30.6）并入会让跨度 30.6 > 30 → 在它之前封块
        XCTAssertEqual(transcript.blocks[1].start, 30.0, accuracy: 1e-9)
        XCTAssertEqual(transcript.blocks[0].text.count, 50)
        XCTAssertEqual(TimedTranscript.joined(transcript.blocks), transcript.text)

        let starts = transcript.blocks.map(\.start)
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 20, blockStarts: starts), 1, "锚点 20 → 块 1 之后")
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 32, blockStarts: starts), 2, "锚点 32 → 块 2 之后")
    }

    func test19_timedTranscript_noPunctuationPieceLevelCapsBlockAt30Seconds() {
        let transcript = timed([
            piece("甲甲甲", 0, 25),
            piece("乙乙乙", 25.1, 50),
            piece("丙丙丙", 50.1, 75),
        ])
        XCTAssertEqual(transcript.blocks, [
            block(0, "甲甲甲", false),
            block(25.1, "乙乙乙", false),
            block(50.1, "丙丙丙", false),
        ])
        let starts = transcript.blocks.map(\.start)
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 20, blockStarts: starts), 1)
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 45, blockStarts: starts), 2)
    }

    func test20_timedTranscript_pauseSealsBlock() {
        // 逐字 0.2 s；第 5 字与第 6 字之间空 1.0 s
        let characters = Array("一二三四五六七八九十")
        let runs: [(String, TimeInterval?, TimeInterval?)] = characters.enumerated().map { index, character in
            let shift: TimeInterval = index >= 5 ? 1.0 : 0
            return (String(character), Double(index * 2) / 10 + shift, Double((index + 1) * 2) / 10 + shift)
        }
        let transcript = timed([runPiece(runs)])
        XCTAssertEqual(transcript.blocks, [
            block(0, "一二三四五", false),
            block(2.0, "六七八九十", false),
        ])
    }

    func test21_timedTranscript_softTerminatorSealsOnlyAfterMinimumSpan() {
        // 逐字 0.5 s；「，」在 2.5–3.0 s 与 8.5–9.0 s 处，无硬终止符
        let text = "甲乙丙丁戊，己庚辛壬癸子丑寅卯辰巳，午未申酉戌亥"
        let characters = Array(text)
        XCTAssertEqual(characters.count, 24)
        let runs: [(String, TimeInterval?, TimeInterval?)] = characters.enumerated().map { index, character in
            (String(character), Double(index * 5) / 10, Double((index + 1) * 5) / 10)
        }
        let transcript = timed([runPiece(runs)])
        XCTAssertEqual(transcript.text, text)
        // 3 s 处跨度 < 8 不封；9 s 处跨度 ≥ 8 封
        XCTAssertEqual(transcript.blocks, [
            block(0, "甲乙丙丁戊，己庚辛壬癸子丑寅卯辰巳，", false),
            block(9.0, "午未申酉戌亥", false),
        ])
    }

    func test22_timedTranscript_untimedRunInheritsAndAlignsAfterClean() {
        // " ，" run 无时间，夹在两个有时间的字之间；clean 删掉那个空格；「世」前停顿 1.0 s 封块
        let transcript = timed([runPiece([
            ("你", 0, 0.2),
            ("好", 0.2, 0.4),
            (" ，", nil, nil),
            ("世", 1.4, 1.6),
            ("界", 1.6, 1.8),
        ], start: 0, end: 1.8)])
        XCTAssertEqual(transcript.text, "你好，世界")
        XCTAssertEqual(transcript.blocks, [
            block(0, "你好，", false),
            block(1.4, "世界", false),
        ], "「，」归前一块末尾")
    }
}
