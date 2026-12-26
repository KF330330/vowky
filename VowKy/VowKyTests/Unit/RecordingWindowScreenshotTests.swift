import AppKit
import SwiftUI
import XCTest
@testable import VowKy

/// 录音窗口装不装得下：插了图、三条黄条都亮的时候，底下「取消、暂停、完成」那排按钮不能被挤出去。
/// 设了 VOWKY_SCREENSHOT_DIR（tools/ui-shots.sh）时顺便把最挤的样子拍下来。
@MainActor
final class RecordingWindowScreenshotTests: XCTestCase {
    /// 屏幕调成「更大文字」的小笔记本，去掉菜单栏、程序坞和标题栏大约剩这么高
    private static let smallScreenHeight: CGFloat = 560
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

    private func startRecording() async throws -> RecordingTranscriptionViewModel {
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        let viewModel = RecordingTranscriptionViewModel(
            appState: appState,
            audioRecorder: mockRecorder,
            finalRecognizer: mockFinalRecognizer,
            outputStore: RecordingTranscriptionOutputStore(outputDirectory: tempDir),
            diarizationEnabledProvider: { false },
            analyzerFinalPassFactory: { nil },
            analyzerAutoFinalPassProvider: { nil }
        )
        viewModel.start()
        try await waitUntil { viewModel.state == .recording }
        return viewModel
    }

    /// 真窗口上量：内容变过以后，最小尺寸还得是我们定的那个，不能被 SwiftUI 按内容改小（改小了能把底下那排按钮拉没）。
    func testWindow_keepsItsMinimumSize() async throws {
        let viewModel = try await startRecording()
        let window = RecordingTranscriptionWindowController.makeWindow(
            rootView: RecordingTranscriptionView(viewModel: viewModel).environmentObject(LocalizationManager.shared))
        window.isReleasedWhenClosed = false
        let expected = window.contentMinSize
        XCTAssertEqual(expected.width, RecordingTranscriptionView.minContentSize.width)
        window.orderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        viewModel.insertImages(urls: try makeSourceImages(["a.png"]), anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        XCTAssertEqual(window.contentMinSize, expected)
        viewModel.cancel()
    }

    func testCrowdedWindow_fitsMinimumSize() async throws {
        let viewModel = try await startRecording()
        try check(viewModel, name: "recording_1_plain")

        XCTAssertTrue(viewModel.handleImageDrop(urls: [tempDir.appendingPathComponent("IMG_0001.heic")]))
        XCTAssertNotNil(viewModel.imageNote)
        try check(viewModel, name: "recording_3_image_skipped")

        viewModel.insertImages(urls: try makeSourceImages(["a.png", "b.png"]), anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        mockRecorder.onSystemAudioSilenceChange?(true)
        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil { viewModel.systemAudioSilenceWarning && viewModel.micZeroWarning != nil }
        XCTAssertEqual(viewModel.insertedImages.count, 2)
        try check(viewModel, name: "recording_2_crowded")
        viewModel.cancel()
    }

    func testSmallScreen_windowStaysOnScreen() {
        let small = RecordingTranscriptionView.contentSizes(availableHeight: Self.smallScreenHeight)
        XCTAssertEqual(small.initial.height, Self.smallScreenHeight)
        XCTAssertEqual(small.min.height, Self.smallScreenHeight)
        let big = RecordingTranscriptionView.contentSizes(availableHeight: 1_000)
        XCTAssertEqual(big.initial, RecordingTranscriptionView.defaultContentSize)
        XCTAssertEqual(big.min, RecordingTranscriptionView.minContentSize)
    }

    /// 内容真正要的高度不能超过窗口最小内容高。英文黄条比中文多折一行（实测多 25），这里按当前语言量，留 30 的余地。
    private func check(_ viewModel: RecordingTranscriptionViewModel, name: String) throws {
        let controller = NSHostingController(rootView: RecordingTranscriptionView(viewModel: viewModel)
            .environmentObject(LocalizationManager.shared))
        let uncut = NSHostingController(rootView: RecordingTranscriptionView(viewModel: viewModel, cutsCardWhenShort: false)
            .environmentObject(LocalizationManager.shared))
        for width in [RecordingTranscriptionView.minContentSize.width, RecordingTranscriptionView.defaultContentSize.width] {
            let needed = uncut.sizeThatFits(in: CGSize(width: width, height: 10)).height
            XCTAssertLessThanOrEqual(needed, RecordingTranscriptionView.minContentSize.height - 30, "\(name) 宽 \(width) 要 \(needed)")
            // 小屏幕上窗口只有这么高：整个内容（含底下那排按钮）不能超出去，只能是卡片底部被收掉
            let short = controller.sizeThatFits(in: CGSize(width: width, height: Self.smallScreenHeight))
            XCTAssertLessThanOrEqual(short.height, Self.smallScreenHeight, "\(name) 宽 \(width) 小屏幕上高 \(short.height)")
        }
        guard let dir = ProcessInfo.processInfo.environment["VOWKY_SCREENSHOT_DIR"], !dir.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let small = NSSize(width: RecordingTranscriptionView.minContentSize.width, height: Self.smallScreenHeight)
        for (suffix, size) in [("", RecordingTranscriptionView.defaultContentSize), ("_min", RecordingTranscriptionView.minContentSize), ("_small", small)] {
            controller.sizingOptions = []
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.setContentSize(size)
            window.orderFront(nil)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            let view = try XCTUnwrap(window.contentView)
            view.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)\(suffix).png"))
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(5))
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition())
    }
}
