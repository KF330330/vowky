import XCTest
@testable import VowKy

@MainActor
final class RecordingTranscriptionServiceTests: XCTestCase {
    func testOutputStoreCreatesDirectoryAndAvoidsDuplicateNames() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_output_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let date = Date(timeIntervalSince1970: 1_800_000_000)

        let first = try store.prepareOutput(startedAt: date)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        try "existing".write(to: first.textURL, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: first.audioURL.path, contents: Data())

        let second = try store.prepareOutput(startedAt: date)
        XCTAssertNotEqual(first.textURL.lastPathComponent, second.textURL.lastPathComponent)
        XCTAssertTrue(second.textURL.lastPathComponent.hasSuffix("-2.md"))
        XCTAssertTrue(second.audioURL.lastPathComponent.hasSuffix("-2.wav"))
    }

    // MARK: - 录音中改文件名

    func testSanitizedBaseNameNormalizesSeparatorsExtensionAndDots() throws {
        typealias Store = RecordingTranscriptionOutputStore

        XCTAssertEqual(Store.sanitizedBaseName(" a/b:c.MD "), "a-b-c")
        XCTAssertEqual(Store.sanitizedBaseName("..hidden."), "hidden")
        XCTAssertEqual(Store.sanitizedBaseName("\t会议\n"), "会议")

        XCTAssertNil(Store.sanitizedBaseName("   "))
        XCTAssertNil(Store.sanitizedBaseName(""))
        XCTAssertNil(Store.sanitizedBaseName(".md"))

        let longASCII = try XCTUnwrap(Store.sanitizedBaseName(String(repeating: "x", count: 100)))
        XCTAssertEqual(longASCII.count, 60)

        // NAME_MAX 255 字节：中日韩字符 3 字节/个，字符数闸之外还要有字节闸
        let longCJK = try XCTUnwrap(Store.sanitizedBaseName(String(repeating: "汉", count: 70)))
        XCTAssertLessThanOrEqual(longCJK.utf8.count, 200)
    }

    func testRenameOutputMovesAudioAndDerivesTextURL() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data([1, 2, 3, 4]))

        let renamed = try store.renameOutput(prepared, toBaseName: "会议")

        XCTAssertTrue(FileManager.default.fileExists(atPath: renamed.audioURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.audioURL.path))
        XCTAssertEqual(renamed.audioURL.lastPathComponent, "会议.wav")
        XCTAssertEqual(renamed.textURL.lastPathComponent, "会议.md")
        XCTAssertEqual(renamed.startedAt, prepared.startedAt)
        XCTAssertEqual(try Data(contentsOf: renamed.audioURL), Data([1, 2, 3, 4]))
    }

    func testRenameOutputAvoidsCollisionWithExistingFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data())
        try "old".write(to: directory.appendingPathComponent("会议.md"), atomically: true, encoding: .utf8)

        let renamed = try store.renameOutput(prepared, toBaseName: "会议")

        XCTAssertEqual(renamed.audioURL.lastPathComponent, "会议-2.wav")
        XCTAssertEqual(renamed.textURL.lastPathComponent, "会议-2.md")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("会议.md")), "old")
    }

    /// 他人录音的派生侧车（字幕实录 / 双语）也算冲突：否则新录音的侧车会覆盖旧文稿。
    func testRenameOutputAvoidsCollisionWithSidecarOfOtherRecording() throws {
        func assertAvoidsCollision(
            with sidecarURL: (URL) -> URL,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("vowky_recording_sidecar_\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: directory) }

            let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
            let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
            FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data())

            let existing = sidecarURL(directory.appendingPathComponent("会议.md"))
            try "old".write(to: existing, atomically: true, encoding: .utf8)

            let renamed = try store.renameOutput(prepared, toBaseName: "会议")

            XCTAssertEqual(renamed.audioURL.lastPathComponent, "会议-2.wav", file: file, line: line)
            XCTAssertEqual(renamed.textURL.lastPathComponent, "会议-2.md", file: file, line: line)
            XCTAssertEqual(try String(contentsOf: existing), "old", file: file, line: line)
        }

        try assertAvoidsCollision(with: SubtitleDisplayRecorder.outputURL(for:))
        try assertAvoidsCollision(with: BilingualTranscriptComposer.outputURL(for:))
    }

    func testRenameOutputToCurrentBaseIsNoOp() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data())
        let currentBase = prepared.audioURL.deletingPathExtension().lastPathComponent

        XCTAssertEqual(try store.renameOutput(prepared, toBaseName: currentBase), prepared)
        XCTAssertEqual(try store.renameOutput(prepared, toBaseName: currentBase.uppercased()), prepared)
        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.audioURL.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
    }

    func testRenameOutputThrowsWhenAudioMissing() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))

        XCTAssertThrowsError(try store.renameOutput(prepared, toBaseName: "会议"))
    }

    // MARK: - 录音插图目录（<基名>.assets/）随改名联动

    func testRenameOutputMovesAssetsDirectory() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data([1, 2]))
        try FileManager.default.createDirectory(at: prepared.assetsDirectoryURL, withIntermediateDirectories: true)
        try Data([9]).write(to: prepared.assetsDirectoryURL.appendingPathComponent("img-01.png"))

        let renamed = try store.renameOutput(prepared, toBaseName: "会议")

        XCTAssertEqual(renamed.assetsDirectoryURL.lastPathComponent, "会议.assets")
        XCTAssertEqual(
            try Data(contentsOf: renamed.assetsDirectoryURL.appendingPathComponent("img-01.png")),
            Data([9])
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.assetsDirectoryURL.path))
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
            ["会议.wav", "会议.assets"]
        )
    }

    /// 他人录音的 .assets 目录也算冲突：否则新录音的图片会混进旧录音的目录。
    func testRenameOutputAvoidsCollisionWithAssetsDirectoryOfOtherRecording() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_sidecar_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(outputDirectory: directory)
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data())

        let existing = RecordingImageAssetStore.assetsDirectoryURL(for: directory.appendingPathComponent("会议.md"))
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
        try "old".write(to: existing.appendingPathComponent("img-01.png"), atomically: true, encoding: .utf8)

        let renamed = try store.renameOutput(prepared, toBaseName: "会议")

        XCTAssertEqual(renamed.audioURL.lastPathComponent, "会议-2.wav")
        XCTAssertEqual(renamed.textURL.lastPathComponent, "会议-2.md")
        XCTAssertEqual(try String(contentsOf: existing.appendingPathComponent("img-01.png")), "old")
    }

    func testRenameOutputRollsBackAssetsDirectoryWhenAudioMoveFails() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_rename_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = RecordingTranscriptionOutputStore(
            outputDirectory: directory,
            fileManager: WavMoveFailingFileManager()
        )
        let prepared = try store.prepareOutput(startedAt: Date(timeIntervalSince1970: 1_800_000_000))
        FileManager.default.createFile(atPath: prepared.audioURL.path, contents: Data([1]))
        try FileManager.default.createDirectory(at: prepared.assetsDirectoryURL, withIntermediateDirectories: true)
        try Data([9]).write(to: prepared.assetsDirectoryURL.appendingPathComponent("img-01.png"))

        XCTAssertThrowsError(try store.renameOutput(prepared, toBaseName: "会议"))

        XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: prepared.assetsDirectoryURL.appendingPathComponent("img-01.png").path
        ), "wav 搬失败时图片目录必须搬回原位")
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(contents.contains { $0.hasPrefix("会议") }, "不该留下半个新名字：\(contents)")
    }

    func testEngineReturnsSenseVoiceFinalTextAndWritesWAV() async throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_engine_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let finalRecognizer = MockSpeechRecognizer()
        finalRecognizer.queuedRecognizeResults = ["第一段", "第二段", "第三段"]

        let writer = try WAVSampleFileWriter(url: audioURL)
        // previewDecodeInterval 取大值：本测试只验证最终稿路径，不触发预览解码
        let engine = RecordingTranscriptionEngine(
            finalRecognizer: finalRecognizer,
            writer: writer,
            sampleRate: 10,
            finalSegmentDuration: 0.2,
            finalBoundarySearchWindow: 0,
            previewDecodeInterval: 100
        )

        let stream = AsyncStream<[Float]> { continuation in
            continuation.yield([0.1, 0.2])
            continuation.yield([0.3, 0.4])
            continuation.yield([0.5])
            continuation.finish()
        }

        let result = try await engine.run(audioChunks: stream) { _ in }

        XCTAssertEqual(result.finalText, "第一段\n第二段\n第三段")
        XCTAssertEqual(finalRecognizer.receivedSamples, [[Float(0.1), Float(0.2)], [Float(0.3), Float(0.4)], [Float(0.5)]])
        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: audioURL))
        XCTAssertEqual(samples, [Float(0.1), Float(0.2), Float(0.3), Float(0.4), Float(0.5)])
    }

    func testEngineThrowsWhenSenseVoiceReturnsNoFinalText() async throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_engine_empty_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let finalRecognizer = MockSpeechRecognizer()
        finalRecognizer.recognizeResult = ""

        let writer = try WAVSampleFileWriter(url: audioURL)
        let engine = RecordingTranscriptionEngine(
            finalRecognizer: finalRecognizer,
            writer: writer,
            sampleRate: 10,
            finalSegmentDuration: 0.2,
            finalBoundarySearchWindow: 0,
            previewDecodeInterval: 100
        )

        let stream = AsyncStream<[Float]> { continuation in
            continuation.yield([0.1, 0.2])
            continuation.finish()
        }

        do {
            _ = try await engine.run(audioChunks: stream) { _ in }
            XCTFail("Expected no final recognition text error")
        } catch let error as RecordingTranscriptionError {
            XCTAssertEqual(error, .noFinalRecognitionText)
        }
    }

    func testEngineSplitsOversizedTailIntoBoundedChunks() async throws {
        // P0 回归（2026-08-02）：停止时剩余 pending 曾整段单发送识别——29.9s 尾段
        // 超过 SenseVoice 有效上限（>28s 病态区，真实录音整稿被解成 11 字碎片）。
        // 现应按低能量边界拆块，任何一次识别输入 ≤ (28+2)s。
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_engine_tail_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let finalRecognizer = MockSpeechRecognizer()
        finalRecognizer.queuedRecognizeResults = ["尾段一", "尾段二"]

        let writer = try WAVSampleFileWriter(url: audioURL)
        // finalSegmentDuration/finalBoundarySearchWindow 用生产默认（28/2）
        let engine = RecordingTranscriptionEngine(
            finalRecognizer: finalRecognizer,
            writer: writer,
            sampleRate: 10,
            previewDecodeInterval: 100
        )

        // 29.9s @10Hz = 299 样本 < 入队门槛 (28+2)*10=300，全部留到停止时的尾段路径
        let stream = AsyncStream<[Float]> { continuation in
            continuation.yield(Array(repeating: Float(0.1), count: 299))
            continuation.finish()
        }

        let result = try await engine.run(audioChunks: stream) { _ in }

        // 全程高能量无低能量边界 → makeChunks 回退在 target(28s=280 样本) 处切开
        XCTAssertEqual(finalRecognizer.receivedSamples.map(\.count), [280, 19])
        XCTAssertTrue(
            finalRecognizer.receivedSamples.allSatisfy { $0.count <= 300 },
            "任何最终稿解码块不得超过 (28+2)s"
        )
        XCTAssertEqual(result.finalText, "尾段一\n尾段二")
    }

    func testEngineEmitsFinalizationProgress() async throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_engine_progress_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let finalRecognizer = MockSpeechRecognizer()
        finalRecognizer.queuedRecognizeResults = ["seg1", "seg2", "seg3"]

        let writer = try WAVSampleFileWriter(url: audioURL)
        let engine = RecordingTranscriptionEngine(
            finalRecognizer: finalRecognizer,
            writer: writer,
            sampleRate: 10,
            finalSegmentDuration: 0.2,
            finalBoundarySearchWindow: 0,
            previewDecodeInterval: 100
        )

        let stream = AsyncStream<[Float]> { continuation in
            continuation.yield([0.1, 0.2])
            continuation.yield([0.3, 0.4])
            continuation.yield([0.5])
            continuation.finish()
        }

        var progressEvents: [RecordingFinalizationProgress] = []
        let result = try await engine.run(audioChunks: stream) { _ in
        } finalizationProgress: { progress in
            progressEvents.append(progress)
        }

        XCTAssertEqual(result.finalText, "seg1\nseg2\nseg3")
        XCTAssertFalse(progressEvents.isEmpty)
        XCTAssertEqual(progressEvents.last?.total, 3)
        XCTAssertEqual(progressEvents.last?.completed, 3)
        XCTAssertEqual(progressEvents.last?.inputClosed, true)

        XCTAssertTrue(progressEvents.contains { $0.inputClosed }, "Expected at least one inputClosed event")

        var lastCompleted = -1
        var lastTotal = -1
        for event in progressEvents {
            XCTAssertGreaterThanOrEqual(event.completed, lastCompleted)
            XCTAssertGreaterThanOrEqual(event.total, lastTotal)
            XCTAssertLessThanOrEqual(event.completed, event.total)
            lastCompleted = event.completed
            lastTotal = event.total
        }
    }

    // MARK: - SenseVoice 伪流式预览

    func testEngineEmitsSenseVoicePreviewUpdatesDuringRecording() async throws {
        let audioURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_engine_preview_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: audioURL) }

        let finalRecognizer = MockSpeechRecognizer()
        finalRecognizer.recognizeResult = "プレビュー"

        let writer = try WAVSampleFileWriter(url: audioURL)
        // previewDecodeInterval 0.1s × sampleRate 10 → 每 1 个样本即可触发一次预览解码
        let engine = RecordingTranscriptionEngine(
            finalRecognizer: finalRecognizer,
            writer: writer,
            sampleRate: 10,
            finalSegmentDuration: 10,
            finalBoundarySearchWindow: 0,
            previewDecodeInterval: 0.1
        )

        var continuation: AsyncStream<[Float]>.Continuation!
        let stream = AsyncStream<[Float]> { continuation = $0 }

        var updates: [StreamingRecognitionUpdate] = []
        let runTask = Task { @MainActor in
            try await engine.run(audioChunks: stream) { update in
                updates.append(update)
            }
        }

        continuation.yield([0.1, 0.2])
        try await waitUntil("preview update arrives") {
            !updates.isEmpty
        }
        XCTAssertEqual(updates.last?.displayText, "プレビュー")

        continuation.finish()
        let result = try await runTask.value
        XCTAssertEqual(result.finalText, "プレビュー")
    }

    func testPreviewDecoderFinalTextReplacesStashAfterSegmentCut() async throws {
        let recognizer = MockSpeechRecognizer()
        recognizer.queuedRecognizeResults = ["预览一", "预览二"]
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        var updates: [StreamingRecognitionUpdate] = []
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { update in
            updates.append(update)
        }

        // 第 0 段录音中预览
        await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 1)
        try await waitUntil("first preview update") { !updates.isEmpty }
        XCTAssertEqual(updates.last?.displayText, "预览一")

        // 切段：预览文本转为占位，不消失
        await decoder.segmentCut(index: 0)

        // 第 0 段最终稿就绪：替换占位
        await decoder.segmentFinalized(index: 0, text: "最终一")
        try await waitUntil("finalized update") { updates.last?.committedText == "最终一" }
        XCTAssertEqual(updates.last?.displayText, "最终一")

        // 第 1 段继续预览：拼接在最终稿之后
        await decoder.decodeIfIdle(pending: [0.2], segmentIndex: 1, totalSampleCount: 2)
        try await waitUntil("second preview update") { updates.last?.partialText == "预览二" }
        XCTAssertEqual(updates.last?.displayText, "最终一\n预览二")

        let previewText = await decoder.stop()
        XCTAssertEqual(previewText, "最终一\n预览二")
    }

    func testPreviewDecoderSkipsStaleAndBusyTriggers() async throws {
        let recognizer = MockSpeechRecognizer()
        recognizer.recognizeResult = "文本"
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { _ in }

        await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 10)
        XCTAssertEqual(recognizer.recognizeCallCount, 1)

        // 乱序到达的旧触发被丢弃
        await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 5)
        XCTAssertEqual(recognizer.recognizeCallCount, 1)

        // busy 时新触发被跳过
        recognizer.recognizeDelay = 200_000_000
        let inFlight = Task {
            await decoder.decodeIfIdle(pending: [0.1, 0.2], segmentIndex: 0, totalSampleCount: 20)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        await decoder.decodeIfIdle(pending: [0.1, 0.2, 0.3], segmentIndex: 0, totalSampleCount: 30)
        await inFlight.value
        XCTAssertEqual(recognizer.recognizeCallCount, 2)
    }

    func testPreviewDecoderStopsEmittingAfterStop() async throws {
        let recognizer = MockSpeechRecognizer()
        recognizer.recognizeResult = "文本"
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { _ in }

        _ = await decoder.stop()
        await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 1)
        XCTAssertEqual(recognizer.recognizeCallCount, 0)
    }

    func testPreviewDecoderLateDecodeResultLandsInStash() async throws {
        let recognizer = MockSpeechRecognizer()
        recognizer.recognizeResult = "迟到的预览"
        recognizer.recognizeDelay = 100_000_000
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { _ in }

        // 解码进行中该段被切走：结果应转入占位而不是当前段
        let inFlight = Task {
            await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 1)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        await decoder.segmentCut(index: 0)
        await inFlight.value

        let previewText = await decoder.stop()
        XCTAssertEqual(previewText, "迟到的预览")
    }

    func testPreviewDecoderFreezesPiecesAndSlicesAudio() async throws {
        let recognizer = MockSpeechRecognizer()
        recognizer.queuedDetailedResults = [
            // 「界」(0.6)与「再」(1.8)之间 1.2s 停顿 → 冻结「你好世界」，
            // 切点 = max(0.6+0.25, 1.8-0.5) = 1.3s（13 样本 @10Hz）
            DetailedRecognition(
                text: "你好世界再见",
                tokens: ["你", "好", "世", "界", "再", "见"],
                timestamps: [0.0, 0.2, 0.4, 0.6, 1.8, 2.0]
            ),
            DetailedRecognition(text: "新内容", tokens: ["新", "内", "容"], timestamps: [0.0, 0.2, 0.4]),
        ]
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        var updates: [StreamingRecognitionUpdate] = []
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { update in
            updates.append(update)
        }

        await decoder.decodeIfIdle(pending: Array(repeating: 0.1, count: 40), segmentIndex: 0, totalSampleCount: 40)
        try await waitUntil("freeze update") { updates.last?.partialText == "你好世界\n再见" }
        XCTAssertEqual(recognizer.receivedSamples.last?.count, 40)

        // 第二次：只应解码冻结点之后的音频；冻结句文本保持不变
        await decoder.decodeIfIdle(pending: Array(repeating: 0.1, count: 50), segmentIndex: 0, totalSampleCount: 50)
        try await waitUntil("sliced update") { updates.last?.partialText == "你好世界\n新内容" }
        XCTAssertEqual(recognizer.receivedSamples.last?.count, 37, "冻结点(13 样本)之前的音频不应重解码")
    }

    func testPreviewDecoderSplitsPartialAtPauseBoundaries() async throws {
        let recognizer = MockSpeechRecognizer()
        // 「界」与「再」之间 1.2s 的 token 间隔 = 真实停顿 → partial 应插入换行
        recognizer.detailedResult = DetailedRecognition(
            text: "你好世界再见",
            tokens: ["你", "好", "世", "界", "再", "见"],
            timestamps: [0.0, 0.2, 0.4, 0.6, 1.8, 2.0]
        )
        let gate = SpeechRecognitionGate(recognizer: recognizer)
        var updates: [StreamingRecognitionUpdate] = []
        let decoder = RecordingPreviewDecoder(gate: gate, sampleRate: 10) { update in
            updates.append(update)
        }

        await decoder.decodeIfIdle(pending: [0.1], segmentIndex: 0, totalSampleCount: 1)
        try await waitUntil("pause-split preview update") { !updates.isEmpty }
        XCTAssertEqual(updates.last?.partialText, "你好世界\n再见")
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2,
        condition: @MainActor @escaping () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(timeout))
        while Date() < deadline {
            if condition() {
                return
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }
}

/// 只让 `.wav` 的 moveItem 失败（目录照常搬），用来验证 assets 目录回滚。
private final class WavMoveFailingFileManager: FileManager {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL.pathExtension == "wav" {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}
