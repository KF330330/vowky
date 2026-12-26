import XCTest
@testable import VowKy

// MARK: - 音频卡死自愈接线（AppState 侧）
// Mock classes are in Mocks/TestMocks.swift

@MainActor
final class AppStateSelfHealTests: XCTestCase {

    var mockRecognizer: MockSpeechRecognizer!
    var mockRecorder: MockAudioRecorder!
    var mockPermission: MockPermissionChecker!
    var appState: AppState!
    var suiteName: String!
    var defaults: UserDefaults!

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
        suiteName = TestHostSandbox.scratchSuiteName("selfheal.test.\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: suiteName)!
        // 绝不碰真实 UserDefaults：节流时间戳会污染用户机器上的自愈状态
        appState.selfHealDefaults = defaults
        appState.selfHealRelaunch = { XCTFail("未注入的重启不应发生") }
    }

    @MainActor
    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        appState = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - (a) 空闲时卡死 → 提示即将重启 + 真的重启 + 时间戳落盘

    func test01_idleWedge_showsRelaunchingMessage_thenRelaunches() {
        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }

        appState.handleAudioWedged(phase: "start")

        XCTAssertEqual(appState.errorMessage, L("appState.error.audioWedgedRelaunching"))
        XCTAssertTrue(appState.pendingSelfHeal)

        wait(for: [relaunched], timeout: 3.0)

        XCTAssertNotNil(AudioSelfHealStore.loadLastRelaunchAt(defaults: defaults),
                        "重启前必须先把节流时间戳落盘")
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    // MARK: - (b) 10 分钟内第二次 → 节流，只提示手动重启

    func test02_throttledWithinInterval_showsManualRestart_doesNotRelaunch() {
        AudioSelfHealStore.saveLastRelaunchAt(Date().addingTimeInterval(-10), defaults: defaults)

        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        appState.handleAudioWedged(phase: "start")

        XCTAssertEqual(appState.errorMessage, L("appState.error.audioWedgedManualRestart"))
        XCTAssertFalse(appState.pendingSelfHeal)

        wait(for: [mustNotRelaunch], timeout: 2.5)
    }

    // MARK: - (c) 干活中卡死 → 等回到空闲再重启（不能把用户说的话弄丢）

    func test03_wedgeWhileBusy_defersRelaunchUntilIdle() {
        appState.state = .recognizing

        let mustNotRelaunchYet = expectation(description: "no relaunch while busy")
        mustNotRelaunchYet.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunchYet.fulfill() }

        appState.handleAudioWedged(phase: "stop")
        XCTAssertTrue(appState.pendingSelfHeal)
        wait(for: [mustNotRelaunchYet], timeout: 2.5)

