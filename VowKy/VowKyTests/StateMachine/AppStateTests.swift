import Combine
import XCTest
@testable import VowKy

// Mock classes are in Mocks/TestMocks.swift

// MARK: - AppState Tests (Toggle Mode)

@MainActor
final class AppStateTests: XCTestCase {

    var mockRecognizer: MockSpeechRecognizer!
    var mockRecorder: MockAudioRecorder!
    var mockPermission: MockPermissionChecker!
    var appState: AppState!

    @MainActor
    override func setUp() {
        super.setUp()
        mockRecognizer = MockSpeechRecognizer()
        mockRecorder = MockAudioRecorder()
        mockPermission = MockPermissionChecker()
        appState = AppState(
            speechRecognizer: mockRecognizer,
            audioRecorder: mockRecorder,
            permissionChecker: mockPermission
        )
    }

    @MainActor
    override func tearDown() {
        appState = nil
        mockRecognizer = nil
        mockRecorder = nil
        mockPermission = nil
        super.tearDown()
    }

    // MARK: - #26: 初始状态 = idle

    func test01_initialStateIsIdle() {
        XCTAssertEqual(appState.state, .idle)
        XCTAssertNil(appState.errorMessage)
        XCTAssertNil(appState.lastResult)
    }

    // MARK: - #27: idle → recording (toggle once)

