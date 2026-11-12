import AppKit
import Combine
import XCTest
@testable import VowKy

/// 录音插图阶段 3：完成后把图片内嵌进 .md（两段写盘、引用式 data URI、失败/超预算改绝对路径并注记）。
@MainActor
final class RecordingTranscriptionViewModelImageEmbedTests: XCTestCase {
    private var tempDir: URL!
    private var appState: AppState!
    private var mockRecorder: MockAudioRecorder!
    private var mockFinalRecognizer: MockSpeechRecognizer!
    private var selfHealSuiteName: String!
    private var selfHealDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_vm_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        mockRecorder = MockAudioRecorder()
        mockFinalRecognizer = MockSpeechRecognizer()
        appState = AppState(
            speechRecognizer: MockSpeechRecognizer(),
            audioRecorder: mockRecorder,
            permissionChecker: MockPermissionChecker()
        )
        // 自愈缝一律指向测试专用 defaults：节流时间戳与自动开录标记绝不写进用户真实偏好
        selfHealSuiteName = TestHostSandbox.scratchSuiteName("recording.vm.selfheal.test.\(UUID().uuidString)")
        selfHealDefaults = UserDefaults(suiteName: selfHealSuiteName)!
        appState.selfHealDefaults = selfHealDefaults
        appState.selfHealRelaunch = { XCTFail("未注入的重启不应发生") }
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        selfHealDefaults.removePersistentDomain(forName: selfHealSuiteName)
        selfHealDefaults = nil
        selfHealSuiteName = nil
        appState = nil
        mockRecorder = nil
        mockFinalRecognizer = nil
        tempDir = nil
        super.tearDown()
    }

    // MARK: - 辅助

    /// 在独立临时目录写 1×1 PNG 源图（不放进 tempDir：输出目录的内容断言要精确）。
    private func makeSourceImages(_ names: [String]) throws -> [URL] {
        let sourceDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_recording_vm_src_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: sourceDir) }

        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        return try names.map { name in
            let url = sourceDir.appendingPathComponent(name)
            try png.write(to: url)
            return url
        }
    }

    /// 链接里的基名编码（时间戳名只含空格需要编码）
    private func encodedLinkBase(_ textURL: URL) -> String {
        textURL.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "%20")
    }

    /// embed / embedBatch 为 nil = 走 VM 默认（默认 provider 恒 false、默认整批编码器）。
    private func makeViewModel(
        embed: Bool? = nil,
        embedBatch: (([URL], [String], Int) -> RecordingImageEmbedder.BatchResult)? = nil
    ) -> RecordingTranscriptionViewModel {
        RecordingTranscriptionViewModel(
            appState: appState,
            audioRecorder: mockRecorder,
            finalRecognizer: mockFinalRecognizer,
            outputStore: RecordingTranscriptionOutputStore(outputDirectory: tempDir),
            // 注入固定值绕过真实 UserDefaults，测试绝不读写用户偏好
            diarizationEnabledProvider: { false },
            analyzerFinalPassFactory: { nil },
            analyzerAutoFinalPassProvider: { nil },
            embedImagesProvider: embed.map { flag in { flag } },
            imageEmbedBatch: embedBatch
        )
    }

    /// 门控整批编码器：卡在信号量上，放行后返回真实 embedBatch 结果。
    private func gatedEmbedBatch(_ gate: DispatchSemaphore) -> ([URL], [String], Int) -> RecordingImageEmbedder.BatchResult {
        addTeardownBlock { gate.signal() }   // 断言失败提前结束时也别让后台线程永远卡住
        return { urls, labels, base in
            gate.wait()
            return RecordingImageEmbedder.embedBatch(fileURLs: urls, labels: labels, baseTextBytes: base)
        }
    }

    /// start → 录音中插图 → 排空 → （可选：stop 前的钩子）→ stop → completed
    private func record(
        _ viewModel: RecordingTranscriptionViewModel,
        images sources: [URL],
        anchor: TimeInterval = 3,
        beforeStop: (() throws -> Void)? = nil
    ) async throws {
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        if !sources.isEmpty {
            viewModel.insertImages(urls: sources, anchorSeconds: anchor, displaySeconds: anchor)
            await viewModel.awaitPendingImageWork()
        }
        try beforeStop?()
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
    }

    /// 正文里某张图的链接目标："![alt](target)" → target
    private func linkTarget(after prefix: String, in markdown: String) -> String? {
        guard let start = markdown.range(of: prefix) else { return nil }
        guard let end = markdown[start.upperBound...].firstIndex(of: ")") else { return nil }
        return String(markdown[start.upperBound..<end])
    }

    // MARK: - 用例

    func testCompleteEmbedsImagesAsReferenceDataURIs() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿纯文本"
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel(embed: true)

        try await record(viewModel, images: sources)
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        let a = try Data(contentsOf: sources[0]).base64EncodedString()
        let b = try Data(contentsOf: sources[1]).base64EncodedString()
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertEqual(
            markdown,
            "终稿纯文本\n\n![00:03 a.png][img-01]\n\n![00:03 b.png][img-02]"
                + "\n\n[img-01]: data:image/png;base64,\(a)\n[img-02]: data:image/png;base64,\(b)"
        )
        XCTAssertFalse(markdown.contains(".assets/"), markdown)
        let base = encodedLinkBase(output.textURL).replacingOccurrences(of: "%20", with: " ")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("\(base).assets/img-01.png").path
        ), "原图保留在 .assets/")
        XCTAssertEqual(viewModel.transcriptText, "终稿纯文本")
        XCTAssertEqual(output.characterCount, "终稿纯文本".count)
        XCTAssertNil(viewModel.imageNote)
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testTextIsPersistedBeforeEmbeddingFinishes() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let gate = DispatchSemaphore(value: 0)
        let viewModel = makeViewModel(embed: true, embedBatch: gatedEmbedBatch(gate))

        try await record(viewModel, images: sources)

        // 第一段：.completed 瞬间相对链接版已落盘，内嵌仍在进行
        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "终稿\n\n![00:03 a.png](\(linkBase).assets/img-01.png)"
        )
        XCTAssertTrue(viewModel.isEmbeddingImages)

        // 第二段：放行后原子改写为引用式 data URI
        gate.signal()
        await viewModel.awaitImageEmbedding()
        let png = try Data(contentsOf: sources[0]).base64EncodedString()
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "终稿\n\n![00:03 a.png][img-01]\n\n[img-01]: data:image/png;base64,\(png)"
        )
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testEmbedDisabledKeepsRelativeLinks() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel(embed: false)
        var embeddingStates: [Bool] = []
        let cancellable = viewModel.$isEmbeddingImages.sink { embeddingStates.append($0) }
        defer { cancellable.cancel() }

        try await record(viewModel, images: sources)
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertEqual(markdown, "终稿\n\n![00:03 a.png](\(encodedLinkBase(output.textURL)).assets/img-01.png)")
        XCTAssertFalse(markdown.contains("data:"))
        XCTAssertFalse(embeddingStates.contains(true), "\(embeddingStates)")
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testUnembeddableImageBecomesAbsoluteLinkWithNote() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel(embed: true)

        try await record(viewModel, images: sources, beforeStop: {
            // 第 2 张在 .assets 里被替换成 3 字节垃圾 → 编码失败
            let base = try XCTUnwrap(viewModel.preparedBaseName)
            let broken = self.tempDir.appendingPathComponent("\(base).assets/img-02.png")
            XCTAssertTrue(FileManager.default.fileExists(atPath: broken.path))
            try Data([0x01, 0x02, 0x03]).write(to: broken)
        })
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertTrue(markdown.contains("![00:03 a.png][img-01]"), markdown)
        XCTAssertTrue(markdown.contains("\n[img-01]: data:image/png;base64,"), markdown)
        XCTAssertFalse(markdown.contains("[img-02]"), markdown)
        let target = try XCTUnwrap(linkTarget(after: "![00:03 b.png](", in: markdown), markdown)
        XCTAssertTrue(target.hasPrefix("/"), target)
        XCTAssertTrue(target.hasSuffix(".assets/img-02.png"), target)
        XCTAssertNotNil(viewModel.imageNote)
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testOverBudgetImagesBecomeAbsoluteLinks() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel(embed: true, embedBatch: { _, _, _ in
            RecordingImageEmbedder.BatchResult(
                dataURIs: [0: "data:image/png;base64,QUJD"], maxPixelUsed: 640, overBudget: [1], failed: []
            )
        })

        try await record(viewModel, images: sources)
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertTrue(markdown.hasPrefix("终稿\n\n![00:03 a.png][img-01]\n\n![00:03 b.png](/"), markdown)
        XCTAssertTrue(markdown.hasSuffix(".assets/img-02.png)\n\n[img-01]: data:image/png;base64,QUJD"), markdown)
        let note = try XCTUnwrap(viewModel.imageNote)
        XCTAssertTrue(note.contains("1"), note)
    }

    func testRenameWithEmbeddedImagesMovesAssetsAndKeepsDataURIs() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel(embed: true)

        try await record(viewModel, images: sources, anchor: 1, beforeStop: {
            viewModel.fileNameDraft = "会议"
        })
        await viewModel.awaitImageEmbedding()

        let contents = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        XCTAssertEqual(contents, ["会议.md", "会议.wav", "会议.assets"], "\(contents)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("会议.assets/img-01.png").path
        ))
        let markdown = try String(contentsOf: tempDir.appendingPathComponent("会议.md"))
        XCTAssertTrue(markdown.contains("![00:01 a.png][img-01]"), markdown)
        XCTAssertTrue(markdown.contains("[img-01]: data:"), markdown)
        XCTAssertNil(viewModel.imageNote)
    }

    func testMovedMarkdownIsNotRecreated() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let gate = DispatchSemaphore(value: 0)
        let viewModel = makeViewModel(embed: true, embedBatch: gatedEmbedBatch(gate))

        try await record(viewModel, images: sources)

        // 用户在内嵌途中把 .md 挪走
        let output = try XCTUnwrap(viewModel.output)
        let elsewhere = tempDir.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let moved = elsewhere.appendingPathComponent("moved.md")
        try FileManager.default.moveItem(at: output.textURL, to: moved)

        gate.signal()
        await viewModel.awaitImageEmbedding()

        XCTAssertFalse(FileManager.default.fileExists(atPath: output.textURL.path), "挪走的 .md 不该被重建")
        XCTAssertEqual(
            try String(contentsOf: moved),
            "终稿\n\n![00:03 a.png](\(encodedLinkBase(output.textURL)).assets/img-01.png)"
        )
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testExternalEditIsNotOverwrittenByEmbedding() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let gate = DispatchSemaphore(value: 0)
        let viewModel = makeViewModel(embed: true, embedBatch: gatedEmbedBatch(gate))

        try await record(viewModel, images: sources)

        // 内嵌途中用户打开 .md 改了正文并保存
        let output = try XCTUnwrap(viewModel.output)
        try "用户改过的正文".write(to: output.textURL, atomically: true, encoding: .utf8)

        gate.signal()
        await viewModel.awaitImageEmbedding()

        let text = try String(contentsOf: output.textURL)
        XCTAssertEqual(text, "用户改过的正文", "用户修改不该被内嵌改写覆盖")
        XCTAssertFalse(text.contains("[img-01]:"), text)
        XCTAssertFalse(viewModel.isEmbeddingImages)
    }

    func testEmbeddingStillRewritesAfterViewModelIsReleased() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let gate = DispatchSemaphore(value: 0)
        var viewModel: RecordingTranscriptionViewModel? = makeViewModel(embed: true, embedBatch: gatedEmbedBatch(gate))

        try await record(try XCTUnwrap(viewModel), images: sources)
        let textURL = try XCTUnwrap(viewModel?.output?.textURL)

        // 用户关窗口：窗口控制器把 VM 置 nil → VM 释放
        weak var releasedViewModel = viewModel
        viewModel = nil
        XCTAssertNil(releasedViewModel, "VM 应已释放")

        gate.signal()
        let marker = "[img-01]: data:image/png;base64,"
        let deadline = Date().addingTimeInterval(3)
        var text = ""
        while Date() < deadline {
            text = (try? String(contentsOf: textURL)) ?? ""
            if text.contains(marker) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(text.contains(marker), "VM 释放后内嵌改写仍须完成：\(text)")
        XCTAssertTrue(text.contains("![00:03 a.png][img-01]"), text)
    }

    func testZeroImagesUnchangedWithEmbedOn() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿纯文本"
        var batchCalls = 0
        let viewModel = makeViewModel(embed: true, embedBatch: { urls, labels, base in
            batchCalls += 1
            return RecordingImageEmbedder.embedBatch(fileURLs: urls, labels: labels, baseTextBytes: base)
        })

        try await record(viewModel, images: [])
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try Data(contentsOf: output.textURL), Data("终稿纯文本".utf8))
        XCTAssertEqual(batchCalls, 0)
        XCTAssertFalse(viewModel.isEmbeddingImages)
        XCTAssertNil(viewModel.imageNote)
    }

    func testDefaultProviderIsOff() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel()

        try await record(viewModel, images: sources)
        await viewModel.awaitImageEmbedding()

        let output = try XCTUnwrap(viewModel.output)
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertEqual(markdown, "终稿\n\n![00:03 a.png](\(encodedLinkBase(output.textURL)).assets/img-01.png)")
        XCTAssertFalse(markdown.contains("data:"))
        XCTAssertFalse(viewModel.isEmbeddingImages)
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