        let relaunched = expectation(description: "relaunch after idle")
        appState.selfHealRelaunch = { relaunched.fulfill() }
        appState.state = .idle
        wait(for: [relaunched], timeout: 3.0)
    }

    // MARK: - (d) 录音转写进行中同样推迟，结束后补上

    func test04_wedgeDuringRecordingTranscription_defersUntilEnd() {
        XCTAssertNil(appState.beginRecordingTranscription())

        let mustNotRelaunchYet = expectation(description: "no relaunch during transcription")
        mustNotRelaunchYet.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunchYet.fulfill() }

        appState.handleAudioWedged(phase: "start")
        XCTAssertTrue(appState.pendingSelfHeal)
        wait(for: [mustNotRelaunchYet], timeout: 2.5)

        let relaunched = expectation(description: "relaunch after transcription ends")
        appState.selfHealRelaunch = { relaunched.fulfill() }
        appState.endRecordingTranscription()
        wait(for: [relaunched], timeout: 3.0)
    }

    // MARK: - (d2) 后台文件转录进行中同样推迟，结束后补上

    func test06_fileTranscriptionInProgress_defersRelaunchUntilEnd() {
        XCTAssertNil(appState.beginFileTranscription())

        let mustNotRelaunchYet = expectation(description: "no relaunch during file transcription")
        mustNotRelaunchYet.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunchYet.fulfill() }

        appState.handleAudioWedged(phase: "start")
        XCTAssertTrue(appState.pendingSelfHeal)
        wait(for: [mustNotRelaunchYet], timeout: 2.5)

        let relaunched = expectation(description: "relaunch after file transcription ends")
        relaunched.expectedFulfillmentCount = 1
        relaunched.assertForOverFulfill = true
        appState.selfHealRelaunch = { relaunched.fulfill() }
        appState.endFileTranscription()
        wait(for: [relaunched], timeout: 3.0)
    }

    // MARK: - (e) 同一次卡死重复上报只重启一次

    func test05_repeatedWedgeReports_relaunchOnlyOnce() {
        let relaunched = expectation(description: "relaunch called once")
        relaunched.expectedFulfillmentCount = 1
        relaunched.assertForOverFulfill = true
        appState.selfHealRelaunch = { relaunched.fulfill() }

        appState.handleAudioWedged(phase: "start")
        appState.handleAudioWedged(phase: "stop")
        appState.handleAudioWedged(phase: "start")

        wait(for: [relaunched], timeout: 3.0)
    }

    // MARK: - 听写数字全零 → 提示 → 自动重启

    /// 换一个带备份服务（或带会话统计）的 AppState；自愈缝照样指向测试专用 defaults。
    private func rebuildAppState(
        recorder: AudioRecorderProtocol? = nil,
        backup: AudioBackupProtocol? = nil
    ) {
        appState = AppState(
            speechRecognizer: mockRecognizer,
            audioRecorder: recorder ?? mockRecorder,
            permissionChecker: mockPermission,
            backupService: backup
        )
        appState.selfHealDefaults = defaults
        appState.selfHealRelaunch = { XCTFail("未注入的重启不应发生") }
    }

    /// 走真实热键入口：空闲 → 录音 → 停止（松手入口与单击/长按模式设置无关）。
    private func recordAndStop() {
        appState.handleHotkeyToggle()
        XCTAssertEqual(appState.state, .recording)
        appState.handleHotkeyRelease()
    }

    func test07_dictationDigitalZero_showsRelaunching_thenRelaunches() {
        let backup = MockAudioBackupService()
        rebuildAppState(backup: backup)
        mockRecorder.samplesResult = [Float](repeating: 0, count: 48_000)

        let tooEarly = expectation(description: "relaunch must wait for the 2.5 s buffer")
        tooEarly.isInverted = true
        appState.selfHealRelaunch = { tooEarly.fulfill() }

        recordAndStop()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.errorMessage, L("appState.error.micZeroRelaunching"))
        XCTAssertTrue(appState.isShowingMicZeroError)
        XCTAssertTrue(appState.pendingSelfHeal)
        XCTAssertEqual(backup.deleteBackupCallCount, 1, "全零录音没有内容，备份直接删")
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 0, "全零不送识别")
        XCTAssertNil(appState.pendingRecordingRestartSource, "听写不重开录音")

        wait(for: [tooEarly], timeout: 2.0)

        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }
        wait(for: [relaunched], timeout: 2.5)

        XCTAssertNotNil(AudioSelfHealStore.loadLastRelaunchAt(defaults: defaults),
                        "重启前必须先把节流时间戳写进测试专用 defaults")
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    func test08_dictationDigitalZero_throttled_showsManualRestart_noRelaunch() {
        let backup = MockAudioBackupService()
        rebuildAppState(backup: backup)
        AudioSelfHealStore.saveLastRelaunchAt(Date().addingTimeInterval(-10), defaults: defaults)
        mockRecorder.samplesResult = [Float](repeating: 0, count: 48_000)

        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        recordAndStop()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.errorMessage, L("appState.error.micZeroManualRestart"))
        XCTAssertTrue(appState.isShowingMicZeroError)
        XCTAssertFalse(appState.pendingSelfHeal)
        XCTAssertFalse(appState.isAudioSelfHealAvailable)
        XCTAssertEqual(backup.deleteBackupCallCount, 1)
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 0)

        wait(for: [mustNotRelaunch], timeout: 3.0)
    }

    func test09_quietNonZeroDictation_isNoVoice_noSelfHeal() {
        let backup = MockAudioBackupService()
        rebuildAppState(backup: backup)
        // 3 s 真实安静：峰值 5e-5、全部非零
        mockRecorder.samplesResult = (0..<48_000).map { $0 % 2 == 0 ? Float(5e-5) : Float(-5e-5) }

        recordAndStop()

        XCTAssertEqual(appState.state, .idle)
        XCTAssertEqual(appState.errorMessage, L("appState.error.noVoice"), "真实安静维持原来的 noVoice 行为")
        XCTAssertFalse(appState.isShowingMicZeroError)
        XCTAssertFalse(appState.pendingSelfHeal)
        XCTAssertEqual(backup.deleteBackupCallCount, 1)
        XCTAssertEqual(mockRecognizer.recognizeCallCount, 0)
        XCTAssertNil(AudioSelfHealStore.loadLastRelaunchAt(defaults: defaults))
    }

    func test10_shortAllZeroDictation_isNoVoice_noSelfHeal() {
        rebuildAppState(backup: MockAudioBackupService())
        mockRecorder.samplesResult = [Float](repeating: 0, count: 30_400)  // 1.9 s

        recordAndStop()

        XCTAssertEqual(appState.errorMessage, L("appState.error.noVoice"))
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    func test11_normalDictation_unaffected() {
        // 默认 0.1 幅度样本：照常送识别，不碰自愈。识别结果置空，免得往历史库写测试文本
        mockRecognizer.recognizeResult = nil
        recordAndStop()
        XCTAssertEqual(appState.state, .recognizing)
        XCTAssertNil(appState.errorMessage)
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    func test12_sessionStatsTakePrecedenceOverSampleScan() {
        // 有会话统计时按统计判定（O(1)，不在主线程扫样本）
        let recorder = StatsReportingRecorder()
        recorder.samplesResult = [Float](repeating: 0, count: 48_000)
        recorder.lastSessionStats = MicCaptureStats(sampleCount: 48_000, nonZeroCount: 48_000, preGainPeak: 5e-5)
        rebuildAppState(recorder: recorder)

        recordAndStop()

        XCTAssertEqual(appState.errorMessage, L("appState.error.noVoice"))
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    func test13_sessionStatsDigitalZero_requestsSelfHeal() {
        let recorder = StatsReportingRecorder()
        recorder.samplesResult = [Float](repeating: 0, count: 48_000)
        recorder.lastSessionStats = MicCaptureStats(sampleCount: 48_000, nonZeroCount: 0, preGainPeak: 0)
        rebuildAppState(recorder: recorder)

        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }

        recordAndStop()

        XCTAssertEqual(appState.errorMessage, L("appState.error.micZeroRelaunching"))
        XCTAssertTrue(appState.pendingSelfHeal)
        wait(for: [relaunched], timeout: 4.0)
    }

    // MARK: - requestAudioSelfHeal / isAudioSelfHealAvailable 契约

    func test14_requestSelfHeal_scheduledThenAlreadyPending_attachesSource_relaunchesOnce() {
        XCTAssertTrue(appState.isAudioSelfHealAvailable)

        let relaunched = expectation(description: "relaunch called once")
        relaunched.expectedFulfillmentCount = 1
        relaunched.assertForOverFulfill = true
        appState.selfHealRelaunch = { relaunched.fulfill() }

        XCTAssertEqual(
            appState.requestAudioSelfHeal(reason: .recordingDigitalZero(atStart: true), restartRecordingSource: .mixed),
            .scheduled
        )
        XCTAssertTrue(appState.pendingSelfHeal)
        XCTAssertEqual(appState.pendingRecordingRestartSource, .mixed)
        XCTAssertTrue(appState.isAudioSelfHealAvailable, "已排队时修复仍可用")

        XCTAssertEqual(
            appState.requestAudioSelfHeal(reason: .recordingDigitalZero(atStart: false), restartRecordingSource: .microphone),
            .alreadyPending
        )
        XCTAssertEqual(appState.pendingRecordingRestartSource, .microphone, "已排队时挂上新的来源")

        XCTAssertEqual(appState.requestAudioSelfHeal(reason: .dictationDigitalZero), .alreadyPending)
        XCTAssertEqual(appState.pendingRecordingRestartSource, .microphone, "不带来源的请求不清掉已挂的来源")
        XCTAssertNil(appState.errorMessage, "requestAudioSelfHeal 本身不设提示")

        wait(for: [relaunched], timeout: 3.0)
    }

    func test15_requestSelfHeal_throttled_noPending_noSource() {
        AudioSelfHealStore.saveLastRelaunchAt(Date().addingTimeInterval(-10), defaults: defaults)
        XCTAssertFalse(appState.isAudioSelfHealAvailable)

        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        XCTAssertEqual(
            appState.requestAudioSelfHeal(reason: .recordingDigitalZero(atStart: true), restartRecordingSource: .microphone),
            .throttled
        )
        XCTAssertFalse(appState.pendingSelfHeal)
        XCTAssertNil(appState.pendingRecordingRestartSource)

        wait(for: [mustNotRelaunch], timeout: 2.0)
    }

    func test16_isAudioSelfHealAvailable_afterThrottleWindow() {
        AudioSelfHealStore.saveLastRelaunchAt(
            Date().addingTimeInterval(-(AudioSelfHealPolicy.minInterval + 1)), defaults: defaults
        )
        XCTAssertTrue(appState.isAudioSelfHealAvailable)
    }

    func test17_wedgeWhileDictationZeroPending_keepsMicZeroMessage() {
        mockRecorder.samplesResult = [Float](repeating: 0, count: 48_000)
        let relaunched = expectation(description: "relaunch called once")
        relaunched.expectedFulfillmentCount = 1
        relaunched.assertForOverFulfill = true
        appState.selfHealRelaunch = { relaunched.fulfill() }

        recordAndStop()
        appState.handleAudioWedged(phase: "stop")

        XCTAssertEqual(appState.errorMessage, L("appState.error.micZeroRelaunching"),
                       "已排队时卡死上报不改提示（与原「重复上报只重启一次」同语义）")
        wait(for: [relaunched], timeout: 4.0)
    }

    func test18_reasonTagsAndDelays() {
        XCTAssertEqual(AudioSelfHealReason.audioWedged(phase: "start").analyticsTag, "wedge")
        XCTAssertEqual(AudioSelfHealReason.dictationDigitalZero.analyticsTag, "dict_zero")
        XCTAssertEqual(AudioSelfHealReason.recordingDigitalZero(atStart: true).analyticsTag, "rec_zero_start")
        XCTAssertEqual(AudioSelfHealReason.recordingDigitalZero(atStart: false).analyticsTag, "rec_zero_mid")
        XCTAssertEqual(AudioSelfHealReason.dictationDigitalZero.relaunchDelay, 2.5)
        XCTAssertEqual(AudioSelfHealReason.audioWedged(phase: "stop").relaunchDelay, 1.5)
        XCTAssertEqual(AudioSelfHealReason.recordingDigitalZero(atStart: false).relaunchDelay, 1.5)
    }

    func test19_isShowingMicZeroError_onlyForMicZeroMessages() {
        XCTAssertFalse(appState.isShowingMicZeroError)
        appState.errorMessage = L("appState.error.noVoice")
        XCTAssertFalse(appState.isShowingMicZeroError)
        appState.errorMessage = L("appState.error.audioWedgedRelaunching")
        XCTAssertFalse(appState.isShowingMicZeroError)
        appState.errorMessage = L("appState.error.micZeroRelaunching")
        XCTAssertTrue(appState.isShowingMicZeroError)
        appState.errorMessage = L("appState.error.micZeroManualRestart")
        XCTAssertTrue(appState.isShowingMicZeroError)
    }

    // MARK: - 录音窗全零自愈：重启前写标记 → 新进程消费 → 以同一来源自动开录
    // 一律直接调 consume…/arm…/attempt…，绝不调 setup()（它会打开真实历史库）。

    /// 打开录音窗的缝：记下每次请求的来源，绝不真开窗口。
    private func recordWindowOpens() -> () -> [RecordingAudioSource] {
        var opened: [RecordingAudioSource] = []
        appState.openRecordingWindowForRestart = { _, source in opened.append(source) }
        return { opened }
    }

    func test20_relaunchWithRestartSource_writesMarkerAtRelaunchTime() {
        let relaunchAt = Date()
        appState.selfHealNow = { relaunchAt }
        let relaunched = expectation(description: "relaunch called")
        let suiteDefaults = defaults!
        appState.selfHealRelaunch = {
            XCTAssertNotNil(suiteDefaults.object(forKey: RecordingAutoRestartStore.Keys.marker),
                            "标记必须在真正重启之前落盘")
            relaunched.fulfill()
        }

        appState.requestAudioSelfHeal(reason: .recordingDigitalZero(atStart: true), restartRecordingSource: .mixed)
        wait(for: [relaunched], timeout: 3.0)

        XCTAssertNil(appState.pendingRecordingRestartSource, "来源写进标记后即消费")
        XCTAssertEqual(RecordingAutoRestartStore.consume(now: relaunchAt, defaults: defaults), .mixed)
    }

    /// 等着重启时用户自己又录了一场：录完照样重启，但不能再自动开录（用户已经停了）。
    func test20b_userRecordsAgainBeforeRelaunch_relaunchesWithoutAutoRecording() {
        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }

        appState.requestAudioSelfHeal(reason: .recordingDigitalZero(atStart: true), restartRecordingSource: .mixed)
        XCTAssertNil(appState.beginRecordingTranscription())
        appState.endRecordingTranscription()
        wait(for: [relaunched], timeout: 5.0)

        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker), "用户自己录完停了，重启后不能自己又录起来")
    }

    func test21_relaunchWithoutRestartSource_writesNoMarker() {
        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }

        appState.handleAudioWedged(phase: "start")
        wait(for: [relaunched], timeout: 3.0)

        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker), "卡死自愈不重开录音")
    }

    func test22_freshMarker_opensRecordingWindowOnceWithSameSource() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .mixed, at: Date().addingTimeInterval(-3), defaults: defaults)

        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker), "启动时同步消费并删除")
        XCTAssertEqual(opened(), [], "启动流程走完（armed）之前不开窗口")

        appState.armLaunchRecordingRestart()
        XCTAssertEqual(opened(), [.mixed])

        // 之后的空闲翻转、重复 arm 都不能再开第二次
        appState.state = .recognizing
        appState.state = .idle
        appState.armLaunchRecordingRestart()
        XCTAssertEqual(opened(), [.mixed])
    }

    func test23_expiredMarker_neverOpens_andIsDeleted() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .microphone, at: Date().addingTimeInterval(-121), defaults: defaults)

        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)
        appState.armLaunchRecordingRestart()

        XCTAssertEqual(opened(), [])
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker))
    }

    func test24_futureMarker_neverOpens_andIsDeleted() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .microphone, at: Date().addingTimeInterval(10), defaults: defaults)

        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)
        appState.armLaunchRecordingRestart()

        XCTAssertEqual(opened(), [])
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker))
    }

    func test25_markerDuringOnboarding_isDropped() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .microphone, at: Date(), defaults: defaults)

        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: false)
        appState.armLaunchRecordingRestart()

        XCTAssertEqual(opened(), [], "新手引导期间直接丢弃")
        XCTAssertNil(defaults.object(forKey: RecordingAutoRestartStore.Keys.marker))
    }

    func test26_notArmed_neverOpens() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .microphone, at: Date(), defaults: defaults)
        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)

        // didSet 会先于 checkForRecovery 触发：未 armed 时任何入口都不放行
        appState.attemptLaunchRecordingRestartIfIdle()
        appState.state = .loading
        appState.state = .idle
        XCTAssertEqual(opened(), [])
    }

    func test27_armedWhileBusy_waitsForIdle() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .system, at: Date(), defaults: defaults)
        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)

        // 崩溃恢复识别进行中
        appState.state = .recognizing
        appState.armLaunchRecordingRestart()
        XCTAssertEqual(opened(), [], "识别中不开录音窗")

        appState.state = .idle
        XCTAssertEqual(opened(), [.system], "回到空闲由 didSet 放行")
    }

    func test28_armedWhileSelfHealPending_doesNotOpen() {
        let opened = recordWindowOpens()
        RecordingAutoRestartStore.save(source: .microphone, at: Date(), defaults: defaults)
        appState.consumeLaunchRecordingRestartMarker(onboardingComplete: true)

        XCTAssertNil(appState.beginRecordingTranscription())
        appState.handleAudioWedged(phase: "start")
        XCTAssertTrue(appState.pendingSelfHeal)
        appState.armLaunchRecordingRestart()
        XCTAssertEqual(opened(), [], "录音转写中 / 又排上了自愈重启时不开录音窗")

        let relaunched = expectation(description: "relaunch after transcription ends")
        appState.selfHealRelaunch = { relaunched.fulfill() }
        appState.endRecordingTranscription()
        XCTAssertEqual(opened(), [], "自愈重启排队中仍不开")
        wait(for: [relaunched], timeout: 3.0)
    }
}

// MARK: - 测试替身

/// 带会话统计的录音器替身：验证 AppState 优先按统计判定。
private final class StatsReportingRecorder: AudioRecorderProtocol, MicCaptureStatsProviding {
    var audioLevel: Float = 0
    var onSamplesCaptured: (([Float]) -> Void)?
    var isPaused = false
    var samplesResult: [Float] = []
    var lastSessionStats: MicCaptureStats?

    func startRecording() throws {}
    func stopRecording() -> [Float] { samplesResult }
    func pauseRecording() { isPaused = true }
    func resumeRecording() { isPaused = false }
}