    func test02_idleToRecording() {
        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .recording)
        XCTAssertEqual(mockRecorder.startCallCount, 1)
    }

    // MARK: - #28: recording → recognizing (toggle twice)

    func test03_recordingToRecognizing() {
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)
        XCTAssertEqual(mockRecorder.stopCallCount, 1)
    }

    // MARK: - 一口气说超过 30 秒

    /// 标准引擎一次吃超过 30 秒会丢字：切成 30 秒以内的几段给它，一个样本不漏，拼回一句。
    func testLongDictation_isRecognizedInChunks() async throws {
        mockRecorder.samplesResult = (0..<(70 * 16_000)).map { Float(($0 % 100) + 1) / 1000 }
        mockRecognizer.queuedRecognizeResults = ["第一段。", "second part", "third 3"]
        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await waitForIdle()

        XCTAssertEqual(mockRecognizer.receivedSamples.count, 3)
        XCTAssertTrue(mockRecognizer.receivedSamples.allSatisfy { $0.count <= 30 * 16_000 }, "\(mockRecognizer.receivedSamples.map(\.count))")
        XCTAssertEqual(mockRecognizer.receivedSamples.flatMap { $0 }, mockRecorder.samplesResult, "一个样本都不能少、不能重")
        XCTAssertEqual(appState.lastResult, "第一段。second part third 3")
    }

    /// 切完只剩一丁点尾巴：并进前一块，不单独拿去认（太短的声音会认出凭空的字）。
    func testLongDictation_tinyTailJoinsPreviousChunk() async throws {
        var samples = [Float](repeating: 0.1, count: 54 * 16_000 + 4_800)
        for second in [27, 54] { for i in (second * 16_000)..<(second * 16_000 + 4_800) { samples[i] = 0.001 } }   // 只有这两处安静
        mockRecorder.samplesResult = samples
        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await waitForIdle()
        XCTAssertEqual(mockRecognizer.receivedSamples.map(\.count), [27 * 16_000, 27 * 16_000 + 4_800])
    }

    /// 环境一直有声音、没有真正安静的地方：也要切在 25～29 秒里最安静的那处，别硬切在第 27 秒的字中间。
    func testLongDictation_noisyRoom_cutsAtQuietestSpot() async throws {
        var samples = [Float](repeating: 0.1, count: 40 * 16_000)
        for i in (26 * 16_000)..<(26 * 16_000 + 4_800) { samples[i] = 0.02 }
        mockRecorder.samplesResult = samples
        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await waitForIdle()
        let first = try XCTUnwrap(mockRecognizer.receivedSamples.first?.count)
        XCTAssertEqual(Double(first) / 16_000, 26, accuracy: 0.4)
        XCTAssertEqual(mockRecognizer.receivedSamples.flatMap { $0 }, samples)
    }

    func testThirtySecondDictation_isNotSplit() async throws {
        mockRecorder.samplesResult = Array(repeating: 0.1, count: 30 * 16_000)
        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await waitForIdle()
        XCTAssertEqual(mockRecognizer.receivedSamples.map(\.count), [30 * 16_000])
    }

    /// 切到一半识别进程坏了：不交半截，当成整段没认成（录音照原来的办法留下来）。
    func testLongDictation_helperDiesMidway_deliversNothing() async throws {
        mockRecorder.samplesResult = Array(repeating: 0.1, count: 70 * 16_000)
        var calls = 0
        mockRecognizer.recognizeResultProvider = { [unowned self] _ in
            calls += 1
            guard calls > 1 else { return "第一段。" }
            self.mockRecognizer.isReady = false
            return nil
        }
        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await waitForIdle()
        XCTAssertNil(appState.lastResult)
        XCTAssertEqual(calls, 3, "第二段失败后照原来的办法重试一次，之后不再往下喂")
    }

    private func waitForIdle() async throws {
        let deadline = Date().addingTimeInterval(UnattendedRun.patience(5))
        while appState.state != .idle, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(appState.state, .idle)
    }

    // MARK: - #29: recognizing 中 toggle → 忽略

    func test04_toggleDuringRecognizingIsIgnored() {
        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)

        appState.handleHotkeyToggle() // should be ignored
        XCTAssertEqual(appState.state, .recognizing)
        XCTAssertEqual(mockRecorder.startCallCount, 1)
        XCTAssertEqual(mockRecorder.stopCallCount, 1)
    }

    // MARK: - #30: 快速连按 toggle → 状态不混乱

    func test05_rapidTogglesDoNotCorruptState() {
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)

        // While recognizing, additional toggles should be ignored
        appState.handleHotkeyToggle()
        XCTAssertEqual(appState.state, .recognizing)

        appState.handleHotkeyToggle()
        XCTAssertEqual(appState.state, .recognizing)

        // Only 1 start and 1 stop should have been called
        XCTAssertEqual(mockRecorder.startCallCount, 1)
        XCTAssertEqual(mockRecorder.stopCallCount, 1)
    }

    // MARK: - #33: 识别返回 nil → 不粘贴，回 idle

    func test06_recognizeReturnsNilGoesBackToIdle() async throws {
        mockRecognizer.recognizeResult = nil

        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)

        // Wait for async recognition to complete
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        XCTAssertEqual(appState.state, .idle)
        XCTAssertNil(appState.lastResult)
    }

    // MARK: - #34: 识别返回空字符串 → 不粘贴，回 idle

    func test07_recognizeReturnsEmptyStringGoesBackToIdle() async throws {
        mockRecognizer.recognizeResult = ""

        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)

        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        XCTAssertEqual(appState.state, .idle)
        XCTAssertNil(appState.lastResult)
    }

    // MARK: - #35: 录音启动失败 → 回 idle + 显示错误

    func test08_recordingStartFailureGoesBackToIdleWithError() {
        mockRecorder.shouldThrowOnStart = true

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertNotNil(appState.errorMessage)
    }

    // MARK: - #36: 识别异常 → 回 idle

    func test09_recognitionFailureGoesBackToIdle() async throws {
        // Simulate recognition returning nil (as if an error occurred)
        mockRecognizer.recognizeResult = nil

        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing

        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        XCTAssertEqual(appState.state, .idle)
    }

    // MARK: - #37: 连续错误后仍可用

    func test10_usableAfterConsecutiveErrors() async throws {
        // First attempt: recording fails
        mockRecorder.shouldThrowOnStart = true
        appState.handleHotkeyToggle()
        XCTAssertEqual(appState.state, .idle)
        XCTAssertNotNil(appState.errorMessage)

        // Second attempt: recording fails again
        appState.handleHotkeyToggle()
        XCTAssertEqual(appState.state, .idle)

        // Third attempt: recording succeeds, recognition returns nil
        mockRecorder.shouldThrowOnStart = false
        mockRecognizer.recognizeResult = nil
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        appState.handleHotkeyToggle() // recording → recognizing
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms
        XCTAssertEqual(appState.state, .idle)

        // Fourth attempt: full success
        mockRecognizer.recognizeResult = "成功"
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        appState.handleHotkeyToggle() // recording → recognizing
        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.lastResult, "成功")
    }

    // MARK: - #83: 模型加载中按快捷键 → 显示"语音模型加载中..."

    func test11_hotkeyDuringModelLoadingShowsMessage() {
        mockRecognizer.isReady = false
        appState.state = .loading

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .loading) // state unchanged
        XCTAssertEqual(appState.errorMessage, L("appState.error.modelLoading"))
        XCTAssertEqual(mockRecorder.startCallCount, 0) // no recording started
    }

    // MARK: - #84: outputting 中按快捷键 → 忽略

    func test12_hotkeyDuringOutputtingIsIgnored() {
        appState.state = .outputting

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .outputting) // state unchanged
        XCTAssertEqual(mockRecorder.startCallCount, 0)
    }

    // MARK: - #82: 麦克风被占用 → 回 idle + 错误提示

    func test13_microphoneBusyGoesBackToIdleWithError() {
        mockRecorder.shouldThrowOnStart = true
        mockRecorder.startError = NSError(
            domain: "MockAudioRecorder",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "麦克风被其他应用占用"]
        )

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertNotNil(appState.errorMessage)
    }

    // MARK: - #91: 辅助功能权限被拒 → 显示引导 UI、不崩溃、不录音

    func test14_accessibilityDeniedShowsGuidanceAndDoesNotRecord() {
        mockPermission.accessibilityGranted = false

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .idle) // stays idle
        XCTAssertNotNil(appState.errorMessage) // shows guidance
        XCTAssertEqual(mockRecorder.startCallCount, 0) // no recording started
    }

    // MARK: - Full cycle: idle → recording → recognizing → idle

    func test15_fullCycleReturnsToIdle() async throws {
        mockRecognizer.recognizeResult = "你好世界"

        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        appState.handleHotkeyToggle() // recording → recognizing
        XCTAssertEqual(appState.state, .recognizing)

        try await Task.sleep(nanoseconds: 100_000_000) // 100ms

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.lastResult, "你好世界")
    }

    // MARK: - Two consecutive full cycles

    func test16_twoConsecutiveFullCycles() async throws {
        // First cycle
        mockRecognizer.recognizeResult = "第一次"
        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.lastResult, "第一次")

        // Second cycle
        mockRecognizer.recognizeResult = "第二次"
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)
        appState.handleHotkeyToggle() // recording → recognizing
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.lastResult, "第二次")

        XCTAssertEqual(mockRecorder.startCallCount, 2)
        XCTAssertEqual(mockRecorder.stopCallCount, 2)
    }

    // MARK: - File transcription no longer blocks hotkey recognition (shared-engine concurrency)

    func test17_fileTranscriptionInProgressAllowsHotkeyRecording() {
        XCTAssertNil(appState.beginFileTranscription())
        XCTAssertTrue(appState.isFileTranscriptionInProgress)

        appState.handleHotkeyToggle()

        // 文件转录进行中，语音输入照常开始录音（共用引擎，靠礼让闸协调），文件转录标志保持不变。
        XCTAssertEqual(appState.state, .recording)
        XCTAssertEqual(mockRecorder.startCallCount, 1)
        XCTAssertTrue(appState.isFileTranscriptionInProgress)
    }

    func test18_recordingTranscriptionInProgressBlocksHotkeyAndFileTranscription() {
        XCTAssertNil(appState.beginRecordingTranscription())

        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.errorMessage, L("appState.error.recordingBusy"))
        XCTAssertEqual(mockRecorder.startCallCount, 0)
        XCTAssertEqual(appState.beginFileTranscription(), L("appState.error.recordingBusy"))

        appState.endRecordingTranscription()
        appState.handleHotkeyToggle()

        XCTAssertEqual(appState.state, .recording)
        XCTAssertEqual(mockRecorder.startCallCount, 1)
    }

    // MARK: - Voice-input yield gate (file transcription cooperatively yields the shared engine)

    func test19_gateReturnsImmediatelyWhenIdle() async {
        XCTAssertEqual(appState.state, .idle)
        // 不应挂起：idle 时立即返回
        await appState.waitWhileVoiceInputActive()
    }

    func test20_gateSuspendsDuringRecordingThenResumesOnIdle() async {
        appState.handleHotkeyToggle() // idle → recording
        XCTAssertEqual(appState.state, .recording)

        let resumed = expectation(description: "gate resumed after returning to idle")
        let task = Task { @MainActor in
            await appState.waitWhileVoiceInputActive()
            resumed.fulfill()
        }
        // 让闸内任务跑到挂起点（append continuation）
        for _ in 0..<5 { await Task.yield() }

        appState.cancelRecording() // recording → idle，didSet 放行等待者
        await fulfillment(of: [resumed], timeout: 2)
        _ = await task.value
    }

    func test21_gateCancellationResumesWaiterWithoutHang() async {
        appState.handleHotkeyToggle() // idle → recording

        let done = expectation(description: "gate returned after task cancel")
        let task = Task { @MainActor in
            await appState.waitWhileVoiceInputActive()
            done.fulfill()
        }
        for _ in 0..<5 { await Task.yield() }

        task.cancel() // 挂起中取消应立即唤醒，避免永久挂起
        await fulfillment(of: [done], timeout: 2)
    }

    func test22_gateResumesMultipleWaiters() async {
        appState.handleHotkeyToggle() // idle → recording

        let a = expectation(description: "waiter A resumed")
        let b = expectation(description: "waiter B resumed")
        let t1 = Task { @MainActor in await appState.waitWhileVoiceInputActive(); a.fulfill() }
        let t2 = Task { @MainActor in await appState.waitWhileVoiceInputActive(); b.fulfill() }
        for _ in 0..<5 { await Task.yield() }

        appState.cancelRecording() // → idle：两个等待者都应被放行
        await fulfillment(of: [a, b], timeout: 2)
        _ = await t1.value
        _ = await t2.value
    }

    // MARK: - 基础设施失败判别（nil + isReady=false）：重试 + 保全音频，绝不删备份

    private func makeAppStateWithBackup() -> MockAudioBackupService {
        let mockBackup = MockAudioBackupService()
        appState = AppState(
            speechRecognizer: mockRecognizer,
            audioRecorder: mockRecorder,
            permissionChecker: mockPermission,
            backupService: mockBackup
        )
        return mockBackup
    }

    func test23_infraFailureRetriesOncePreservesBackup() async throws {
        let mockBackup = makeAppStateWithBackup()
        mockRecognizer.recognizeResult = nil
        mockRecognizer.isReady = false // transport 失败路径会同步清 readyState

        appState.handleHotkeyToggle() // idle → recording
        appState.handleHotkeyToggle() // recording → recognizing
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 2, "infra 失败应自动重试一次")
        XCTAssertEqual(mockBackup.preserveBackupCallCount, 1, "音频应被保全")
        XCTAssertEqual(mockBackup.deleteBackupCallCount, 0, "infra 失败绝不删备份")
        XCTAssertEqual(mockBackup.lastPreserveBaseName, L("appState.backup.unrecognizedFilename"))
        XCTAssertEqual(appState.errorMessage, L("appState.error.recognitionFailedAudioSaved"))
    }

    func test24_nilResultWithReadyHelperKeepsLegacyBehavior() async throws {
        let mockBackup = makeAppStateWithBackup()
        mockRecognizer.recognizeResult = nil
        // isReady 保持 true：真没识别到内容

        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 1, "非 infra 失败不重试")
        XCTAssertEqual(mockBackup.deleteBackupCallCount, 1)
        XCTAssertEqual(mockBackup.preserveBackupCallCount, 0)
        XCTAssertNil(appState.errorMessage)
    }

    func test25_infraFailureRetrySucceedsInsertsText() async throws {
        let mockBackup = makeAppStateWithBackup()
        mockRecognizer.queuedRecognizeResults = [nil, "重试成功"]
        mockRecognizer.isReady = false

        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 2)
        XCTAssertEqual(appState.lastResult, "重试成功")
        XCTAssertEqual(mockBackup.preserveBackupCallCount, 0)
        XCTAssertEqual(mockBackup.finalizeAndDeleteCallCount, 1, "成功路径正常清理备份")
    }

    func test26_infraFailurePreserveFailsKeepsBackupInPlace() async throws {
        let mockBackup = makeAppStateWithBackup()
        mockBackup.preserveBackupResult = nil // 模拟目录不可写等
        mockRecognizer.recognizeResult = nil
        mockRecognizer.isReady = false

        appState.handleHotkeyToggle()
        appState.handleHotkeyToggle()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(mockBackup.preserveBackupCallCount, 1)
        XCTAssertEqual(mockBackup.deleteBackupCallCount, 0, "preserve 失败也不删备份，留给下次启动恢复")
        XCTAssertEqual(appState.errorMessage, L("appState.error.recognitionFailed"))
    }

    // MARK: - 出字没成时浮窗重新亮出（只有设置过远端主机的电脑会走到）

    /// 本机出字成功、或别的提示：浮窗按原来的规矩走，不因出字重新亮出。
    func test27_outputFailure_onlyForFailedOutput() {
        XCTAssertFalse(appState.isShowingOutputFailure)
        appState.reportOutputFailure(.done)
        XCTAssertFalse(appState.isShowingOutputFailure)
        XCTAssertNil(appState.errorMessage)
        appState.reportOutputFailure(nil)
        XCTAssertFalse(appState.isShowingOutputFailure)
        appState.errorMessage = L("appState.error.recognitionFailed")
        XCTAssertFalse(appState.isShowingOutputFailure)
        appState.reportOutputFailure(.failed(message: nil))
        XCTAssertFalse(appState.isShowingOutputFailure)
        XCTAssertEqual(appState.errorMessage, L("appState.error.recognitionFailed"))
    }

    /// 远程出字没送到：提示进浮窗；提示被清掉或换成别的之后就不算了。
    func test28_outputFailure_showsMessageUntilReplaced() {
        appState.reportOutputFailure(.failed(message: "studio 上的 VowKy 没应答，字已放进剪贴板"))
        XCTAssertEqual(appState.errorMessage, "studio 上的 VowKy 没应答，字已放进剪贴板")
        XCTAssertTrue(appState.isShowingOutputFailure)
        appState.errorMessage = nil
        XCTAssertFalse(appState.isShowingOutputFailure)
        appState.errorMessage = L("appState.error.noVoice")
        XCTAssertFalse(appState.isShowingOutputFailure)
    }

    // MARK: - 菜单头一行跟着快捷键走

    func testHotkeyConfigChange_redrawsMenu() async throws {
        let original = HotkeyConfig.current
        defer { original.save() }   // 单测里存的是临时偏好
        let redrawn = expectation(description: "菜单重画")
        redrawn.assertForOverFulfill = false
        let watch = appState.objectWillChange.sink { redrawn.fulfill() }
        HotkeyConfig(keyCode: 80, needsOption: true, needsCommand: false, needsControl: true, needsShift: false,
                     isModifierOnly: false, isHoldMode: false).save()
        await fulfillment(of: [redrawn], timeout: 3)
        watch.cancel()
    }

    func testFirstKeyEvent_isReportedOnce() {
        let manager = HotkeyManager()
        var reports = 0
        manager.onFirstKeyEvent = { reports += 1 }
        XCTAssertFalse(manager.hasSeenKeyEvent)
        manager.noteKeyEvent()
        manager.noteKeyEvent()
        XCTAssertTrue(manager.hasSeenKeyEvent)
        XCTAssertEqual(reports, 1)
    }
}
