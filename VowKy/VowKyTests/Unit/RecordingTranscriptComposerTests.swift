import XCTest
@testable import VowKy

/// 录音插图合成（纯函数）：零图片逐字节不变、放置规则（因果优先）、链接编码。
final class RecordingTranscriptComposerTests: XCTestCase {
    private let textURL = URL(fileURLWithPath: "/tmp/vowky_composer/周会.md")

    private func plain(_ start: TimeInterval, _ text: String) -> TranscriptTimedBlock {
        TranscriptTimedBlock(start: start, text: text, speakerLabel: nil, startsParagraph: false)
    }

    /// 按 VM 分离路径的构造口径：每块都带标签，startsParagraph = 换人（首块 true）
    private func diarized(_ items: [(TimeInterval, Int, String)]) -> [TranscriptTimedBlock] {
        var previous: Int?
        return items.map { start, speaker, text in
            defer { previous = speaker }
            return TranscriptTimedBlock(
                start: start,
                text: text,
                speakerLabel: LL("diarization.speakerLabel", speaker),
                startsParagraph: speaker != previous
            )
        }
    }

    private func image(
        _ sequence: Int,
        anchor: TimeInterval,
        display: TimeInterval? = nil,
        name: String? = nil
    ) -> RecordingImageAnchor {
        RecordingImageAnchor(
            id: UUID(),
            anchorSeconds: anchor,
            displaySeconds: display ?? anchor,
            fileName: String(format: "img-%02d.png", sequence),
            originalName: name ?? "pic\(sequence).png",
            sequence: sequence
        )
    }

    private func markdown(_ image: RecordingImageAnchor) -> String {
        RecordingTranscriptComposer.imageMarkdown(image, textURL: textURL)
    }

    func test01_noImages_plainBlocksJoinWithNewline() {
        let blocks = [plain(0, "第一段"), plain(28, "第二段"), plain(56, "第三段")]
        let composed = RecordingTranscriptComposer.compose(blocks: blocks, images: [], textURL: textURL)
        XCTAssertEqual(composed, "第一段\n第二段\n第三段")
        XCTAssertEqual(composed, blocks.map(\.text).joined(separator: "\n"))
    }

