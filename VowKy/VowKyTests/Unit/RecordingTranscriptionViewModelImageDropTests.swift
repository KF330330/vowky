import AppKit
import XCTest
@testable import VowKy

/// 录音插图阶段 4：拖放图片入口 handleImageDrop（同步分拣 + 当场入链；松手后立刻完成仍含图）。
@MainActor
final class RecordingTranscriptionViewModelImageDropTests: XCTestCase {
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

    /// 与某张源图同目录写一个非图片文件（拖放时混进来的 .txt）。
    private func makeTextFile(_ name: String, besides source: URL) throws -> URL {
        let url = source.deletingLastPathComponent().appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    /// 链接里的基名编码（时间戳名只含空格需要编码）
    private func encodedLinkBase(_ textURL: URL) -> String {
        textURL.deletingPathExtension().lastPathComponent.replacingOccurrences(of: " ", with: "%20")
    }

    /// 默认内嵌 provider 恒 false → 完成后 .md 保持相对链接。
    private func makeViewModel() -> RecordingTranscriptionViewModel {
        RecordingTranscriptionViewModel(
            appState: appState,
            audioRecorder: mockRecorder,
            finalRecognizer: mockFinalRecognizer,
            outputStore: RecordingTranscriptionOutputStore(outputDirectory: tempDir),
            // 注入固定值绕过真实 UserDefaults，测试绝不读写用户偏好
            diarizationEnabledProvider: { false },
            analyzerFinalPassFactory: { nil },
            analyzerAutoFinalPassProvider: { nil }
        )
    }

    /// start → 等到录音中
    private func startRecording(_ viewModel: RecordingTranscriptionViewModel) async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
    }

    /// 录音中当前会话的 .assets 目录（由 prepare 出来的默认基名派生）
    private func activeAssetsDirectory(_ viewModel: RecordingTranscriptionViewModel) throws -> URL {
        let base = try XCTUnwrap(viewModel.preparedBaseName)
        return tempDir.appendingPathComponent("\(base).assets", isDirectory: true)
    }

    // MARK: - 用例

    func testHandleImageDropFiltersUnsupportedAndInsertsSupported() async throws {
        let sources = try makeSourceImages(["a.png", "b.jpg"])
        let note = try makeTextFile("note.txt", besides: sources[0])
        let viewModel = makeViewModel()
        try await startRecording(viewModel)

        XCTAssertTrue(viewModel.handleImageDrop(urls: [sources[0], note, sources[1]]))
        await viewModel.awaitPendingImageWork()

        let assets = try activeAssetsDirectory(viewModel)
        XCTAssertEqual(viewModel.insertedImages.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-01.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-02.jpg").path))
        XCTAssertEqual(viewModel.insertedImages.map(\.originalName), ["a.png", "b.jpg"])
        XCTAssertEqual(viewModel.imageNote, L("recording.note.imageDropUnsupported", 1))

        viewModel.cancel()
    }

    func testHandleImageDropAllUnsupportedOnlyNotes() async throws {
        let sources = try makeSourceImages(["a.png"])
        let note = try makeTextFile("note.txt", besides: sources[0])
        let viewModel = makeViewModel()
        try await startRecording(viewModel)

        XCTAssertTrue(viewModel.handleImageDrop(urls: [note]))
        await viewModel.awaitPendingImageWork()

        let assets = try activeAssetsDirectory(viewModel)
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertEqual(viewModel.pendingImageInsertions, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.path), "全部不支持不该建目录")
        XCTAssertNotNil(viewModel.imageNote)

        viewModel.cancel()
    }

    func testHandleImageDropRejectsWhenIdle() throws {
        let sources = try makeSourceImages(["a.png"])
        let note = try makeTextFile("note.txt", besides: sources[0])
        let viewModel = makeViewModel()

        XCTAssertFalse(viewModel.handleImageDrop(urls: [sources[0], note]))
        XCTAssertNil(viewModel.imageNote)
        XCTAssertTrue(viewModel.insertedImages.isEmpty)

        viewModel.cancel()
    }

    func testHandleImageDropRejectsEmptyURLs() async throws {
        let viewModel = makeViewModel()
        try await startRecording(viewModel)

        XCTAssertFalse(viewModel.handleImageDrop(urls: []))
        await viewModel.awaitPendingImageWork()
        XCTAssertTrue(viewModel.insertedImages.isEmpty)

        viewModel.cancel()
    }

    /// 时序验收：松手（返回 true）后零 await 立刻 stop → 终稿含图且图片逐字节可读。
    func testHandleImageDropThenImmediateStopIncludesImage() async throws {
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel()
        try await startRecording(viewModel)

        XCTAssertTrue(viewModel.handleImageDrop(urls: [sources[0]]))
        viewModel.stop()
        try await waitUntil("recording transcription completes", timeout: 5) { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        let markdown = try String(contentsOf: output.textURL)
        XCTAssertTrue(markdown.hasPrefix("终稿\n\n!["), markdown)
        XCTAssertTrue(
            markdown.hasSuffix(" a.png](\(encodedLinkBase(output.textURL)).assets/img-01.png)"),
            markdown
        )
        let copied = RecordingImageAssetStore.assetsDirectoryURL(for: output.textURL)
            .appendingPathComponent("img-01.png")
        XCTAssertEqual(try Data(contentsOf: copied), try Data(contentsOf: sources[0]))
        XCTAssertNil(viewModel.imageNote)
    }

    func testHandleImageDropThenCancelLeavesNothing() async throws {
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel()
        try await startRecording(viewModel)
        let assets = try activeAssetsDirectory(viewModel)

        XCTAssertTrue(viewModel.handleImageDrop(urls: [sources[0]]))
        viewModel.cancel()
        await viewModel.awaitPendingImageWork()

        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.path), "取消后 .assets 目录不该残留")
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
