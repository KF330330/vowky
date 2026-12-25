import AppKit
import XCTest
@testable import VowKy

@MainActor
final class RecordingTranscriptionViewModelTests: XCTestCase {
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

    func testStartStopSavesTextAndAudioAndRecordsHistory() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "SenseVoice最终"
        var recordedResults: [String] = []

        let viewModel = makeViewModel(
            resultRecorder: { recordedResults.append($0) }
        )

        viewModel.start()
        try await waitUntil("recording starts") {
            viewModel.state == .recording
        }
        XCTAssertTrue(appState.isRecordingTranscriptionInProgress)

        viewModel.stop()
        XCTAssertEqual(viewModel.state, .finishing)

        try await waitUntil("recording transcription completes") {
            viewModel.state == .completed
        }

        XCTAssertEqual(viewModel.transcriptText, "SenseVoice最终")
        XCTAssertEqual(recordedResults, ["SenseVoice最终"])
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        let output = try XCTUnwrap(viewModel.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.textURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.audioURL.path))
        XCTAssertEqual(try String(contentsOf: output.textURL), "SenseVoice最终")
        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: output.audioURL))
        XCTAssertEqual(samples, [Float(0.1), Float(0.2), Float(0.3)])
    }

    func testCancelDeletesPartialOutputsAndSkipsHistory() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        var recordedResults: [String] = []
        let viewModel = makeViewModel(resultRecorder: { recordedResults.append($0) })

        viewModel.start()
        try await waitUntil("recording starts") {
            viewModel.state == .recording
        }

        viewModel.cancel()

        XCTAssertEqual(viewModel.state, .cancelled)
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        XCTAssertNil(viewModel.output)
        XCTAssertEqual(recordedResults, [])
        let contents = try await outputDirectoryContentsAfterCancel()
        XCTAssertTrue(contents.isEmpty, "取消后输出目录应清空：\(contents)")
    }

    func testFinalRecognizerNotReadyMarksFailedAndClearsAppGuard() async throws {
        mockFinalRecognizer.isReady = false
        let viewModel = makeViewModel()

        viewModel.start()

        try await waitUntil("model load failure") {
            if case .failed = viewModel.state {
                return true
            }
            return false
        }

        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        XCTAssertEqual(mockRecorder.startCallCount, 0)
    }

    func testStopWaitsForSlowSenseVoiceBeforeCompleting() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        mockFinalRecognizer.recognizeResult = "慢速最终稿"
        mockFinalRecognizer.recognizeDelay = 300_000_000
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") {
            viewModel.state == .recording
        }

        viewModel.stop()
        XCTAssertEqual(viewModel.state, .finishing)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(viewModel.state, .finishing)

        try await waitUntil("slow final recognition completes", timeout: 1) {
            viewModel.state == .completed
        }
        XCTAssertEqual(viewModel.transcriptText, "慢速最终稿")
    }

    func testEmptySenseVoiceFinalTextFailsAndSkipsHistory() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        mockFinalRecognizer.recognizeResult = ""
        var recordedResults: [String] = []
        let viewModel = makeViewModel(resultRecorder: { recordedResults.append($0) })

        viewModel.start()
        try await waitUntil("recording starts") {
            viewModel.state == .recording
        }
        viewModel.stop()

        try await waitUntil("empty final recognition fails") {
            if case .failed = viewModel.state {
                return true
            }
            return false
        }

        XCTAssertNil(viewModel.output)
        XCTAssertEqual(recordedResults, [])
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        // 兜底策略：失败时保留 wav（用户没有主动取消），只删除空 txt
        XCTAssertNotNil(viewModel.recoveredAudioURL)
        if let recovered = viewModel.recoveredAudioURL {
            XCTAssertTrue(FileManager.default.fileExists(atPath: recovered.path))
            let txtURL = recovered.deletingPathExtension().appendingPathExtension("txt")
            XCTAssertFalse(FileManager.default.fileExists(atPath: txtURL.path))
        }
    }

    func testCompleteWithoutSubtitleDisplays_writesNoSubtitleLogFile() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "最终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(
            contents.contains { $0.contains("(\(LL("subtitleLog.export.filenameSuffix")))") },
            "整场没上过字幕不应产出实录文件：\(contents)"
        )
    }

    func testCompleteWithSubtitleRecords_writesSubtitleLogNextToTranscript() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "最终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        // 直接注入实录（不走真实 pacer：预览解码要凑样本，脆且慢）。
        // 注入必须在进入 recording 之后——start() 会 reset 记录器。
        viewModel.subtitleDisplayRecorder.record(
            TranscriptParagraph(id: "p-0", text: "第一句字幕。", isPartial: true,
                                translation: .translated("First subtitle.")),
            isNewSentence: true, at: 2.0
        )
        viewModel.subtitleDisplayRecorder.record(
            TranscriptParagraph(id: "p-0", text: "第二句字幕", isPartial: true, translation: .pending),
            isNewSentence: true, at: 5.0
        )
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        let logURL = SubtitleDisplayRecorder.outputURL(for: output.textURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path), "实录文件应写在原文旁")
        let content = try String(contentsOf: logURL)
        XCTAssertTrue(content.contains("[00:02] 第一句字幕。"), content)
        XCTAssertTrue(content.contains("> First subtitle."), content)
        XCTAssertTrue(content.contains("[00:05] 第二句字幕"), content)
    }

    // MARK: - 字幕开关持久化（persist 参数）

    /// 该键读写走真实 UserDefaults.standard（VM 无注入缝），测试须快照并恢复原值。
    private func snapshotSubtitleEnabledKey() {
        let key = SubtitleDefaults.enabled
        let original = UserDefaults.standard.object(forKey: key)
        addTeardownBlock {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
    }

    func testSetSubtitleEnabledWithoutPersist_doesNotWriteDefaults() {
        snapshotSubtitleEnabledKey()
        UserDefaults.standard.set(false, forKey: SubtitleDefaults.enabled)
        let viewModel = makeViewModel()

        viewModel.setSubtitleEnabled(true, persist: false)

        XCTAssertTrue(viewModel.subtitleEnabled, "会话内开关应生效")
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: SubtitleDefaults.enabled) as? Bool, false,
            "persist:false（E2E 钩子路径）绝不能污染用户的「记住上次选择」"
        )
    }

    func testSetSubtitleEnabledDefault_persistsUserChoice() {
        snapshotSubtitleEnabledKey()
        UserDefaults.standard.set(false, forKey: SubtitleDefaults.enabled)
        let viewModel = makeViewModel()

        viewModel.setSubtitleEnabled(true)

        XCTAssertTrue(viewModel.subtitleEnabled)
        XCTAssertEqual(
            UserDefaults.standard.object(forKey: SubtitleDefaults.enabled) as? Bool, true,
            "用户路径（默认 persist:true）应记住选择——守住记忆行为不被误删"
        )
    }

    // MARK: - 暂停/继续

    func testPauseFromRecordingEntersPausedAndPausesRecorder() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        viewModel.pause()

        XCTAssertEqual(viewModel.state, .paused)
        XCTAssertEqual(mockRecorder.pauseCallCount, 1)
        XCTAssertTrue(mockRecorder.isPaused)
        XCTAssertEqual(viewModel.audioLevel, 0)
        XCTAssertTrue(viewModel.canStop, "暂停态应可直接完成")
        XCTAssertTrue(viewModel.canCancel)
        XCTAssertTrue(viewModel.canResume)
        XCTAssertFalse(viewModel.canStart)
        XCTAssertFalse(viewModel.canPause)
        XCTAssertTrue(viewModel.isActivelyRecording, "退出拦截必须覆盖暂停态")
    }

    func testResumeInjectsSeamSilenceAndPipelineContinues() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        mockFinalRecognizer.recognizeResult = "跨暂停最终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        viewModel.pause()
        viewModel.resume()
        XCTAssertEqual(viewModel.state, .recording)
        XCTAssertEqual(mockRecorder.resumeCallCount, 1)
        mockRecorder.onSamplesCaptured?([0.3, 0.4])

        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        XCTAssertEqual(viewModel.transcriptText, "跨暂停最终稿")
        let output = try XCTUnwrap(viewModel.output)
        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: output.audioURL))
        // 接缝静音 0.4s@16kHz = 6400 个零样本，且必须落在暂停前后样本之间
        let expected = [Float(0.1), Float(0.2)]
            + Array(repeating: Float(0), count: 6_400)
            + [Float(0.3), Float(0.4)]
        XCTAssertEqual(samples, expected)
    }

    func testStopWhilePausedGeneratesFinalTranscript() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        mockFinalRecognizer.recognizeResult = "暂停中直接完成"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        viewModel.pause()
        viewModel.stop()
        XCTAssertEqual(viewModel.state, .finishing)

        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.textURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.audioURL.path))
        XCTAssertEqual(viewModel.transcriptText, "暂停中直接完成")
        // 暂停中完成不注接缝静音
        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: output.audioURL))
        XCTAssertEqual(samples, [Float(0.1), Float(0.2)])
    }

    func testCancelWhilePausedStopsEngineAndDeletesOutputs() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        viewModel.pause()
        viewModel.cancel()

        XCTAssertEqual(viewModel.state, .cancelled)
        XCTAssertEqual(mockRecorder.stopCallCount, 1, "暂停中取消必须关闭引擎，否则麦克风泄漏")
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        XCTAssertNil(viewModel.output)
        let contents = try await outputDirectoryContentsAfterCancel()
        XCTAssertTrue(contents.isEmpty, "取消后输出目录应清空：\(contents)")
    }

    func testElapsedSecondsFreezesWhilePausedAndDurationExcludesPause() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        mockFinalRecognizer.recognizeResult = "时长口径"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        try await Task.sleep(nanoseconds: 200_000_000)

        viewModel.pause()
        let frozenElapsed = viewModel.elapsedSeconds
        XCTAssertGreaterThan(frozenElapsed, 0)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(viewModel.elapsedSeconds, frozenElapsed, "暂停期间计时必须冻结")

        viewModel.resume()
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        // 总墙钟 ≥ 0.7s，其中暂停 0.5s；有效时长应只计录音段
        XCTAssertLessThan(output.duration, 0.5, "duration 不应包含暂停时长")
        XCTAssertGreaterThanOrEqual(output.duration, frozenElapsed)
    }

    func testPauseResumeAreNoOpsWhenNotInMatchingState() async throws {
        let viewModel = makeViewModel()

        viewModel.pause()
        viewModel.resume()

        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertEqual(mockRecorder.pauseCallCount, 0)
        XCTAssertEqual(mockRecorder.resumeCallCount, 0)
    }

    func testWaveformBandsReflectPCMPositiveAndNegativePeaks() {
        let samples: [Float] = [
            0.00, 0.03, -0.04, 0.01,
            -0.02, 0.05, -0.01, 0.02
        ]

        let bands = RecordingTranscriptionViewModel.displayWaveformBands(from: samples)

        XCTAssertEqual(bands.count, 64)
        XCTAssertTrue(bands.contains { $0.positive > 0.25 })
        XCTAssertTrue(bands.contains { $0.negative > 0.25 })
    }

    func testQuietWaveformBandsStayFlat() {
        let samples = Array(repeating: Float(0.002), count: 256)

        let bands = RecordingTranscriptionViewModel.displayWaveformBands(from: samples)

        XCTAssertEqual(bands.count, 64)
        XCTAssertTrue(bands.allSatisfy { $0.positive == 0 && $0.negative == 0 })
    }

    // MARK: - 说话人分离后处理

    /// 录 2 秒(32000 样本@16k)→停止→等完成。返回 (viewModel, 收到的 metadata 文本)。
    /// 识别 mock 按样本数编程:引擎的预览/最终识别都是整段 32000 样本,
    /// 后处理的逐段识别是 padding 后的段大小——识别调用次数不确定也能稳定区分。
    private func runRecordingToCompletion(
        diarizer: SpeakerDiarizing?,
        diarizationEnabled: Bool,
        recognizer: @escaping ([Float]) -> String?
    ) async throws -> (RecordingTranscriptionViewModel, [String]) {
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        mockFinalRecognizer.recognizeResultProvider = recognizer
        var metadataTexts: [String] = []
        let viewModel = makeViewModel(
            metadataRecorder: { text, _ in metadataTexts.append(text) },
            diarizer: diarizer,
            diarizationEnabled: diarizationEnabled
        )
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.stop()
        try await waitUntil("recording completes") { viewModel.state == .completed }
        return (viewModel, metadataTexts)
    }

    func testDiarizationPostPassLabelsTranscriptAndMetadata() async throws {
        let diarizer = MockDiarizer()
        diarizer.segmentsToReturn = [
            SpeakerSegment(start: 0, end: 0.8, speaker: 0),
            SpeakerSegment(start: 1.0, end: 1.8, speaker: 4),
        ]
        // padding 后:段1 (0,1.0)=16000 样本、段2 (0.8,2.0)=19200 样本;引擎整段调用为 32000
        let (viewModel, metadataTexts) = try await runRecordingToCompletion(
            diarizer: diarizer, diarizationEnabled: true,
            recognizer: { samples in
                switch samples.count {
                case 16_000: return "甲的话"
                case 19_200: return "乙的话"
                default: return "原文全部"
                }
            }
        )

        // 期望文本用同一组装函数生成,与生产标签文案解耦
        let expected = SpeakerSegmentComposer.compose([
            .init(speaker: 1, text: "甲的话"),
            .init(speaker: 2, text: "乙的话"),
        ]) { LL("diarization.speakerLabel", $0) }
        XCTAssertEqual(viewModel.transcriptText, expected)
        XCTAssertEqual(metadataTexts, [expected])
        XCTAssertEqual(diarizer.diarizeCallCount, 1)
        XCTAssertEqual(diarizer.lastAudioDuration, 2.0, accuracy: 0.01)
        XCTAssertNil(viewModel.diarizationNote)
        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try String(contentsOf: output.textURL), expected)
    }

    func testDiarizationPostPassFailureFallsBackToPlainTranscript() async throws {
        let diarizer = MockDiarizer()
        diarizer.errorToThrow = SpeakerDiarizationError.processFailed("mock failure")
        let (viewModel, metadataTexts) = try await runRecordingToCompletion(
            diarizer: diarizer, diarizationEnabled: true,
            recognizer: { _ in "原文全部" }
        )

        XCTAssertEqual(viewModel.transcriptText, "原文全部")
        XCTAssertEqual(metadataTexts, ["原文全部"])
        XCTAssertNotNil(viewModel.diarizationNote)
    }

    func testDiarizationPostPassSingleSpeakerSkipsRelabeling() async throws {
        let diarizer = MockDiarizer()
        diarizer.segmentsToReturn = [
            SpeakerSegment(start: 0, end: 0.8, speaker: 2),
            SpeakerSegment(start: 1.0, end: 1.8, speaker: 2),
        ]
        let (viewModel, _) = try await runRecordingToCompletion(
            diarizer: diarizer, diarizationEnabled: true,
            recognizer: { _ in "原文全部" }
        )

        XCTAssertEqual(viewModel.transcriptText, "原文全部")
        XCTAssertEqual(diarizer.diarizeCallCount, 1)
        // 单说话人跳过逐段重识别:识别只见过整段音频,从未收到 padding 段大小的输入
        XCTAssertTrue(mockFinalRecognizer.receivedSamples.allSatisfy { $0.count == 32_000 })
        XCTAssertNil(viewModel.diarizationNote)
    }

    func testDiarizationSuccessFinalSegmentsSameSourceAsDisk() async throws {
        // P0 回归（2026-08-02）：分离成功时窗口/翻译数据源必须与落盘同源
        // （同一批逐段重识别结果），不得再用整段长解码的 result.finalText。
        let diarizer = MockDiarizer()
        // 边界值全部取二进制可精确表示的 0.25 倍数，避免 Double 截断使样本数偏 1
        diarizer.segmentsToReturn = [
            SpeakerSegment(start: 0, end: 0.5, speaker: 0),
            SpeakerSegment(start: 1.0, end: 1.5, speaker: 4),
            SpeakerSegment(start: 1.75, end: 2.0, speaker: 4),
        ]
        // padding 后:段1 (0,0.75)=12000、段2 (0.75,1.75)=16000、段3 (1.5,2.0)=8000;引擎整段 32000
        let (viewModel, _) = try await runRecordingToCompletion(
            diarizer: diarizer, diarizationEnabled: true,
            recognizer: { samples in
                switch samples.count {
                case 12_000: return "甲的第一句"
                case 16_000: return "乙的第一句"
                case 8_000: return "乙的第二句"
                default: return "整段长解码产物"
                }
            }
        )

        // 落盘 = labeled 全文（连续同人合并）
        let expectedDisk = SpeakerSegmentComposer.compose([
            .init(speaker: 1, text: "甲的第一句"),
            .init(speaker: 2, text: "乙的第一句"),
            .init(speaker: 2, text: "乙的第二句"),
        ]) { LL("diarization.speakerLabel", $0) }
        XCTAssertEqual(viewModel.transcriptText, expectedDisk)

        // 窗口/翻译数据源 = 同一批段落：text 无标签、标签只在说话人变化处
        XCTAssertEqual(
            viewModel.lastFinalSegments.map(\.text),
            ["甲的第一句", "乙的第一句", "乙的第二句"]
        )
        XCTAssertEqual(
            viewModel.lastFinalSegments.map(\.speakerLabel),
            [LL("diarization.speakerLabel", 1), LL("diarization.speakerLabel", 2), nil]
        )
        // 整段长解码产物绝不进窗口/翻译数据源
        XCTAssertFalse(viewModel.lastFinalSegments.contains { $0.text.contains("整段长解码产物") })
    }

    func testNoDiarizationFinalSegmentsUsePlainTranscript() async throws {
        let (viewModel, _) = try await runRecordingToCompletion(
            diarizer: nil, diarizationEnabled: false,
            recognizer: { _ in "原文全部" }
        )

        XCTAssertEqual(
            viewModel.lastFinalSegments,
            [TranslationCoordinator.FinalSegment(speakerLabel: nil, text: "原文全部")]
        )
    }

    // MARK: - 极速引擎终稿替换（引擎切换全局化，2026-08-02）

    /// 录 2 秒到完成，注入极速引擎终稿转写器 mock。
    private func runRecordingToCompletion(
        analyzerPass: FileTranscribing,
        diarizer: SpeakerDiarizing? = nil,
        diarizationEnabled: Bool = false,
        beforeStop: (RecordingTranscriptionViewModel) async -> Void = { _ in },
        recognizer: @escaping ([Float]) -> String? = { _ in "本地终稿" }
    ) async throws -> RecordingTranscriptionViewModel {
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        mockFinalRecognizer.recognizeResultProvider = recognizer
        let viewModel = makeViewModel(
            diarizer: diarizer,
            diarizationEnabled: diarizationEnabled,
            analyzerFinalPassFactory: { analyzerPass }
        )
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        await beforeStop(viewModel)
        viewModel.stop()
        try await waitUntil("recording completes") { viewModel.state == .completed }
        return viewModel
    }

    func testAnalyzerFinalPassReplacesTranscript() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("极速引擎终稿"))
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass)

        XCTAssertEqual(viewModel.transcriptText, "极速引擎终稿")
        XCTAssertEqual(analyzerPass.transcribeCallCount, 1)
        XCTAssertNil(viewModel.engineNote)
        // 翻译/窗口数据源同步用极速引擎终稿（无标签单段）
        XCTAssertEqual(
            viewModel.lastFinalSegments,
            [TranslationCoordinator.FinalSegment(speakerLabel: nil, text: "极速引擎终稿")]
        )
        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try String(contentsOf: output.textURL), "极速引擎终稿")
    }

    func testAnalyzerFinalPassFailureFallsBackToSenseVoiceWithNote() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.failure)
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass)

        XCTAssertEqual(viewModel.transcriptText, "本地终稿", "SA 失败必须回退本地引擎终稿，绝不丢文稿")
        XCTAssertEqual(analyzerPass.transcribeCallCount, 1)
        XCTAssertNotNil(viewModel.engineNote)
    }

    func testAnalyzerFinalPassSkippedWhenDiarizationProducesLabels() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("不应出现"))
        let diarizer = MockDiarizer()
        diarizer.segmentsToReturn = [
            SpeakerSegment(start: 0, end: 0.8, speaker: 0),
            SpeakerSegment(start: 1.0, end: 1.8, speaker: 4),
        ]
        let viewModel = try await runRecordingToCompletion(
            analyzerPass: analyzerPass,
            diarizer: diarizer,
            diarizationEnabled: true,
            recognizer: { samples in
                switch samples.count {
                case 16_000: return "甲的话"
                case 19_200: return "乙的话"
                default: return "本地终稿"
                }
            }
        )

        XCTAssertEqual(analyzerPass.transcribeCallCount, 0, "分离场景恒本地引擎")
        XCTAssertTrue(viewModel.transcriptText.contains("甲的话"))
    }

    func testAnalyzerFinalPassSkippedWhenDiarizationAttemptedButFailed() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("不应出现"))
        let diarizer = MockDiarizer()
        diarizer.errorToThrow = SpeakerDiarizationError.processFailed("mock failure")
        let viewModel = try await runRecordingToCompletion(
            analyzerPass: analyzerPass,
            diarizer: diarizer,
            diarizationEnabled: true
        )

        XCTAssertEqual(analyzerPass.transcribeCallCount, 0, "分离开启（即使失败）也恒本地引擎")
        XCTAssertEqual(viewModel.transcriptText, "本地终稿")
    }

    // MARK: - 极速引擎时间块与插图定位（阶段 2A）

    private func timedBlock(_ start: TimeInterval, _ text: String, _ afterNewline: Bool) -> TimedTranscriptBlock {
        TimedTranscriptBlock(start: start, text: text, afterNewline: afterNewline)
    }

    func testAnalyzerTimedFinalPassPlacesImageBetweenBlocks() async throws {
        let analyzerPass = MockTimedAnalyzerFinalPassTranscribing(TimedTranscript(
            text: "第一句。第二句。\n第三句。",
            blocks: [
                timedBlock(0, "第一句。", false),
                timedBlock(2, "第二句。", false),
                timedBlock(5, "第三句。", true),
            ]
        ))
        let sources = try makeSourceImages(["a.png"])
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass, beforeStop: { viewModel in
            viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
            await viewModel.awaitPendingImageWork()
        })

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "第一句。\n\n![00:01 a.png](\(linkBase).assets/img-01.png)\n\n第二句。\n第三句。"
        )
        XCTAssertEqual(viewModel.transcriptText, "第一句。第二句。\n第三句。")
        XCTAssertEqual(
            viewModel.lastFinalSegments,
            [TranslationCoordinator.FinalSegment(speakerLabel: nil, text: viewModel.transcriptText)]
        )
        XCTAssertEqual(analyzerPass.transcribeTimedCallCount, 1)
    }

    func testAnalyzerTimedFinalPassImageBeforeFirstBlockGoesToTop() async throws {
        let analyzerPass = MockTimedAnalyzerFinalPassTranscribing(TimedTranscript(
            text: "第一句。第二句。",
            blocks: [
                timedBlock(0.8, "第一句。", false),
                timedBlock(3, "第二句。", false),
            ]
        ))
        let sources = try makeSourceImages(["a.png"])
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass, beforeStop: { viewModel in
            viewModel.insertImages(urls: sources, anchorSeconds: 0.5, displaySeconds: 0.5)
            await viewModel.awaitPendingImageWork()
        })

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "![00:00 a.png](\(linkBase).assets/img-01.png)\n\n第一句。第二句。"
        )
        XCTAssertEqual(viewModel.transcriptText, "第一句。第二句。")
    }

    /// 图片源在断开的网络盘、没下载的云盘上，复制一直不返回：到时限就不等了，文稿照写、录音照留，提示没插成；
    /// 下一场照常能录能插图；迟到的复制自己删掉文件，不留孤儿。
    func testStuckImageCopy_doesNotHoldTranscript_norNextSession() async throws {
        let gated = GatedFileManager(blocked: ["stuck.png"])
        addTeardownBlock { gated.release("stuck.png") }   // 中途断言失败也要放行，别留一个卡死的线程
        let sources = try makeSourceImages(["stuck.png", "ok.png"])
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel(imageAssetStore: RecordingImageAssetStore(fileManager: gated))
        viewModel.imageWorkLimit = 0.3

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 1, displaySeconds: 1)
        viewModel.stop()
        try await waitUntil("completes without the stuck image", timeout: 10) { viewModel.state == .completed }
        let first = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try String(contentsOf: first.textURL), "终稿")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.audioURL.path))
        XCTAssertEqual(viewModel.imageNote, L("recording.note.imageCopyFailed", 1))
        XCTAssertEqual(viewModel.pendingImageInsertions, 0, "不等了，转圈也要停")

        viewModel.start()
        try await waitUntil("next session starts", timeout: 10) { viewModel.state == .recording }
        viewModel.insertImages(urls: [sources[1]], anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.map(\.originalName), ["ok.png"])
        viewModel.cancel()

        gated.release("stuck.png")
        try await waitUntil("late copy finishes", timeout: 10) { gated.isCompleted("stuck.png") }
        try await waitUntil("late copy cleans up", timeout: 10) {
            !FileManager.default.fileExists(atPath: RecordingImageAssetStore.assetsDirectoryURL(for: first.textURL).path)
        }
    }

    func testAnalyzerTimedFinalPassZeroImagesWritesTextVerbatim() async throws {
        let analyzerPass = MockTimedAnalyzerFinalPassTranscribing(TimedTranscript(
            text: "第一句。第二句。\n第三句。",
            blocks: [
                timedBlock(0, "第一句。", false),
                timedBlock(2, "第二句。", false),
                timedBlock(5, "第三句。", true),
            ]
        ))
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass)

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(viewModel.transcriptText, "第一句。第二句。\n第三句。")
        XCTAssertEqual(try Data(contentsOf: output.textURL), Data(viewModel.transcriptText.utf8))
        XCTAssertEqual(analyzerPass.transcribeTimedCallCount, 1)
    }

    func testAnalyzerTimedFinalPassInconsistentBlocksDegradeToSingleBlock() async throws {
        let analyzerPass = MockTimedAnalyzerFinalPassTranscribing(TimedTranscript(
            text: "甲乙",
            blocks: [timedBlock(0, "甲", false)]
        ))
        let sources = try makeSourceImages(["a.png"])
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass, beforeStop: { viewModel in
            viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
            await viewModel.awaitPendingImageWork()
        })

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "甲乙\n\n![00:01 a.png](\(linkBase).assets/img-01.png)"
        )
        XCTAssertEqual(viewModel.transcriptText, "甲乙")
    }

    func testAnalyzerStringOnlyTranscriberKeepsSingleBlockPlacement() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("极速引擎终稿"))
        let sources = try makeSourceImages(["a.png"])
        let viewModel = try await runRecordingToCompletion(analyzerPass: analyzerPass, beforeStop: { viewModel in
            viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
            await viewModel.awaitPendingImageWork()
        })

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "极速引擎终稿\n\n![00:01 a.png](\(linkBase).assets/img-01.png)"
        )
        XCTAssertEqual(analyzerPass.transcribeCallCount, 1)
    }

    // MARK: - auto 模式终稿路由（语言=「自动」，2026-08-02）

    /// auto 模式录到完成：注入 auto 终稿上下文（transcriberForLocale 记录收到的 locale）。
    private func runAutoRecordingToCompletion(
        transcriber: MockAnalyzerFinalPassTranscribing?,
        installed: Set<String> = ["zh-CN", "en-US", "ja-JP", "ko-KR"],
        recognizer: @escaping ([Float]) -> String? = { _ in "本地终稿" },
        onLocaleRequested: ((String) -> Void)? = nil,
        onInstallRequested: ((String) -> Void)? = nil
    ) async throws -> RecordingTranscriptionViewModel {
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        mockFinalRecognizer.recognizeResultProvider = recognizer
        let viewModel = makeViewModel(
            analyzerAutoFinalPassProvider: {
                AnalyzerAutoFinalPassContext(
                    transcriberForLocale: { locale in
                        onLocaleRequested?(locale)
                        return transcriber
                    },
                    installedLocales: { installed },
                    requestAssetInstall: onInstallRequested
                )
            }
        )
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.stop()
        try await waitUntil("recording completes") { viewModel.state == .completed }
        return viewModel
    }

    func testAutoFinalPass_singleLanguage_routesLocaleAndReplacesTranscript() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("极速引擎终稿"))
        var requestedLocales: [String] = []
        let viewModel = try await runAutoRecordingToCompletion(
            transcriber: analyzerPass,
            onLocaleRequested: { requestedLocales.append($0) }
        )

        XCTAssertEqual(requestedLocales, ["zh-CN"], "本地终稿为中文 → 路由 zh-CN")
        XCTAssertEqual(viewModel.transcriptText, "极速引擎终稿")
        XCTAssertEqual(analyzerPass.transcribeCallCount, 1)
        XCTAssertNil(viewModel.engineNote)
    }

    func testAutoFinalPass_mixedSpeech_keepsLocalTranscriptWithNote() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("不应出现"))
        let mixed = "我们今天讨论了三个重要问题都解决了ありがとうございます"
        let viewModel = try await runAutoRecordingToCompletion(
            transcriber: analyzerPass,
            recognizer: { _ in mixed }
        )

        XCTAssertEqual(analyzerPass.transcribeCallCount, 0, "混说恒本地引擎")
        XCTAssertEqual(viewModel.transcriptText, mixed)
        XCTAssertNotNil(viewModel.engineNote, "混说保留本地终稿需注记")
    }

    func testAutoFinalPass_transcriberThrows_fallsBackWithNote() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.failure)
        let viewModel = try await runAutoRecordingToCompletion(transcriber: analyzerPass)

        XCTAssertEqual(viewModel.transcriptText, "本地终稿", "SA 失败必须回退本地终稿，绝不丢文稿")
        XCTAssertEqual(analyzerPass.transcribeCallCount, 1)
        XCTAssertNotNil(viewModel.engineNote)
    }

    func testAutoFinalPass_targetNotInstalled_keepsLocalSilently_andRequestsInstall() async throws {
        let analyzerPass = MockAnalyzerFinalPassTranscribing(.success("不应出现"))
        var installRequests: [String] = []
        let viewModel = try await runAutoRecordingToCompletion(
            transcriber: analyzerPass,
            installed: ["en-US"], // zh-CN 未安装
            onInstallRequested: { installRequests.append($0) }
        )

        XCTAssertEqual(analyzerPass.transcribeCallCount, 0)
        XCTAssertEqual(viewModel.transcriptText, "本地终稿")
        XCTAssertNil(viewModel.engineNote, "未安装静默保留本地，不打扰")
        XCTAssertEqual(installRequests, ["zh-CN"], "缺失语言按需触发后台下载")
    }

    func testDiarizationDisabledNeverInvokesDiarizer() async throws {
        let diarizer = MockDiarizer()
        diarizer.segmentsToReturn = [SpeakerSegment(start: 0, end: 1, speaker: 0)]
        let (viewModel, _) = try await runRecordingToCompletion(
            diarizer: diarizer, diarizationEnabled: false,
            recognizer: { _ in "原文全部" }
        )

        XCTAssertEqual(viewModel.transcriptText, "原文全部")
        XCTAssertEqual(diarizer.diarizeCallCount, 0)
    }

    // MARK: - 音频来源（麦克风 / 系统声音 / 混合）

    func testStartUsesRecorderFromFactoryForSelectedSource() async throws {
        let systemRecorder = MockAudioRecorder()
        let micRecorder = mockRecorder!
        var requestedSources: [RecordingAudioSource] = []
        let viewModel = makeViewModel(recorderFactory: { source in
            requestedSources.append(source)
            return source == .microphone ? micRecorder : systemRecorder
        })

        viewModel.setAudioSource(.system, persist: false)
        XCTAssertEqual(viewModel.audioSource, .system)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        XCTAssertEqual(requestedSources, [.system], "start() 必须按当前来源向工厂要本次会话的 recorder")
        XCTAssertEqual(systemRecorder.startCallCount, 1)
        XCTAssertEqual(micRecorder.startCallCount, 0, "选了系统声音就不该启动麦克风实例")

        viewModel.cancel()
        XCTAssertEqual(systemRecorder.stopCallCount, 1, "会话内的 stop/cancel 操作的是工厂产物")
    }

    func testSetAudioSourceIgnoredWhileRecording() async throws {
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        viewModel.setAudioSource(.mixed, persist: false)
        XCTAssertEqual(viewModel.audioSource, .microphone, "录音中改来源必须被忽略（取消→改→重录）")

        viewModel.cancel()
    }

    func testSourceChangedInSettingsAppliesToNextRecordingOnly() async throws {
        var requestedSources: [RecordingAudioSource] = []
        let recorder = mockRecorder!
        let viewModel = makeViewModel(recorderFactory: { source in
            requestedSources.append(source)
            return recorder
        })
        viewModel.setAudioSource(.microphone, persist: false)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        // 录音中在设置页改（直接发通知，不写真实偏好）
        NotificationCenter.default.post(
            name: RecordingAudioSourceStore.didChangeNotification, object: RecordingAudioSource.system.rawValue
        )
        XCTAssertEqual(viewModel.displayedAudioSource, .microphone, "本场还在录麦克风，窗口不能显示成别的")

        viewModel.cancel()
        XCTAssertEqual(viewModel.displayedAudioSource, .system)
        try await waitUntil("can restart") { viewModel.canStart }
        viewModel.start()
        try await waitUntil("second recording starts") { viewModel.state == .recording }
        XCTAssertEqual(requestedSources, [.microphone, .system])
        XCTAssertEqual(viewModel.displayedAudioSource, .system)

        viewModel.cancel()
    }

    func testInjectedRecorderDisablesSourceFactory() async throws {
        // DI 红线：注入了具体 recorder（未注入工厂）时来源选择失效，既有 VM 测试因此保持密闭
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.system, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        XCTAssertEqual(mockRecorder.startCallCount, 1, "注入具体 recorder 时恒用该实例，不建真的 tap")
        viewModel.cancel()
    }

    func testSystemAudioSilenceWarningWiredAndResetOnStop() async throws {
        let systemRecorder = MockAudioRecorder()
        systemRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "系统声音终稿"
        let viewModel = makeViewModel(recorderFactory: { _ in systemRecorder })

        viewModel.setAudioSource(.system, persist: false)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        XCTAssertNotNil(systemRecorder.onSystemAudioSilenceChange, "start() 必须把静音上报接到 VM")
        XCTAssertFalse(viewModel.systemAudioSilenceWarning)

        systemRecorder.onSystemAudioSilenceChange?(true)
        try await waitUntil("silence warning appears") { viewModel.systemAudioSilenceWarning }

        systemRecorder.onSystemAudioSilenceChange?(false)
        try await waitUntil("silence warning clears") { !viewModel.systemAudioSilenceWarning }

        systemRecorder.onSystemAudioSilenceChange?(true)
        try await waitUntil("silence warning appears again") { viewModel.systemAudioSilenceWarning }

        viewModel.stop()
        XCTAssertFalse(viewModel.systemAudioSilenceWarning, "stop 收尾必须把告警置回")
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
    }

    /// 只录麦克风、录到一半拔掉设备：一个样本都不来，各路自己的检测都没得数，也要亮提醒；声音回来就撤。
    func testNoSamplesWhileRecording_warns_andClears() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        let viewModel = makeViewModel()
        viewModel.noSamplesLimit = 0.4
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertNil(viewModel.micZeroWarning)
        try await waitUntil("warning appears", timeout: 5) { viewModel.micZeroWarning != nil }
        XCTAssertFalse(viewModel.systemAudioSilenceWarning)

        mockRecorder.onSamplesCaptured?([0.1])
        try await waitUntil("warning clears", timeout: 5) { viewModel.micZeroWarning == nil }
        viewModel.cancel()
    }

    /// 提醒亮了以后先暂停、调好设备再继续：声音回来，提醒照样要撤。
    func testNoSamples_warningThenPauseResume_stillClears() async throws {
        for source in [RecordingAudioSource.microphone, .system] {
            let recorder = MockAudioRecorder()
            let viewModel = makeViewModel(recorderFactory: { _ in recorder })
            viewModel.noSamplesLimit = 0.4
            viewModel.setAudioSource(source, persist: false)
            viewModel.start()
            try await waitUntil("recording starts") { viewModel.state == .recording }
            let isWarning = { viewModel.micZeroWarning != nil || viewModel.systemAudioSilenceWarning }
            try await waitUntil("warning appears", timeout: 5) { isWarning() }
            viewModel.pause()
            XCTAssertTrue(isWarning())
            viewModel.resume()
            recorder.onSamplesCaptured?([0.1])
            try await waitUntil("warning clears", timeout: 5) { !isWarning() }
            viewModel.cancel()
        }
    }

    /// 全零检测先亮的提醒由它自己撤：样本又来了不等于有声音，这里不能替它撤掉。
    func testNoSamples_doesNotTakeOverExistingWarning() async throws {
        let viewModel = makeViewModel()
        viewModel.noSamplesLimit = 0.4
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("detector warns") { viewModel.micZeroWarning != nil }
        try await Task.sleep(nanoseconds: 800_000_000)
        mockRecorder.onSamplesCaptured?([0, 0])
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(viewModel.micZeroWarning)
        viewModel.cancel()
    }

    func testNoSamples_systemOnly_warnsAboutSystemAudio() async throws {
        let systemRecorder = MockAudioRecorder()
        let viewModel = makeViewModel(recorderFactory: { _ in systemRecorder })
        viewModel.noSamplesLimit = 0.4
        viewModel.setAudioSource(.system, persist: false)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        try await waitUntil("warning appears", timeout: 5) { viewModel.systemAudioSilenceWarning }
        XCTAssertNil(viewModel.micZeroWarning)
        viewModel.cancel()
    }

    /// 暂停时本来就没有样本，不算断；继续以后重新数。
    func testNoSamples_whilePaused_isNotReported() async throws {
        let viewModel = makeViewModel()
        viewModel.noSamplesLimit = 0.6
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.pause()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(viewModel.micZeroWarning)
        viewModel.resume()
        XCTAssertNil(viewModel.micZeroWarning)
        try await waitUntil("counts again after resume", timeout: 5) { viewModel.micZeroWarning != nil }
        viewModel.cancel()
    }

    func testLateSilenceReportAfterStopIsIgnored() async throws {
        // 回调要跨队列 hop 回主线程，可能在 stop() 清零之后才落地；
        // 若不挡住，黄条会被重新点亮且再没有样本能让它消退（下一场麦克风模式整场误报）。
        let systemRecorder = MockAudioRecorder()
        systemRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "系统声音终稿"
        let viewModel = makeViewModel(recorderFactory: { _ in systemRecorder })

        viewModel.setAudioSource(.system, persist: false)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        // 抓住接线时的闭包，模拟「已在飞行中、stop 之后才落地」的那一发
        let lateReport = try XCTUnwrap(systemRecorder.onSystemAudioSilenceChange)

        viewModel.stop()
        XCTAssertNil(systemRecorder.onSystemAudioSilenceChange, "stop 必须解除旧 recorder 的静音上报接线")

        lateReport(true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(viewModel.systemAudioSilenceWarning, "stop 之后迟到的上报不得把黄条重新点亮")

        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
        XCTAssertFalse(viewModel.systemAudioSilenceWarning)
    }

    func testSilenceReportingDetachedOnCancel() async throws {
        let systemRecorder = MockAudioRecorder()
        let viewModel = makeViewModel(recorderFactory: { _ in systemRecorder })

        viewModel.setAudioSource(.system, persist: false)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        let lateReport = try XCTUnwrap(systemRecorder.onSystemAudioSilenceChange)
        viewModel.cancel()
        XCTAssertNil(systemRecorder.onSystemAudioSilenceChange, "cancel 也要解除接线")

        lateReport(true)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(viewModel.systemAudioSilenceWarning, "取消后迟到的上报同样要被挡住")
    }

    // MARK: - 麦克风数字全零（录音窗）
    // 自愈缝已在 setUp 指向测试专用 defaults；会触发重启的用例一律用 expectation 接住 selfHealRelaunch。

    /// 一次性读出重启前写下的「自动重新开录」标记。
    private func consumeAutoRestartMarker() -> RecordingAudioSource? {
        RecordingAutoRestartStore.consume(now: Date(), defaults: selfHealDefaults)
    }

    private func wavFilesInTempDir() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: tempDir.path).filter { $0.hasSuffix(".wav") }
    }

    func testMicZeroAtStart_discardsEmptyRecordingAndRelaunchesWithSameSource() async throws {
        mockRecorder.samplesToEmitOnStart = [[0, 0, 0]]
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)
        let relaunched = expectation(description: "relaunch called")
        appState.selfHealRelaunch = { relaunched.fulfill() }

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertNotNil(mockRecorder.onMicDigitalZeroChange, "start() 必须把麦克风全零上报接到 VM")

        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        try await waitUntil("empty recording discarded") { viewModel.state == .cancelled }

        XCTAssertEqual(viewModel.statusMessage, L("recording.micZero.autoRelaunching"))
        XCTAssertNil(viewModel.micZeroWarning)
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        XCTAssertTrue(appState.pendingSelfHeal)
        XCTAssertEqual(appState.pendingRecordingRestartSource, .microphone)
        XCTAssertNil(mockRecorder.onMicDigitalZeroChange, "cancel 要解除全零上报接线")
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(contents.isEmpty, "空录音的预备输出要删干净：\(contents)")

        await fulfillment(of: [relaunched], timeout: 4)
        XCTAssertNotNil(AudioSelfHealStore.loadLastRelaunchAt(defaults: selfHealDefaults))
        XCTAssertEqual(consumeAutoRestartMarker(), .microphone, "重启标记带上本场来源")
    }

    func testMicZeroAtStart_throttled_keepsRecordingWithManualRestartWarning() async throws {
        AudioSelfHealStore.saveLastRelaunchAt(Date().addingTimeInterval(-10), defaults: selfHealDefaults)
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)
        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        try await waitUntil("manual restart warning") { viewModel.micZeroWarning == .manualRestart }
        XCTAssertEqual(viewModel.state, .recording, "节流期内不丢弃、继续录")
        XCTAssertFalse(appState.pendingSelfHeal)
        XCTAssertEqual(try wavFilesInTempDir().count, 1, "节流时绝不删录音")

        // 节流期内：中途全零同样只能提示手动重启；点修复也不停录
        mockRecorder.onMicDigitalZeroChange?(.cleared)
        try await waitUntil("warning clears") { viewModel.micZeroWarning == nil }
        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("manual restart warning again") { viewModel.micZeroWarning == .manualRestart }
        viewModel.repairMicAndRestartRecording()
        XCTAssertEqual(viewModel.state, .recording)
        XCTAssertEqual(viewModel.micZeroWarning, .manualRestart)

        await fulfillment(of: [mustNotRelaunch], timeout: 2)
        viewModel.cancel()
    }

    func testMicZeroMidSession_repairSavesFirstThenRelaunchesWithSameSource() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "全零之前的内容"
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }

        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("repairable warning") { viewModel.micZeroWarning == .repairable }
        XCTAssertEqual(viewModel.state, .recording, "麦克风之前有声：绝不自动丢弃")
        XCTAssertFalse(appState.pendingSelfHeal)

        mockRecorder.onMicDigitalZeroChange?(.cleared)
        try await waitUntil("warning clears") { viewModel.micZeroWarning == nil }

        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("repairable warning again") { viewModel.micZeroWarning == .repairable }

        let relaunched = expectation(description: "relaunch after successful save")
        appState.selfHealRelaunch = { relaunched.fulfill() }
        viewModel.repairMicAndRestartRecording()

        XCTAssertEqual(viewModel.state, .finishing)
        XCTAssertEqual(viewModel.statusMessage, L("recording.micZero.savingThenRelaunch"))
        XCTAssertNil(viewModel.micZeroWarning)
        XCTAssertFalse(appState.pendingSelfHeal, "点击时不登记重启：只有保存成功才登记")

        try await waitUntil("recording saved") { viewModel.state == .completed }
        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try String(contentsOf: output.textURL), "全零之前的内容")
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.audioURL.path))

        await fulfillment(of: [relaunched], timeout: 4)
        XCTAssertEqual(consumeAutoRestartMarker(), .microphone)
    }

    func testRepairWhenSaveFails_keepsAudioAndNeverRelaunches() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)
        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("repairable warning") { viewModel.micZeroWarning == .repairable }

        // 输出目录改成只读：.wav 句柄早已打开、照常写完；.md 落盘失败
        let fileManager = FileManager.default
        try fileManager.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tempDir.path)
        defer { try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempDir.path) }

        viewModel.repairMicAndRestartRecording()
        try await waitUntil("save fails") {
            if case .failed = viewModel.state { return true }
            return false
        }

        guard case .failed(let message) = viewModel.state else { return XCTFail("应为保存失败") }
        XCTAssertTrue(message.hasPrefix(L("recording.error.saveFailed", "")), message)
        XCTAssertFalse(appState.pendingSelfHeal, "保存失败绝不登记重启")
        XCTAssertNil(appState.pendingRecordingRestartSource)
        XCTAssertFalse(appState.isRecordingTranscriptionInProgress)
        let wavs = try wavFilesInTempDir()
        XCTAssertEqual(wavs.count, 1, "已落盘音频必须保留")
        let samples = try XCTUnwrap(
            WAVSampleFileWriter.readFloat32Samples(from: tempDir.appendingPathComponent(wavs[0]))
        )
        XCTAssertEqual(samples, [Float(0.1), Float(0.2), Float(0.3)])

        await fulfillment(of: [mustNotRelaunch], timeout: 2.5)
        XCTAssertNil(selfHealDefaults.object(forKey: RecordingAutoRestartStore.Keys.marker))
    }

    func testMixedSource_systemAlreadyHasContent_micZeroAtStartNeverDiscards() async throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip("系统声音一路需要 macOS 14.4+") }
        // 走真的 CompositeAudioRecorder：系统一路先录到会议内容，麦克风一路随后报「开头即全零」
        let micRecorder = MockAudioRecorder()
        let systemRecorder = MockAudioRecorder()
        systemRecorder.samplesToEmitOnStart = [[0.2, -0.2, 0.2]]
        let composite = CompositeAudioRecorder(micRecorder: micRecorder, systemRecorder: systemRecorder)
        let viewModel = makeViewModel(recorderFactory: { _ in composite })
        viewModel.setAudioSource(.mixed, persist: false)
        let mustNotRelaunch = expectation(description: "relaunch must not happen")
        mustNotRelaunch.isInverted = true
        appState.selfHealRelaunch = { mustNotRelaunch.fulfill() }

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertNotNil(composite.onMicDigitalZeroChange, "混合模式同样要接线")

        micRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        try await waitUntil("repairable warning") { viewModel.micZeroWarning == .repairable }

        XCTAssertEqual(viewModel.state, .recording, "系统一路已有内容：绝不自动丢弃")
        XCTAssertFalse(appState.pendingSelfHeal)
        XCTAssertEqual(try wavFilesInTempDir().count, 1, "预备输出必须还在")

        await fulfillment(of: [mustNotRelaunch], timeout: 2)
        viewModel.cancel()
    }

    func testMicZeroWhilePaused_onlyWarnsNeverDiscards() async throws {
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.pause()

        mockRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: true))
        try await waitUntil("warning while paused") { viewModel.micZeroWarning == .repairable }
        XCTAssertEqual(viewModel.state, .paused, "只有录音中才自动丢弃")
        XCTAssertFalse(appState.pendingSelfHeal)

        viewModel.cancel()
    }

    func testLateMicZeroReportAfterStopIsIgnoredAndDetached() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        let lateReport = try XCTUnwrap(mockRecorder.onMicDigitalZeroChange)

        viewModel.stop()
        XCTAssertNil(mockRecorder.onMicDigitalZeroChange, "stop 必须解除全零上报接线")

        lateReport(.detected(neverHadSignal: true))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(viewModel.micZeroWarning, "stop 之后迟到的上报不得点亮告警")
        XCTAssertFalse(appState.pendingSelfHeal, "stop 之后迟到的上报不得触发自愈")

        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
        XCTAssertNil(viewModel.micZeroWarning)
    }

    func testLateMicZeroReportAfterCancelIsIgnoredAndDetached() async throws {
        let viewModel = makeViewModel()
        viewModel.setAudioSource(.microphone, persist: false)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        let lateReport = try XCTUnwrap(mockRecorder.onMicDigitalZeroChange)

        viewModel.cancel()
        XCTAssertNil(mockRecorder.onMicDigitalZeroChange, "cancel 也要解除接线")

        lateReport(.detected(neverHadSignal: true))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(viewModel.micZeroWarning)
        XCTAssertNil(viewModel.statusMessage)
        XCTAssertEqual(viewModel.state, .cancelled)
        XCTAssertFalse(appState.pendingSelfHeal)
    }

    func testMicZeroReportingDetachedOnFail() async throws {
        mockFinalRecognizer.isReady = false
        let viewModel = makeViewModel()

        viewModel.start()
        XCTAssertNotNil(mockRecorder.onMicDigitalZeroChange)
        try await waitUntil("model load failure") {
            if case .failed = viewModel.state { return true }
            return false
        }
        XCTAssertNil(mockRecorder.onMicDigitalZeroChange, "fail 也要解除接线")
        XCTAssertNil(viewModel.micZeroWarning)
    }

    func testStartAfterSelfHeal_usesGivenSourceAndShowsNote() async throws {
        var requestedSources: [RecordingAudioSource] = []
        let micRecorder = mockRecorder!
        let viewModel = makeViewModel(recorderFactory: { source in
            requestedSources.append(source)
            return micRecorder
        })
        viewModel.setAudioSource(.microphone, persist: false)

        let preferred = viewModel.audioSource
        viewModel.startAfterSelfHeal(source: .system)

        XCTAssertEqual(viewModel.displayedAudioSource, .system, "接着录的这一场用重启前的来源")
        XCTAssertEqual(viewModel.audioSource, preferred, "下一场回到用户设置的来源")
        XCTAssertEqual(requestedSources, [.system], "按重启前的同一来源开录")
        XCTAssertEqual(viewModel.selfHealNote, L("recording.note.micAutoRepaired"))
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertEqual(viewModel.selfHealNote, L("recording.note.micAutoRepaired"))

        // 再次全零时「已自动修复」不能和告警同时挂着
        micRecorder.onMicDigitalZeroChange?(.detected(neverHadSignal: false))
        try await waitUntil("repairable warning") { viewModel.micZeroWarning == .repairable }
        XCTAssertNil(viewModel.selfHealNote)

        viewModel.cancel()
        viewModel.start()
        XCTAssertNil(viewModel.selfHealNote, "普通 start 不带说明")
        XCTAssertEqual(requestedSources, [.system, preferred], "下一场按用户设置的来源录")
        viewModel.cancel()
    }

    func testStartAfterSelfHeal_rejectedStart_showsNoNote() {
        XCTAssertNil(appState.beginFileTranscription())
        let viewModel = makeViewModel()

        viewModel.startAfterSelfHeal(source: .microphone)

        XCTAssertEqual(viewModel.state, .idle)
        XCTAssertNil(viewModel.selfHealNote, "没真开录就不能显示「已自动修复」")
        XCTAssertEqual(viewModel.statusMessage, L("appState.error.fileTranscribingBusy"))
        appState.endFileTranscription()
    }

    // MARK: - 录音中改文件名

    func testFileNameDraftRenamesOutputsAndHistoryTitle() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        // 单测宿主会开真实 HistoryStore：元数据只收进内存数组，绝不写库
        var metadata: [TranscriptionMetadata] = []
        let viewModel = makeViewModel(metadataRecorder: { _, meta in metadata.append(meta) })

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        let contents = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        XCTAssertEqual(contents, ["周会.md", "周会.wav"], "时间戳文件与 .inprogress 侧车都不该残留：\(contents)")
        XCTAssertEqual(output.textURL.lastPathComponent, "周会.md")
        XCTAssertEqual(output.audioURL.lastPathComponent, "周会.wav")

        let meta = try XCTUnwrap(metadata.first)
        XCTAssertEqual(meta.title, "周会")
        XCTAssertEqual(meta.audioPath, output.audioURL.path)
        XCTAssertEqual(meta.markdownPath, output.textURL.path)

        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: output.audioURL))
        XCTAssertEqual(samples, [Float(0.1), Float(0.2), Float(0.3)])
        XCTAssertNil(viewModel.fileNameNote)
    }

    func testBlankFileNameDraftKeepsDefaultTimestampName() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = "   "
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertTrue(
            output.textURL.deletingPathExtension().lastPathComponent.hasPrefix("VowKy Recording "),
            output.textURL.lastPathComponent
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.audioURL.path))
    }

    func testFileNameDraftIsSanitizedBeforeRename() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = " a/b:c.md "
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(output.textURL.lastPathComponent, "a-b-c.md")
        XCTAssertEqual(output.audioURL.lastPathComponent, "a-b-c.wav")
    }

    func testFileNameDraftCollisionGetsSuffix() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        try "old".write(to: tempDir.appendingPathComponent("周会.md"), atomically: true, encoding: .utf8)
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(output.textURL.lastPathComponent, "周会-2.md")
        XCTAssertEqual(output.audioURL.lastPathComponent, "周会-2.wav")
        XCTAssertEqual(try String(contentsOf: tempDir.appendingPathComponent("周会.md")), "old")
    }

    func testFileNameDraftResetsOnRestart() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        viewModel.start()
        XCTAssertEqual(viewModel.fileNameDraft, "")
        XCTAssertNil(viewModel.fileNameNote)
        try await waitUntil("second recording starts") { viewModel.state == .recording }
        let base = try XCTUnwrap(viewModel.preparedBaseName)
        XCTAssertTrue(base.hasPrefix("VowKy Recording "), base)

        viewModel.cancel()
    }

    func testCancelWithFileNameDraftLeavesNoFiles() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = "周会"
        viewModel.cancel()

        XCTAssertEqual(viewModel.state, .cancelled)
        XCTAssertNil(viewModel.preparedBaseName)
        let contents = try await outputDirectoryContentsAfterCancel()
        XCTAssertTrue(contents.isEmpty, "取消不改名、只删时间戳文件：\(contents)")
    }

    func testSubtitleLogFollowsRenamedBase() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "最终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        // 注入必须在进入 recording 之后——start() 会 reset 记录器
        viewModel.subtitleDisplayRecorder.record(
            TranscriptParagraph(id: "p-0", text: "第一句字幕。", isPartial: true, translation: .pending),
            isNewSentence: true, at: 2.0
        )
        viewModel.fileNameDraft = "字幕会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(output.textURL.lastPathComponent, "字幕会.md")
        let logURL = SubtitleDisplayRecorder.outputURL(for: output.textURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path), "实录文件应跟着新基名走")
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(
            contents.contains { $0.hasPrefix("VowKy Recording ") },
            "改名后不该有时间戳名残留：\(contents)"
        )
    }

    /// 改名失败（wav 完好、仅 move 抛错）时：沿用默认名保存，录音一字节不丢。
    func testRenameFailureKeepsOriginalAudioAndDefaultName() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        var metadata: [TranscriptionMetadata] = []
        let viewModel = makeViewModel(
            metadataRecorder: { _, meta in metadata.append(meta) },
            outputStore: RecordingTranscriptionOutputStore(
                outputDirectory: tempDir,
                fileManager: MoveFailingFileManager()
            )
        )

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        XCTAssertNotNil(viewModel.fileNameNote)
        let output = try XCTUnwrap(viewModel.output)
        let audioBase = output.audioURL.deletingPathExtension().lastPathComponent
        let textBase = output.textURL.deletingPathExtension().lastPathComponent
        XCTAssertTrue(audioBase.hasPrefix("VowKy Recording "), audioBase)
        XCTAssertTrue(textBase.hasPrefix("VowKy Recording "), textBase)
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.textURL.path))

        let samples = try XCTUnwrap(WAVSampleFileWriter.readFloat32Samples(from: output.audioURL))
        XCTAssertEqual(samples, [Float(0.1), Float(0.2), Float(0.3)], "改名失败绝不能丢录音")
        XCTAssertEqual(try String(contentsOf: output.textURL), "终稿")

        let meta = try XCTUnwrap(metadata.first)
        XCTAssertEqual(meta.title, textBase)
        XCTAssertEqual(meta.audioPath, output.audioURL.path)
        XCTAssertEqual(meta.markdownPath, output.textURL.path)

        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(contents.contains { $0.hasPrefix("周会") }, "改名失败后不该留下半个新名字：\(contents)")
    }

    /// 异常场景（音频已缺失）：只证明完成路径不崩、有提示，不作为「保存成功」的依据。
    func testRenameSkippedWhenAudioMissingStillCompletes() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        let wavName = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
                .first { $0.hasSuffix(".wav") }
        )
        try FileManager.default.removeItem(at: tempDir.appendingPathComponent(wavName))
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        XCTAssertNotNil(viewModel.fileNameNote)
        let output = try XCTUnwrap(viewModel.output)
        XCTAssertTrue(
            output.textURL.deletingPathExtension().lastPathComponent.hasPrefix("VowKy Recording "),
            output.textURL.lastPathComponent
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: output.textURL.path))
    }

    func testCanEditFileNameOnlyWhileActive() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let viewModel = makeViewModel()

        XCTAssertFalse(viewModel.canEditFileName)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertTrue(viewModel.canEditFileName)

        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
        XCTAssertFalse(viewModel.canEditFileName)
    }

    // MARK: - 录音中插入图片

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

    func testInsertImagesCopiesIntoAssetsAndAnchors() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        XCTAssertTrue(viewModel.canInsertImages)
        viewModel.insertImages(urls: sources, anchorSeconds: 3, displaySeconds: 3)
        await viewModel.awaitPendingImageWork()

        let base = try XCTUnwrap(viewModel.preparedBaseName)
        let assets = tempDir.appendingPathComponent("\(base).assets", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-01.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-02.png").path))
        XCTAssertEqual(viewModel.insertedImages.map(\.anchorSeconds), [3, 3])
        XCTAssertEqual(viewModel.insertedImages.map(\.sequence), [1, 2])
        XCTAssertEqual(viewModel.insertedImages.map(\.originalName), ["a.png", "b.png"])
        XCTAssertEqual(viewModel.imageThumbnails.count, 2)
        XCTAssertNil(viewModel.imageNote)

        viewModel.cancel()
    }

    func testCompleteWritesImageMarkdownAndKeepsTranscriptPure() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿纯文本"
        let sources = try makeSourceImages(["a.png", "b.png"])
        var recordedResults: [String] = []
        var metadataTexts: [String] = []
        let viewModel = makeViewModel(
            resultRecorder: { recordedResults.append($0) },
            metadataRecorder: { text, _ in metadataTexts.append(text) }
        )

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources, anchorSeconds: 3, displaySeconds: 3)
        await viewModel.awaitPendingImageWork()
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        // 单块（短录音）→ 图片在整稿之后
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "终稿纯文本\n\n![00:03 a.png](\(linkBase).assets/img-01.png)\n\n![00:03 b.png](\(linkBase).assets/img-02.png)"
        )
        XCTAssertEqual(viewModel.transcriptText, "终稿纯文本")
        XCTAssertEqual(recordedResults, ["终稿纯文本"])
        XCTAssertEqual(metadataTexts, ["终稿纯文本"])
        XCTAssertEqual(output.characterCount, "终稿纯文本".count)
        XCTAssertEqual(viewModel.lastFinalSegments.map(\.text), ["终稿纯文本"])
        // 完成态缩略图条继续显示
        XCTAssertEqual(viewModel.insertedImages.count, 2)
        XCTAssertFalse(viewModel.canInsertImages)
    }

    func testRenameMovesAssetsAndLinksUseNewBase() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        viewModel.fileNameDraft = "周会"
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let contents = Set(try FileManager.default.contentsOfDirectory(atPath: tempDir.path))
        XCTAssertEqual(contents, ["周会.md", "周会.wav", "周会.assets"], "时间戳名不该残留：\(contents)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tempDir.appendingPathComponent("周会.assets/img-01.png").path
        ))
        let markdown = try String(contentsOf: tempDir.appendingPathComponent("周会.md"))
        XCTAssertTrue(markdown.contains("](周会.assets/img-01.png)"), markdown)
        XCTAssertNil(viewModel.fileNameNote)
    }

    func testCancelDeletesInsertedImages() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources, anchorSeconds: 0.5, displaySeconds: 0.5)
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.count, 2)

        viewModel.cancel()

        let contents = try await outputDirectoryContentsAfterCancel()
        XCTAssertTrue(contents.isEmpty, "取消后 .assets 目录不该残留：\(contents)")
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertTrue(viewModel.imageThumbnails.isEmpty)
    }

    func testRemoveInsertedImageDeletesFileAndEmptyDir() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let sources = try makeSourceImages(["a.png", "b.png"])
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        let base = try XCTUnwrap(viewModel.preparedBaseName)
        let assets = tempDir.appendingPathComponent("\(base).assets", isDirectory: true)
        let first = viewModel.insertedImages[0]
        let second = viewModel.insertedImages[1]

        viewModel.removeInsertedImage(first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-01.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-02.png").path))
        XCTAssertEqual(viewModel.insertedImages, [second])
        XCTAssertNil(viewModel.imageThumbnails[first.id])

        viewModel.removeInsertedImage(second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.path), "目录空了应一并删除")
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertTrue(viewModel.imageThumbnails.isEmpty)

        // 序号不回收：再插一张仍是 img-03
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 2, displaySeconds: 2)
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.map(\.fileName), ["img-03.png"])

        viewModel.cancel()
    }

    func testResumeSeamShiftsAudioTimeline() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2]]
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.pause()
        viewModel.resume()

        // 每次 resume 注入 0.4 s 接缝静音：WAV 时间轴比窗口时钟多 0.4 s
        XCTAssertEqual(viewModel.audioTimelineSeconds - viewModel.elapsedSeconds, 0.4, accuracy: 0.05)

        viewModel.cancel()
    }

    func testStartResetsInsertedImages() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "终稿"
        let sources = try makeSourceImages(["a.png"])
        let missing = tempDir.appendingPathComponent("does-not-exist.png")
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources + [missing], anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        XCTAssertNotNil(viewModel.imageNote)
        viewModel.stop()
        try await waitUntil("first recording completes") { viewModel.state == .completed }
        XCTAssertEqual(viewModel.insertedImages.count, 1)

        viewModel.start()
        try await waitUntil("second recording starts") { viewModel.state == .recording }
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertTrue(viewModel.imageThumbnails.isEmpty)
        XCTAssertNil(viewModel.imageNote)

        viewModel.cancel()
    }

    func testDiarizedCompletePlacesImageBetweenSpeakers() async throws {
        let diarizer = MockDiarizer()
        diarizer.segmentsToReturn = [
            SpeakerSegment(start: 0, end: 0.8, speaker: 0),
            SpeakerSegment(start: 1.0, end: 1.8, speaker: 4),
        ]
        let sources = try makeSourceImages(["a.png"])
        // 与 testDiarizationPostPassLabelsTranscriptAndMetadata 同形态：
        // padding 后段1 (0,1.0)=16000 样本、段2 (0.8,2.0)=19200 样本；引擎整段调用为 32000
        mockRecorder.samplesToEmitOnStart = [Array(repeating: Float(0.1), count: 32_000)]
        mockFinalRecognizer.recognizeResultProvider = { samples in
            switch samples.count {
            case 16_000: return "甲的话"
            case 19_200: return "乙的话"
            default: return "原文全部"
            }
        }
        let viewModel = makeViewModel(diarizer: diarizer, diarizationEnabled: true)

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: sources, anchorSeconds: 0.5, displaySeconds: 0.5)
        await viewModel.awaitPendingImageWork()
        viewModel.stop()
        try await waitUntil("recording completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        let linkBase = encodedLinkBase(output.textURL)
        let label1 = LL("diarization.speakerLabel", 1)
        let label2 = LL("diarization.speakerLabel", 2)
        XCTAssertEqual(
            try String(contentsOf: output.textURL),
            "\(label1)甲的话\n\n![00:00 a.png](\(linkBase).assets/img-01.png)\n\n\(label2)乙的话"
        )
        let expectedTranscript = SpeakerSegmentComposer.compose([
            .init(speaker: 1, text: "甲的话"),
            .init(speaker: 2, text: "乙的话"),
        ]) { LL("diarization.speakerLabel", $0) }
        XCTAssertEqual(viewModel.transcriptText, expectedTranscript)
    }

    func testImageCopyFailureSetsNoteAndSkips() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("vowky_missing_\(UUID().uuidString).png")
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.insertImages(urls: [missing], anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()

        XCTAssertNotNil(viewModel.imageNote)
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(contents.contains { $0.hasSuffix(".assets") }, "全部失败不该留下空目录：\(contents)")

        viewModel.cancel()
    }

    func testNoImagesLeavesTranscriptByteIdentical() async throws {
        mockRecorder.samplesToEmitOnStart = [[0.1, 0.2, 0.3]]
        mockFinalRecognizer.recognizeResult = "零图片终稿"
        let viewModel = makeViewModel()

        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }

        let output = try XCTUnwrap(viewModel.output)
        XCTAssertEqual(try Data(contentsOf: output.textURL), Data(viewModel.transcriptText.utf8))
        XCTAssertEqual(viewModel.transcriptText, "零图片终稿")
        let contents = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertFalse(contents.contains { $0.hasSuffix(".assets") }, "零图片不建目录：\(contents)")
    }

    // MARK: - 图片后台复制串行链（阶段 2B）

    private func startRecordingWithImages(_ names: [String], imageAssetStore: RecordingImageAssetStore = RecordingImageAssetStore())
        async throws -> (RecordingTranscriptionViewModel, [URL]) {
        mockRecorder.samplesToEmitOnStart = [[0.1]]
        let sources = try makeSourceImages(names)
        let viewModel = makeViewModel(imageAssetStore: imageAssetStore)
        viewModel.start()
        try await waitUntil("recording starts") { viewModel.state == .recording }
        return (viewModel, sources)
    }

    func testInsertImagesCompletesOffMainAndIsAwaitable() async throws {
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png"])
        viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
        XCTAssertEqual(viewModel.pendingImageInsertions, 1, "立即返回：批次在途")
        XCTAssertTrue(viewModel.insertedImages.isEmpty, "尚未登记")
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.count, 2)
        XCTAssertEqual(viewModel.imageThumbnails.count, 2)
        XCTAssertEqual(viewModel.pendingImageInsertions, 0)
        viewModel.cancel()
    }

    func testSequentialInsertsKeepSequenceOrder() async throws {
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png", "c.png"])
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 1, displaySeconds: 1)
        viewModel.insertImages(urls: [sources[1], sources[2]], anchorSeconds: 2, displaySeconds: 2)
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.map(\.fileName), ["img-01.png", "img-02.png", "img-03.png"])
        XCTAssertEqual(viewModel.insertedImages.map(\.sequence), [1, 2, 3])
        XCTAssertEqual(viewModel.insertedImages.map(\.anchorSeconds), [1, 2, 2])
        XCTAssertEqual(viewModel.pendingImageInsertions, 0)
        viewModel.cancel()
    }

    func testCancelWhileImageWorkPendingLeavesNoAssets() async throws {
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png"])
        viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
        viewModel.cancel()
        await viewModel.awaitPendingImageWork()   // cancel() 不清链：在途任务跑完并自清理后才返回
        let contents = try await outputDirectoryContentsAfterCancel()
        XCTAssertEqual(contents, [], "在途批次被取消后不该残留文件/目录")
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertEqual(viewModel.pendingImageInsertions, 0)
    }

    func testStopWaitsForPendingImageWorkBeforeWritingMarkdown() async throws {
        mockFinalRecognizer.recognizeResult = "终稿"
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png"])
        viewModel.fileNameDraft = "会议"
        viewModel.insertImages(urls: sources, anchorSeconds: 1, displaySeconds: 1)
        viewModel.stop()
        try await waitUntil("recording transcription completes") { viewModel.state == .completed }
        let markdown = try String(contentsOf: tempDir.appendingPathComponent("会议.md"))
        for name in ["img-01.png", "img-02.png"] { XCTAssertTrue(markdown.contains("](会议.assets/\(name))"), markdown) }
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: tempDir.path)), ["会议.md", "会议.wav", "会议.assets"])
        XCTAssertEqual(viewModel.insertedImages.count, 2)
    }

    func testRemoveInsertedImageKeepsDirectoryWhileBatchPending() async throws {
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png"])
        let assets = try tempDir.appendingPathComponent("\(XCTUnwrap(viewModel.preparedBaseName)).assets", isDirectory: true)
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        let first = try XCTUnwrap(viewModel.insertedImages.first)
        viewModel.insertImages(urls: [sources[1]], anchorSeconds: 2, displaySeconds: 2)
        viewModel.removeInsertedImage(first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.path), "第 2 批在途时移除不得删目录")
        await viewModel.awaitPendingImageWork()
        XCTAssertTrue(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-02.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: assets.appendingPathComponent("img-01.png").path))
        XCTAssertEqual(viewModel.insertedImages.map(\.fileName), ["img-02.png"])
        viewModel.cancel()
    }

    func testNewSessionDrainsStaleImageWorkBeforePreparingOutput() async throws {
        let gated = GatedFileManager(blocked: ["a.png", "b.png"])
        addTeardownBlock { gated.release("a.png"); gated.release("b.png") }   // 失败时也不留卡死的线程
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "b.png"], imageAssetStore: RecordingImageAssetStore(fileManager: gated))
        try Data("stale-A".utf8).write(to: sources[0])   // 与 b.png 字节不同：证明 B 的 img-01 不是 A 的遗留
        let baseA = try XCTUnwrap(viewModel.preparedBaseName)
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 1, displaySeconds: 1)   // 会话 A：复制卡在闸上 → 取消
        viewModel.cancel()
        viewModel.start()   // 会话 B：同秒立即重开
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(viewModel.preparedBaseName, "A 的在途任务未排空时 B 不得 prepareOutput")
        XCTAssertNotEqual(viewModel.state, .recording)
        gated.release("a.png")
        try await waitUntil("session B starts") { viewModel.state == .recording }
        let baseB = try XCTUnwrap(viewModel.preparedBaseName)
        for base in [baseA, baseB] { XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("\(base).assets/img-01.png").path)) }
        XCTAssertTrue(viewModel.insertedImages.isEmpty)
        XCTAssertEqual(viewModel.pendingImageInsertions, 0)
        viewModel.insertImages(urls: [sources[1]], anchorSeconds: 1, displaySeconds: 1)
        XCTAssertEqual(viewModel.pendingImageInsertions, 1)
        gated.release("b.png")
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.map(\.fileName), ["img-01.png"])
        XCTAssertNil(viewModel.imageNote)
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("\(baseB).assets/img-01.png")), try Data(contentsOf: sources[1]))
        viewModel.cancel()
    }

    func testDrainSurvivesCancelAndRestartWhileWaiting() async throws {
        let gated = GatedFileManager(blocked: ["a.png"])
        addTeardownBlock { gated.release("a.png") }   // 失败时也不留卡死的线程
        let (viewModel, sources) = try await startRecordingWithImages(["a.png", "c.png"], imageAssetStore: RecordingImageAssetStore(fileManager: gated))
        try Data("stale-A".utf8).write(to: sources[0])   // 与 c.png 字节不同：证明 C 的 img-01 不是 A 的遗留
        viewModel.insertImages(urls: [sources[0]], anchorSeconds: 1, displaySeconds: 1)   // 会话 A：复制卡在闸上
        viewModel.cancel()
        viewModel.start()   // 会话 B：卡在排空
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNil(viewModel.preparedBaseName)
        viewModel.cancel()
        viewModel.start()   // 会话 C：同秒重开，B 从未插图；链不清空，C 仍须等 A
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(viewModel.preparedBaseName == nil && viewModel.state != .recording, "A 的在途任务未排空时 C 不得 prepareOutput")
        gated.release("a.png")
        try await waitUntil("session C starts", timeout: 5) { viewModel.state == .recording }
        let imageC = try tempDir.appendingPathComponent("\(XCTUnwrap(viewModel.preparedBaseName)).assets/img-01.png")
        XCTAssertFalse(FileManager.default.fileExists(atPath: imageC.path))
        viewModel.insertImages(urls: [sources[1]], anchorSeconds: 1, displaySeconds: 1)
        await viewModel.awaitPendingImageWork()
        XCTAssertEqual(viewModel.insertedImages.map(\.fileName), ["img-01.png"])
        XCTAssertNil(viewModel.imageNote)
        XCTAssertEqual(try Data(contentsOf: imageC), try Data(contentsOf: sources[1]))
        viewModel.cancel()
    }

    private func makeViewModel(
        resultRecorder: ((String) -> Void)? = nil,
        metadataRecorder: ((String, TranscriptionMetadata) -> Void)? = nil,
        diarizer: SpeakerDiarizing? = nil,
        diarizationEnabled: Bool = false,
        recorderFactory: ((RecordingAudioSource) -> AudioRecorderProtocol)? = nil,
        analyzerFinalPassFactory: (() -> FileTranscribing?)? = nil,
        analyzerAutoFinalPassProvider: (() -> AnalyzerAutoFinalPassContext?)? = nil,
        outputStore: RecordingTranscriptionOutputStore? = nil,
        imageAssetStore: RecordingImageAssetStore = RecordingImageAssetStore()
    ) -> RecordingTranscriptionViewModel {
        RecordingTranscriptionViewModel(
            appState: appState,
            audioRecorder: mockRecorder,
            recorderFactory: recorderFactory,
            finalRecognizer: mockFinalRecognizer,
            outputStore: outputStore ?? RecordingTranscriptionOutputStore(outputDirectory: tempDir),
            resultRecorder: resultRecorder,
            metadataRecorder: metadataRecorder,
            diarizer: diarizer,
            // 注入固定值绕过真实 UserDefaults，测试绝不读写用户偏好
            diarizationEnabledProvider: { diarizationEnabled },
            // 终稿引擎默认钉死本地：默认工厂会读真实 UserDefaults 的引擎设置，测试绝不依赖
            analyzerFinalPassFactory: analyzerFinalPassFactory ?? { nil },
            analyzerAutoFinalPassProvider: analyzerAutoFinalPassProvider ?? { nil },
            imageAssetStore: imageAssetStore
        )
    }

    /// cancel() 返回时界面状态已经复位，但录音引擎是在后台任务里收尾的（关文件、删「.wav.inprogress」标记），
    /// 输出目录要等它收完才空。机器满载时这一步会晚于紧跟着的断言：等到目录空了为止，最多 5 秒，返回最后看到的内容。
    private func outputDirectoryContentsAfterCancel() async throws -> [String] {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
            if contents.isEmpty || Date() >= deadline { return contents }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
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

/// 极速引擎终稿转写器 mock（runAnalyzerFinalPass 注入用）。
private final class MockAnalyzerFinalPassTranscribing: FileTranscribing {
    enum Outcome {
        case success(String)
        case failure
    }

    private let outcome: Outcome
    private(set) var transcribeCallCount = 0
    private(set) var lastURL: URL?

    init(_ outcome: Outcome) {
        self.outcome = outcome
    }

    func transcribe(
        url: URL,
        progress: @escaping @MainActor (FileTranscriptionProgress) -> Void
    ) async throws -> String {
        transcribeCallCount += 1
        lastURL = url
        switch outcome {
        case .success(let text):
            return text
        case .failure:
            throw FileTranscriptionError.noRecognizedText
        }
    }
}

/// 能回带时间块的极速引擎终稿转写器 mock（runAnalyzerFinalPass 的 TimedFileTranscribing 分流用）。
private final class MockTimedAnalyzerFinalPassTranscribing: TimedFileTranscribing {
    private let transcript: TimedTranscript
    private(set) var transcribeTimedCallCount = 0
    private(set) var transcribeCallCount = 0

    init(_ transcript: TimedTranscript) {
        self.transcript = transcript
    }

    func transcribe(
        url: URL,
        progress: @escaping @MainActor (FileTranscriptionProgress) -> Void
    ) async throws -> String {
        transcribeCallCount += 1
        return transcript.text
    }

    func transcribeTimed(
        url: URL,
        progress: @escaping @MainActor (FileTranscriptionProgress) -> Void
    ) async throws -> TimedTranscript {
        transcribeTimedCallCount += 1
        return transcript
    }
}

/// 只让 `moveItem` 失败：wav 完好、仅改名这一步出错，
/// 用来验证「改名失败 → 沿用默认名、绝不丢录音」这条承诺走的是生产同一条 catch 路径。
private final class MoveFailingFileManager: FileManager {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}