    func test02_noImages_diarizedBlocksEqualSpeakerComposer() {
        let blocks = diarized([
            (0, 1, "甲一"),
            (1, 1, "甲二"),
            (2, 2, "乙一"),
            (3, 1, "甲三"),
        ])
        let expected = SpeakerSegmentComposer.compose([
            .init(speaker: 1, text: "甲一"),
            .init(speaker: 1, text: "甲二"),
            .init(speaker: 2, text: "乙一"),
            .init(speaker: 1, text: "甲三"),
        ], labelProvider: { LL("diarization.speakerLabel", $0) }, mergeConsecutive: true)

        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [], textURL: textURL),
            expected
        )
    }

    func test03_insertionIndex_causalPlacement() {
        let starts: [TimeInterval] = [0, 10, 20]
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: -1, blockStarts: starts), 0, "早于首块 → 最前")
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 5, blockStarts: starts), 1, "两块之间 → 前一块之后")
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 10, blockStarts: starts), 1, "恰等于某块 start → 放该块之前")
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 99, blockStarts: starts), 3, "晚于末块 → count")
        XCTAssertEqual(RecordingTranscriptComposer.insertionIndex(for: 5, blockStarts: []), 0)
    }

    func test04_imageBetweenBlocks_ownParagraphAndNextBlockStartsParagraph() {
        let blocks = [plain(0, "甲"), plain(10, "乙")]
        let pic = image(1, anchor: 5)
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [pic], textURL: textURL),
            "甲\n\n\(markdown(pic))\n\n乙"
        )
    }

    func test05_sameAnchorImagesFollowSequenceOrder() {
        let blocks = [plain(0, "甲"), plain(10, "乙")]
        let first = image(1, anchor: 5)
        let second = image(2, anchor: 5)
        // 传入顺序打乱：输出必须按 sequence 升序
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [second, first], textURL: textURL),
            "甲\n\n\(markdown(first))\n\n\(markdown(second))\n\n乙"
        )
    }

    func test06_diarized_sameSpeakerInterruptedByImage_reemitsLabel() {
        let blocks = diarized([(0, 1, "甲一"), (2, 1, "甲二")])
        let pic = image(1, anchor: 1)
        let label = LL("diarization.speakerLabel", 1)
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [pic], textURL: textURL),
            "\(label)甲一\n\n\(markdown(pic))\n\n\(label)甲二"
        )
    }

    func test07_imageMarkdown_encodesPathAndSanitizesAlt() {
        let url = URL(fileURLWithPath: "/tmp/vowky_composer/周会 (A) 100%.md")
        let pic = RecordingImageAnchor(
            id: UUID(),
            anchorSeconds: 80,
            displaySeconds: 75.9,
            fileName: "img-01.png",
            originalName: "图[1](终)\n.png",
            sequence: 1
        )
        XCTAssertEqual(
            RecordingTranscriptComposer.imageMarkdown(pic, textURL: url),
            "![01:15 图1终.png](周会%20%28A%29%20100%25.assets/img-01.png)"
        )

        let hashURL = URL(fileURLWithPath: "/tmp/vowky_composer/a#b?c.md")
        XCTAssertEqual(
            RecordingTranscriptComposer.imageMarkdown(pic, textURL: hashURL),
            "![01:15 图1终.png](a%23b%3Fc.assets/img-01.png)"
        )
    }

    func test08_singleBlock_anyPositiveAnchorPlacesImagesAfterWholeText() {
        let blocks = [plain(0, "整稿")]
        for anchor in [0.01, 3, 1_000] as [TimeInterval] {
            let pic = image(1, anchor: anchor)
            XCTAssertEqual(
                RecordingTranscriptComposer.compose(blocks: blocks, images: [pic], textURL: textURL),
                "整稿\n\n\(markdown(pic))",
                "anchor=\(anchor)"
            )
        }
    }

    func test09_joinsInlineBlocks_noSeparatorUnlessAfterImage() {
        let blocks = [
            plain(0, "a"),
            TranscriptTimedBlock(start: 5, text: "b", speakerLabel: nil, startsParagraph: false, joinsInline: true),
            plain(10, "c"),
        ]
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [], textURL: textURL),
            "ab\nc"
        )

        let early = image(1, anchor: 3)
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [early], textURL: textURL),
            "a\n\n\(markdown(early))\n\nb\nc",
            "图片后的行内块仍另起段落"
        )

        let late = image(1, anchor: 7)
        XCTAssertEqual(
            RecordingTranscriptComposer.compose(blocks: blocks, images: [late], textURL: textURL),
            "ab\n\n\(markdown(late))\n\nc"
        )
    }

    func test10_embedReferences_referenceDataURIsAndAbsoluteFallback() {
        let url = URL(fileURLWithPath: "/tmp/vowky composer/周会 A.md")
        let first = image(1, anchor: 3, name: "a.png")
        let second = image(2, anchor: 3, name: "b.png")
        let relative = "甲\n\n\(RecordingTranscriptComposer.imageMarkdown(first, textURL: url))"
            + "\n\n\(RecordingTranscriptComposer.imageMarkdown(second, textURL: url))"
        XCTAssertEqual(relative, "甲\n\n![00:03 a.png](周会%20A.assets/img-01.png)\n\n![00:03 b.png](周会%20A.assets/img-02.png)")

        XCTAssertEqual(
            RecordingTranscriptComposer.embedReferences(
                into: relative, images: [second, first], textURL: url,
                dataURIs: [first.id: "data:image/png;base64,QUJD"]
            ),
            "甲\n\n![00:03 a.png][img-01]\n\n![00:03 b.png](/tmp/vowky%20composer/周会%20A.assets/img-02.png)"
                + "\n\n[img-01]: data:image/png;base64,QUJD"
        )
        XCTAssertEqual(
            RecordingTranscriptComposer.absoluteImageLinkPath(second, textURL: url),
            "/tmp/vowky%20composer/周会%20A.assets/img-02.png"
        )

        // 无图且无 URI → 原样
        XCTAssertEqual(
            RecordingTranscriptComposer.embedReferences(into: "整稿", images: [], textURL: url, dataURIs: [:]),
            "整稿"
        )
        XCTAssertEqual(RecordingTranscriptComposer.referenceLabel(for: first), "img-01")
    }
}
