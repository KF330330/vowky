import AppKit
import Combine
import SwiftUI

// MARK: - View Model

/// UserDefaults 键：录音插图（隐藏开关，无 UI）
enum RecordingImageDefaults {
    /// 完成后把图片内嵌进 .md（Bool，缺省 true）
    static let embed = "recording.images.embed"
}

struct RecordingWaveformBand: Equatable {
    let positive: Float
    let negative: Float
}

@MainActor
final class RecordingTranscriptionViewModel: ObservableObject {
    @Published private(set) var state: RecordingTranscriptionState = .idle
    @Published private(set) var transcriptText = ""
    @Published private(set) var output: RecordingTranscriptionOutput?
    @Published private(set) var statusMessage: String?
    @Published private(set) var audioLevel: Float = 0
    /// 波形重绘节流时间戳（主线程访问）
    private var lastWaveformUpdateAt: TimeInterval = 0
    @Published private(set) var waveformBands: [RecordingWaveformBand] = RecordingTranscriptionViewModel.silentWaveformBands
    @Published private(set) var elapsedSeconds: TimeInterval = 0
    /// 失败但音频已落盘时的兜底地址，UI 据此显示「在 Finder 中显示音频」按钮。
    @Published private(set) var recoveredAudioURL: URL?
    /// 应用退出流程中：UI 显示遮罩，willClose 跳过 cancel，避免误删保存中的文件。
    @Published private(set) var isFinalizingForQuit: Bool = false
    @Published private(set) var finalizationProgress: RecordingFinalizationProgress?
    @Published private(set) var finalizationElapsedSeconds: TimeInterval = 0

    // MARK: 翻译

    @Published private(set) var translationConfig: TranslationConfig = TranslationConfigStore.load()
    @Published private(set) var translationCoordinator: TranslationCoordinator?
    private(set) var translationProvider: TranslationProviding?
    /// 最近一次流式更新的快照，供录音中途开启翻译时立即补译
    private var lastStreamingUpdate: StreamingRecognitionUpdate?
    /// 翻译终态落盘订阅：全部段落到达终态后把双语对照写到原文旁的「(双语).md」
    private var bilingualSaveCancellable: AnyCancellable?

    // MARK: 说话人分离

    @Published private(set) var diarizationEnabled: Bool = DiarizationConfigStore.isRecordingEnabled()
    /// 说话人数：0 = 自动估计，≥2 = 强制指定（短句多的对话自动估计易过分裂，已知人数时指定更准）。
    @Published private(set) var diarizationSpeakerCount: Int = DiarizationConfigStore.recordingSpeakerCount()
    /// 分离模型是否在 bundle 里（缺失时开关禁用）。
    let diarizationModelsAvailable = DiarizationModelCatalog.availableInBundle()
    /// finishing 期间的分离子阶段文案（statusText 在 .finishing 时优先显示）。
    @Published private(set) var diarizationPhaseText: String?
    /// 分离失败已降级的注记（完成后显示；下次 start 清空）。
    @Published private(set) var diarizationNote: String?
    /// 极速引擎终稿替换失败、已回退本地引擎终稿的注记（完成后显示；下次 start 清空）。
    @Published private(set) var engineNote: String?
    /// 本次完成的分离说话人数（埋点用；单人/未分离为 0）。
    private var lastDiarizationSpeakerCount = 0
    /// 本次完成的终稿同源段落（分离成功=逐段重识别产物；否则=plain 终稿单段）。
    /// complete() 与「完成态中途开翻译」共用同一数据源，保证翻译管线
    /// 永远吃与落盘同源的无标签文本（transcriptText 分离后是 labeled，绝不能直接喂）。
    /// internal 供单测断言同源不变量。
    private(set) var lastFinalSegments: [TranslationCoordinator.FinalSegment] = []

    // MARK: 文件名

    /// 用户在录音中输入的文件名草稿（不含扩展名）。start() 清空；complete() 时一次性生效。
    /// 会话进行中 VM 绝不回写此值（拼音输入法组字不能被外部赋值打断）。
    @Published var fileNameDraft = ""
    /// 本次会话 prepare 出来的默认基名（时间戳），供输入框占位；无活动会话为 nil。
    @Published private(set) var preparedBaseName: String?
    /// 改名失败注记（完成后显示；下次 start 清空）。
    @Published private(set) var fileNameNote: String?
    /// 录音进行中（loadingModel/recording/paused/finishing）才可编辑；完成/取消/失败/空闲只读。
    var canEditFileName: Bool { isActivelyRecording }

    // MARK: 插入图片

    /// 本次会话已插入的图片（按插入顺序）。start()/cancel() 清空；完成态保留供缩略图条显示。
    @Published private(set) var insertedImages: [RecordingImageAnchor] = []
    /// 缩略图（内存 NSImage，生成后不再访问文件）。
    @Published private(set) var imageThumbnails: [UUID: NSImage] = [:]
    /// 复制失败注记；下次 start 清空。
    @Published private(set) var imageNote: String?
    /// 只有录音中/暂停中可插图（完成、取消、生成终稿期间都不行）。
    var canInsertImages: Bool { state == .recording || state == .paused }
    /// 每次 resume() 注入接缝静音累加的秒数：WAV 时间轴比窗口时钟多出来的部分。
    private var resumeSeamSeconds: TimeInterval = 0
    /// 会话内已分配的图片序号（移除后不回收，复制失败的不占号）。
    private var imageSequence = 0
    private let imageAssetStore: RecordingImageAssetStore
    /// 在途的图片批次数（复制 + 缩略图在后台），视图据此显示小进度指示。
    /// 只属于当前会话：insertImages 加一、同会话任务回落；start()/cancel()/fail() 清零。
    @Published private(set) var pendingImageInsertions = 0
    /// 在途的图片张数（上面那个是批数）。
    private var pendingImageFiles = 0
    /// 图片复制/缩略图串行链：后台执行，按插入顺序串行（序号与阶段 1 一致）；complete 前必须排空
    private var imageWorkChain: Task<Void, Never>?
    /// 完成后后台把图片内嵌进 .md（两段写盘第二段）进行中：视图图片行显示小转圈。
    @Published private(set) var isEmbeddingImages = false
    /// 是否内嵌图片（complete 时读取）。默认闭包恒 false（DI 红线），生产在窗口控制器显式注入。
    private let embedImagesProvider: () -> Bool
    /// 整批编码（后台调用，纯函数 + 读文件）；测试注入门控版。
    private let imageEmbedBatch: ([URL], [String], Int) -> RecordingImageEmbedder.BatchResult
    /// 最近一次内嵌任务（只写它那一场的 .md，持有自己的快照）。
    private var imageEmbeddingTask: Task<Void, Never>?

    // MARK: 音频来源

    /// 下一次录音用的来源（麦克风 / 系统声音 / 两者混合），设置页或本窗口菜单改。macOS<14.4 恒为麦克风。
    @Published private(set) var audioSource: RecordingAudioSource = RecordingAudioSourceStore.load()
    /// 本次会话的来源快照（start 时定格，埋点用；录音中改来源无效）。
    private var activeAudioSource: RecordingAudioSource = .microphone
    /// 窗口上显示的来源：录音中显示本场实际在录的（设置页此时改的是下一场）。
    var displayedAudioSource: RecordingAudioSource {
        isActivelyRecording ? activeAudioSource : audioSource
    }
    private var audioSourceCancellable: AnyCancellable?
    /// 按来源产出本次会话的 recorder。测试注入具体 recorder 时工厂恒返该实例（DI 红线）。
    private let recorderFactory: (RecordingAudioSource) -> AudioRecorderProtocol
    /// 系统声音路连续 ≥10s 全零时为 true，收到非零样本自动消退。
    /// 混合模式下麦克风会照常驱动波形和转写，不给可见告警用户看不出系统声一路已失效。
    @Published private(set) var systemAudioSilenceWarning = false

    // MARK: 麦克风数字全零

    enum MicZeroWarning {
        /// 可「修复并重新开始录音」（先保存本次录音，保存成功后才重启）
        case repairable
        /// 自愈在节流期内，只能提示用户手动退出重开
        case manualRestart
    }

    /// 麦克风连续 3 s 精确全零时的告警（开头即全零且整场无任何信号时直接自动修复，不走这里）；收到非零样本自动消退。
    @Published private(set) var micZeroWarning: MicZeroWarning?
    /// 自愈重启后自动重新开录的说明（下次 start 清空）。
    @Published private(set) var selfHealNote: String?
    /// 用户点了「修复并重新开始录音」：只有 complete() 保存成功才登记重启，其余收尾路径一律清掉。
    private var restartAfterSuccessfulSave = false

    // MARK: 字幕浮窗

    @Published private(set) var subtitleEnabled: Bool =
        UserDefaults.standard.object(forKey: SubtitleDefaults.enabled) as? Bool ?? false
    private lazy var subtitleController: SubtitleOverlayController = {
        let controller = SubtitleOverlayController()
        controller.requestDisable = { [weak self] in self?.setSubtitleEnabled(false) }
        return controller
    }()
    private var subtitleCancellable: AnyCancellable?
    /// 翻译关路径的切分锚定（翻译开时由 TranslationCoordinator 内部的锚负责，二者互斥使用）
    private let plainSplitter = AnchoredParagraphSplitter()
    /// 字幕节奏调度：排队按序上屏，杜绝一次更新跨多句时跳句
    private lazy var subtitlePacer: SubtitlePacer = {
        let pacer = SubtitlePacer()
        pacer.onDisplay = { [weak self] paragraph, isNewSentence in
            Self.debugSubtitleTrace("DISPLAY", paragraph.text)
            self?.recordSubtitleDisplay(paragraph, isNewSentence: isNewSentence)
            self?.subtitleController.update(paragraph: paragraph)
        }
        return pacer
    }()
    /// 字幕实录：累积真实上屏内容，complete() 写盘。internal 供单测直接注入记录。
    let subtitleDisplayRecorder = SubtitleDisplayRecorder()

    /// E2E 自动化验证用追踪（仅 Debug 构建）：字幕上屏与段落流写入 /tmp 日志，
    /// 供脚本断言「零漏句、零重排」。Release 构建为空实现。
    nonisolated static func debugSubtitleTrace(_ kind: String, _ payload: String) {
        #if DEBUG
        let path = "/tmp/vowky_subtitle_trace.log"
        let line = "\(Date().timeIntervalSince1970)\t\(kind)\t"
            + payload.replacingOccurrences(of: "\n", with: "⏎") + "\n"
        guard let data = line.data(using: .utf8) else { return }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        }
        #endif
    }

    nonisolated private static let waveformBandCount = 64
    nonisolated private static var silentWaveformBands: [RecordingWaveformBand] {
        Array(repeating: RecordingWaveformBand(positive: 0, negative: 0), count: waveformBandCount)
    }

    private let appState: AppState
    private var audioRecorder: AudioRecorderProtocol
    private let finalRecognizer: SpeechRecognizerProtocol
    private let outputStore: RecordingTranscriptionOutputStore
    private let resultRecorder: (String) -> Void
    /// 带元数据写历史库的闭包。仅生产环境（窗口控制器）注入；测试不注入即为 nil，绝不触碰真实 DB。
    private let metadataRecorder: ((String, TranscriptionMetadata) -> Void)?
    /// 说话人分离服务。仅生产环境（窗口控制器）注入；测试显式注入；nil = 不做分离后处理。
    private let diarizer: SpeakerDiarizing?
    /// 分离开关读取（进入 finishing 后处理前读取，允许录音中途改开关）。测试可注入绕过真实 UserDefaults。
    private let diarizationEnabledProvider: () -> Bool
    /// 固定 locale 的极速终稿转写器工厂。默认全自动策略后生产不再注入（恒 nil），
    /// 保留注入缝供单测覆盖「固定引擎终稿替换/回退」契约。
    private let analyzerFinalPassFactory: () -> FileTranscribing?
    /// 本次录音的极速引擎终稿转写器快照（start() 时按当时设置裁决；nil = 本次用 SenseVoice 终稿）。
    private var engineFinalPassTranscriber: FileTranscribing?
    /// auto 模式（语言=「自动」）终稿上下文工厂：与 analyzerFinalPassFactory 互斥
    /// （live 层按 locale 模式保证至多一个非 nil）。测试注入 mock。
    private let analyzerAutoFinalPassProvider: () -> AnalyzerAutoFinalPassContext?
    /// 本次录音的 auto 终稿上下文快照（nil = 非 auto 模式）。
    private var engineAutoFinalPass: AnalyzerAutoFinalPassContext?

    private var activePreparedOutput: PreparedRecordingTranscriptionOutput?
    private var sampleContinuation: AsyncStream<[Float]>.Continuation?
    private var startupTask: Task<Void, Never>?
    private var workerTask: Task<Void, Never>?
    private var timer: Timer?
    private var finalizationTimer: Timer?
    private var finalizationStartedAt: Date?
    private var activeOperationID: UUID?
    private var recordingStartedAt: Date?
    /// 已完成录音段的累计有效时长（不含暂停）；pause()/stop() 时折账
    private var accumulatedRecordingSeconds: TimeInterval = 0
    /// 当前录音段起点；暂停期间为 nil
    private var currentSegmentStartedAt: Date?

    /// 正在录却一个样本都收不到，多久亮提醒。各路自己的检测要么靠样本来数（断了就没得数），要么靠另一路还在来；
    /// 只录麦克风时拔掉设备、两路一起断，都没人报，后面的话会静悄悄录不到。这里按时间数，不管断的是哪一路。
    var noSamplesLimit: TimeInterval = 10
    private var lastSamplesAt = ProcessInfo.processInfo.systemUptime   // 不算睡眠的时间
    private var isReportingNoSamples = false
    /// 恢复录音时注入的接缝静音（0.4s @16kHz）：让最终段低能量边界搜索与
    /// 停顿切句在暂停接缝自然断句，避免暂停前后两个词被拼成一个
    private static let resumeSilenceSamples = [Float](repeating: 0, count: 6_400)

    /// 有效录音时长 = 已折账累计 + 当前段墙钟差（暂停/结束后当前段为 nil，取 0）
    private var effectiveRecordingSeconds: TimeInterval {
        accumulatedRecordingSeconds + (currentSegmentStartedAt.map { Date().timeIntervalSince($0) } ?? 0)
    }

    /// WAV 时间轴秒 = 有效录音时长 + 暂停接缝静音（三条终稿路径的时间与之同轴）；internal 供单测
    var audioTimelineSeconds: TimeInterval { effectiveRecordingSeconds + resumeSeamSeconds }

    /// 当前会话的图片目录（活动会话取 activePreparedOutput，完成态取 output）；都没有 → nil
    private var currentAssetsDirectoryURL: URL? {
        (activePreparedOutput ?? lastPreparedFromOutput())?.assetsDirectoryURL
    }

    init(
        appState: AppState,
        audioRecorder: AudioRecorderProtocol? = nil,
        recorderFactory: ((RecordingAudioSource) -> AudioRecorderProtocol)? = nil,
        finalRecognizer: SpeechRecognizerProtocol? = nil,
        outputStore: RecordingTranscriptionOutputStore = RecordingTranscriptionOutputStore(),
        resultRecorder: ((String) -> Void)? = nil,
        metadataRecorder: ((String, TranscriptionMetadata) -> Void)? = nil,
        diarizer: SpeakerDiarizing? = nil,
        diarizationEnabledProvider: (() -> Bool)? = nil,
        analyzerFinalPassFactory: (() -> FileTranscribing?)? = nil,
        analyzerAutoFinalPassProvider: (() -> AnalyzerAutoFinalPassContext?)? = nil,
        embedImagesProvider: (() -> Bool)? = nil,
        imageEmbedBatch: (([URL], [String], Int) -> RecordingImageEmbedder.BatchResult)? = nil,
        imageAssetStore: RecordingImageAssetStore = RecordingImageAssetStore()
    ) {
        self.appState = appState
        self.imageAssetStore = imageAssetStore
        // DI 红线：默认惰性恒 false（= 阶段 2 相对链接行为），绝不内嵌读真实 UserDefaults 的默认——
        // 测试会随用户偏好漂移；生产端显式注入 liveEmbedImagesProvider()。
        self.embedImagesProvider = embedImagesProvider ?? { false }
        self.imageEmbedBatch = imageEmbedBatch ?? {
            RecordingImageEmbedder.embedBatch(fileURLs: $0, labels: $1, baseTextBytes: $2)
        }
        let micRecorder = audioRecorder ?? appState.audioRecorder
        self.audioRecorder = micRecorder
        if let recorderFactory {
            self.recorderFactory = recorderFactory
        } else if audioRecorder != nil {
            // DI 红线：测试注入了具体 recorder 就恒用它,来源选择在测试里不生效,
            // 既有 VM 测试因此保持密闭（不会因为偏好里存着「系统声音」而去建真的 tap）。
            self.recorderFactory = { _ in micRecorder }
        } else {
            self.recorderFactory = { source in
                if #available(macOS 14.4, *) {
                    switch source {
                    case .system:
                        return SystemAudioWatchdog(SystemAudioTapRecorder())
                    case .mixed:
                        // 麦克风一路用新建实例:共享单例是热键听写在用的,绝不能挂到组合 recorder 上
                        let mic = AudioRecorder(helperBackendFactory: AudioRecorder.liveHelperBackendFactory)
                        // 这条实例不经 AppState.setup() 接线,自愈上报要在这里单独挂
                        mic.onWedged = { [weak appState] phase in
                            Task { @MainActor in appState?.handleAudioWedged(phase: phase) }
                        }
                        return CompositeAudioRecorder(
                            micRecorder: mic,
                            systemRecorder: SystemAudioWatchdog(SystemAudioTapRecorder())
                        )
                    case .microphone:
                        break
                    }
                }
                return micRecorder
            }
        }
        self.finalRecognizer = finalRecognizer ?? appState.finalSpeechRecognizerForRecordingTranscription()
        self.outputStore = outputStore
        self.resultRecorder = resultRecorder ?? { text in
            // 只更新菜单栏最近结果；历史库由 metadataRecorder 带元数据写入，避免重复插入。
            appState.recordRecognitionResult(text: text, sourceType: "recording", persistToHistory: false)
        }
        self.metadataRecorder = metadataRecorder
        self.diarizer = diarizer
        let diarizationProvider = diarizationEnabledProvider ?? {
            DiarizationConfigStore.isRecordingEnabled()
        }
        self.diarizationEnabledProvider = diarizationProvider
        // 默认惰性（恒 nil = 本地引擎终稿）；此缝现仅单测注入（生产走 auto provider）。
        // 绝不内嵌读真实 UserDefaults 的默认——测试会随用户当前引擎设置漂移。
        self.analyzerFinalPassFactory = analyzerFinalPassFactory ?? { nil }
        // 同上 DI 红线：默认惰性恒 nil；生产端显式注入 liveAnalyzerAutoFinalPassProvider。
        self.analyzerAutoFinalPassProvider = analyzerAutoFinalPassProvider ?? { nil }
        // 窗口开着时在设置页改了来源要跟上；录音中也收，本场按 start 时的快照走，不受影响
        audioSourceCancellable = NotificationCenter.default
            .publisher(for: RecordingAudioSourceStore.didChangeNotification)
            .compactMap { ($0.object as? String).flatMap(RecordingAudioSource.init(rawValue:)) }
            .sink { [weak self] source in self?.audioSource = source }
    }

    /// 生产用 auto 模式终稿上下文——快速模式下的唯一极速终稿入口
    /// （2026-08-04 用户拍板：默认标准速度恒本地，设置页可切快速；分离开启恒 SenseVoice 的互锁在 autoPolicyActive 内生效）。
    /// 路由输入是本地引擎终稿文本（SA 替换前已在手），检测零成本。
    /// 固定 locale 的 analyzerFinalPassFactory 注入缝仅测试使用，生产不再注入。
    static func liveAnalyzerAutoFinalPassProvider() -> () -> AnalyzerAutoFinalPassContext? {
        {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *),
               SpeechEngineConfigStore.autoPolicyActive(
                   diarizationOn: DiarizationConfigStore.isRecordingEnabled()
               ) {
                return AnalyzerAutoFinalPassContext(
                    transcriberForLocale: { locale in
                        SpeechAnalyzerFileTranscriber(
                            decoder: MediaAudioDecoder(),
                            localeIdentifier: locale
                        )
                    },
                    installedLocales: {
                        await SpeechAnalyzerAssetStatus.installedSubset(
                            of: SpeechEngineConfigStore.autoRoutableLocales
                        )
                    },
                    requestAssetInstall: { locale in
                        Task { @MainActor in SpeechAnalyzerAssetAutoInstaller.requestInstall(locale) }
                    }
                )
            }
            #endif
            return nil
        }
    }

    /// 生产用「图片内嵌」开关：UserDefaults recording.images.embed，缺省 true（隐藏开关，无 UI）。
    static func liveEmbedImagesProvider() -> () -> Bool {
        { UserDefaults.standard.object(forKey: RecordingImageDefaults.embed) as? Bool ?? true }
    }

    /// 为录音转录结果构造历史元数据（标题=录音文件名，路径=落盘的 .md 与 .wav）。
    private static func makeRecordingMetadata(audioURL: URL, markdownURL: URL, duration: TimeInterval) -> TranscriptionMetadata {
        TranscriptionMetadata(
            id: UUID(),
            title: audioURL.deletingPathExtension().lastPathComponent,
            summary: "",
            audioPath: audioURL.path,
            markdownPath: markdownURL.path,
            generatedAt: Date(),
            durationSeconds: duration,
            provider: "local",
            sourceType: "recording",
            aiEnhancementSucceeded: false,
            warnings: []
        )
    }

    var canStart: Bool {
        switch state {
        case .idle, .completed, .cancelled, .failed:
            return startupTask == nil && workerTask == nil
        case .loadingModel, .recording, .paused, .finishing:
            return false
        }
    }

    var canStop: Bool {
        state == .recording || state == .paused
    }

    var canPause: Bool {
        state == .recording
    }

    var canResume: Bool {
        state == .paused
    }

    var canCancel: Bool {
        switch state {
        case .loadingModel, .recording, .paused, .finishing:
            return true
        case .idle, .completed, .cancelled, .failed:
            return false
        }
    }

    var canCopyResult: Bool {
        !transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canOpenOutputFolder: Bool {
        output != nil || recoveredAudioURL != nil
    }

    /// 静音告警只在「采集器还活着」的窗口内接受上报。stop() 之后已是 .finishing、
    /// 录音早已停掉,此时再让迟到的回调点亮黄条就再也没有样本能让它消退(会一直挂着)。
    private var acceptsSystemAudioSilenceReports: Bool {
        switch state {
        case .loadingModel, .recording, .paused:
            return true
        case .idle, .finishing, .completed, .cancelled, .failed:
            return false
        }
    }

    /// 是否处于「正在录音 / 已暂停 / 加载模型 / 生成最终稿」的状态，退出拦截时据此判断。
    var isActivelyRecording: Bool {
        switch state {
        case .loadingModel, .recording, .paused, .finishing:
            return true
        case .idle, .completed, .cancelled, .failed:
            return false
        }
    }

    var durationText: String {
        let totalSeconds = max(0, Int(elapsedSeconds.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var statusText: String {
        if let statusMessage {
            return statusMessage
        }

        switch state {
        case .idle:
            return L("recording.status.idle")
        case .loadingModel:
            return L("recording.status.loadingModel")
        case .recording:
            return L("recording.status.recording")
        case .paused:
            return L("recording.status.paused")
        case .finishing:
            return diarizationPhaseText ?? L("recording.status.finishing")
        case .completed:
            return L("recording.status.completed")
        case .cancelled:
            return L("recording.status.cancelled")
        case .failed(let message):
            return message
        }
    }

    func start() {
        guard canStart else { return }

        if let reason = appState.beginRecordingTranscription() {
            statusMessage = reason
            return
        }

        // 本次会话的音频来源在此定格,并据此产出本次要用的 recorder
        // （麦克风模式 = 共享单例原路径,行为与改动前完全一致）。
        activeAudioSource = audioSource
        audioRecorder = recorderFactory(activeAudioSource)

        let operationID = UUID()
        activeOperationID = operationID

        // 静音上报接线必须在会话 ID 就位之后:回调要跨队列 hop 回主线程,
        // 迟到的那一发得能认出自己属于哪一场,否则会在收尾之后把黄条重新点亮。
        systemAudioSilenceWarning = false
        if let reporter = audioRecorder as? SystemAudioSilenceReporting {
            reporter.onSystemAudioSilenceChange = { [weak self] silent in
                Task { @MainActor in
                    guard let self,
                          self.activeOperationID == operationID,
                          self.acceptsSystemAudioSilenceReports else { return }
                    self.systemAudioSilenceWarning = silent
                }
            }
        }
        // 麦克风全零上报：同样的会话 ID + 接收窗口守卫（回调在录音器处理队列上，不在主线程）
        micZeroWarning = nil
        isReportingNoSamples = false   // 只在开新一场时清：暂停再继续要接着认，声音回来才撤得掉
        if let reporter = audioRecorder as? MicDigitalZeroReporting {
            reporter.onMicDigitalZeroChange = { [weak self] event in
                Task { @MainActor in
                    guard let self,
                          self.activeOperationID == operationID,
                          self.acceptsSystemAudioSilenceReports else { return }
                    self.handleMicDigitalZero(event, operationID: operationID)
                }
            }
        }
        statusMessage = nil
        selfHealNote = nil
        restartAfterSuccessfulSave = false
        transcriptText = ""
        output = nil
        recoveredAudioURL = nil
        elapsedSeconds = 0
        accumulatedRecordingSeconds = 0
        currentSegmentStartedAt = nil
        audioLevel = 0
        waveformBands = Self.silentWaveformBands
        state = .loadingModel
        lastStreamingUpdate = nil
        plainSplitter.reset()
        subtitleDisplayRecorder.reset()
        bilingualSaveCancellable = nil
        diarizationPhaseText = nil
        diarizationNote = nil
        engineNote = nil
        // 文件名草稿只在真正开录时清空：被拒的 start（beginRecordingTranscription 返回原因）已提前 return
        fileNameDraft = ""
        fileNameNote = nil
        preparedBaseName = nil
        lastDiarizationSpeakerCount = 0
        lastFinalSegments = []
        insertedImages = []
        imageThumbnails = [:]
        imageNote = nil
        // 上一场的内嵌若还在跑，小转圈不带进新一场（它收尾时再置 false 也无害）
        isEmbeddingImages = false
        resumeSeamSeconds = 0
        imageSequence = 0
        pendingImageInsertions = 0
        pendingImageFiles = 0
        // imageWorkChain 刻意不清空：旧会话（已取消/失败）的在途图片任务留在链上，按会话失效自清理，
        // 新会话在 startupTask 里先等链尾排空再 prepareOutput（见下）。
        // 终稿引擎快照：按 start 瞬间的设置裁决本次录音（与文件转录任务启动快照口径一致）
        engineFinalPassTranscriber = analyzerFinalPassFactory()
        engineAutoFinalPass = analyzerAutoFinalPassProvider()
        refreshTranslationSetup(resetCoordinator: true)

        startupTask = Task { [weak self] in
            guard let self else { return }
            // 杜绝同秒重开时的 img-NN 抢占：基名精度为秒、只按现存文件避让，同秒重开会复用旧会话刚删掉的同名路径。
            // 链不清空、跨会话串下去，任意一代新会话（含「等待中又被取消再重开」）都先等链尾排空，再 prepareOutput；
            // 此刻 activeOperationID 已是新 id、activePreparedOutput 为 nil，旧任务走「会话失效」分支删掉自己的文件。
            // 排空期间本会话被取消 → startRecordingPipeline 入口的 isActive 守卫直接返回。
            await self.awaitPendingImageWork(limit: self.imageWorkLimit)
            await self.startRecordingPipeline(operationID: operationID)
        }
    }

    func stop() {
        guard state == .recording || state == .paused else { return }
        if state == .recording {
            accumulatedRecordingSeconds = effectiveRecordingSeconds
            currentSegmentStartedAt = nil
        }
        state = .finishing
        subtitleController.hide()
        subtitleCancellable = nil
        subtitlePacer.reset()
        stopTimer()
        startFinalizationTimer()
        _ = audioRecorder.stopRecording()
        audioRecorder.onSamplesCaptured = nil
        (audioRecorder as? SystemAudioSilenceReporting)?.onSystemAudioSilenceChange = nil
        (audioRecorder as? MicDigitalZeroReporting)?.onMicDigitalZeroChange = nil
        sampleContinuation?.finish()
        sampleContinuation = nil
        systemAudioSilenceWarning = false
        micZeroWarning = nil
    }

    func cancel() {
        guard canCancel else { return }

        restartAfterSuccessfulSave = false
        recoveredAudioURL = nil
        let preparedOutput = activePreparedOutput
        activeOperationID = nil
        startupTask?.cancel()
        workerTask?.cancel()
        startupTask = nil
        workerTask = nil

        if state == .recording || state == .paused || state == .finishing {
            _ = audioRecorder.stopRecording()
        }
        audioRecorder.onSamplesCaptured = nil
        (audioRecorder as? SystemAudioSilenceReporting)?.onSystemAudioSilenceChange = nil
        (audioRecorder as? MicDigitalZeroReporting)?.onMicDigitalZeroChange = nil
        sampleContinuation?.finish()
        sampleContinuation = nil
        systemAudioSilenceWarning = false
        micZeroWarning = nil
        stopTimer()
        resetFinalizationState()
        deletePreparedOutput(preparedOutput)
        insertedImages = []
        imageThumbnails = [:]
        // 在途批次由串行链按 isActive 失效自行清理；不清 imageWorkChain，awaitPendingImageWork 仍能等到收尾
        pendingImageInsertions = 0
        pendingImageFiles = 0
        activePreparedOutput = nil
        preparedBaseName = nil

        appState.endRecordingTranscription()
        state = .cancelled
        statusMessage = nil
        audioLevel = 0
        waveformBands = Self.silentWaveformBands
        translationCoordinator?.shutdown()
        translationCoordinator = nil
        lastStreamingUpdate = nil
        bilingualSaveCancellable = nil
        subtitleController.close()
        subtitleCancellable = nil
        subtitlePacer.reset()
        subtitleDisplayRecorder.reset()
    }

    func pause() {
        guard canPause else { return }
        accumulatedRecordingSeconds = effectiveRecordingSeconds
        currentSegmentStartedAt = nil
        stopTimer()
        elapsedSeconds = accumulatedRecordingSeconds
        audioRecorder.pauseRecording()
        audioLevel = 0
        waveformBands = Self.silentWaveformBands
        state = .paused
        syncSubtitle()
    }

    func resume() {
        guard canResume else { return }
        // 先注接缝静音再放行采集：真实样本经串行队列异步到达，必然排在静音之后
        sampleContinuation?.yield(Self.resumeSilenceSamples)
        // 接缝静音进了 WAV 却不进窗口时钟：图片锚点用的 WAV 时间轴要把它补上
        resumeSeamSeconds += Double(Self.resumeSilenceSamples.count) / 16_000
        audioRecorder.resumeRecording()
        currentSegmentStartedAt = Date()
        state = .recording
        startTimer()
        syncSubtitle()
    }

    func copyResult() {
        guard canCopyResult else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcriptText, forType: .string)
        AnalyticsService.shared.trackHistoryCopy()
    }

    func openOutputFolder() {
        if let output {
            var items = [output.textURL, output.audioURL]
            if FileManager.default.fileExists(atPath: output.assetsDirectoryURL.path) {
                items.append(output.assetsDirectoryURL)
            }
            NSWorkspace.shared.activateFileViewerSelecting(items)
            return
        }
        if let recoveredAudioURL {
            NSWorkspace.shared.activateFileViewerSelecting([recoveredAudioURL])
        }
    }

    /// 由 AppDelegate.applicationShouldTerminate 调用，告知 ViewModel 当前正走退出流程。
    /// View 据此显示遮罩；窗口的 willClose 据此跳过 cancel，避免误删保存中的文件。
    func markFinalizingForQuit() {
        isFinalizingForQuit = true
        subtitleController.hide()
        subtitleCancellable = nil
        subtitlePacer.reset()
    }

    // MARK: - 插入图片

    /// 「插入图片」按钮：按下瞬间定格锚点，再以 sheet 弹系统文件选择器（多选）。
    /// 不用 runModal：VM 的 0.1 s 计时器跑在 default 模式，模态会冻住计时显示。
    /// 回调前会话可能已被取消/完成/换新一轮（Cmd+Q、全零自愈），按 operationID + 状态二次守卫。
    func insertImages(presentingWindow: NSWindow?) {
        guard canInsertImages, let operationID = activeOperationID else { return }
        let anchor = audioTimelineSeconds
        let display = effectiveRecordingSeconds

        let panel = NSOpenPanel()
        panel.title = L("recording.images.pickerTitle")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = RecordingImageAssetStore.allowedContentTypes
        panel.allowsOtherFileTypes = false

        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK,
                  let self,
                  self.isActive(operationID),
                  self.canInsertImages else { return }
            self.insertImages(urls: panel.urls, anchorSeconds: anchor, displaySeconds: display)
        }
        if let presentingWindow {
            panel.beginSheetModal(for: presentingWindow, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    /// 核心（测试/Debug 钩子入口，不弹窗）：复制图片进 <基名>.assets/ 并登记锚点。
    /// 时刻参数为 nil 时取当前 WAV 时间轴 / 窗口时钟。单张复制失败只跳过并注记，绝不中断录音。
    /// 立即返回：复制 + 缩略图在后台执行，多次插入按串行链顺序完成（序号 img-NN 与同步实现一致）；
    /// 需要结果的调用方（worker 完成前、单测断言前）await awaitPendingImageWork()。
    func insertImages(urls: [URL], anchorSeconds: TimeInterval? = nil, displaySeconds: TimeInterval? = nil) {
        guard canInsertImages, let operationID = activeOperationID, let directory = currentAssetsDirectoryURL else { return }
        let anchor = anchorSeconds ?? audioTimelineSeconds
        let display = displaySeconds ?? effectiveRecordingSeconds
        let store = imageAssetStore
        pendingImageInsertions += 1
        pendingImageFiles += urls.count
        let previous = imageWorkChain
        imageWorkChain = Task { [weak self] in                       // 继承 MainActor；await 期间主线程不被占用
            await previous?.value
            guard let self else { return }
            let startingSequence = self.imageSequence + 1
            let outcome = await Task.detached(priority: .userInitiated) { () -> (anchors: [RecordingImageAnchor], failedCount: Int, thumbnails: [UUID: NSImage]) in
                let result = store.copy(
                    urls,
                    into: directory,
                    startingSequence: startingSequence,
                    anchorSeconds: anchor,
                    displaySeconds: display
                )
                var thumbnails: [UUID: NSImage] = [:]
                for image in result.anchors {
                    if let thumbnail = RecordingImageThumbnailer.makeThumbnail(
                        url: directory.appendingPathComponent(image.fileName),
                        maxPixel: 96
                    ) {
                        thumbnails[image.id] = thumbnail
                    }
                }
                return (result.anchors, result.failedCount, thumbnails)
            }.value
            guard self.isActive(operationID) else {
                // 会话已取消/失败/换代：计数器归属旧会话（cancel/fail/start 已清零），这里绝不动当前会话的计数。
                // 本批文件是孤儿 → 删掉（目录空了一并删）；但若同一目录已被新会话接管（极端：同秒重开录音），文件留给新会话处理。
                if self.activePreparedOutput?.assetsDirectoryURL != directory {
                    for image in outcome.anchors { store.remove(image, in: directory) }
                }
                return
            }
            self.pendingImageInsertions = max(0, self.pendingImageInsertions - 1)   // 只有所属会话仍活跃才回落
            self.pendingImageFiles = max(0, self.pendingImageFiles - urls.count)
            self.imageSequence += outcome.anchors.count
            self.insertedImages += outcome.anchors
            self.imageThumbnails.merge(outcome.thumbnails) { _, new in new }
            if outcome.failedCount > 0 { self.imageNote = L("recording.note.imageCopyFailed", outcome.failedCount) }
            // 本批全失败且之前的图又都被移除 → 不留空目录
            if self.insertedImages.isEmpty { store.removeDirectoryIfEmpty(directory) }
        }
    }

    /// 拖放入口（视图 DropDelegate.performDrop 同步调用，urls 已从拖拽剪贴板读出）：
    /// 分拣 → 不支持的张数写 imageNote（recording.note.imageDropUnsupported）→ 支持的当场走 insertImages(urls:)（锚点 = 此刻 WAV 时间轴）。
    /// 同步入链是设计要点：之后 stop() 的 worker 必等到这一批，不会出现「松手已接受、完成时被丢弃」。
    /// 返回 false = 不接受本次拖放（非录音/暂停态，或 urls 为空），系统把拖拽滑回；全部不支持 → 只注记、不建目录，仍返回 true。
    @discardableResult
    func handleImageDrop(urls: [URL]) -> Bool {
        guard canInsertImages, !urls.isEmpty else { return false }
        let (supported, unsupportedCount) = RecordingImageAssetStore.partitionSupportedImages(urls)
        if unsupportedCount > 0 {
            imageNote = L("recording.note.imageDropUnsupported", unsupportedCount)
        }
        if !supported.isEmpty {
            insertImages(urls: supported)
        }
        return true
    }

    /// 等待串行链排空（不看计数器，只看链尾是否还在增长）：worker 在 complete 前调用；单测在断言前调用。
    /// Task 是 Hashable，可直接比较：等完后链尾未变 → 已排空。
    func awaitPendingImageWork() async {
        while let chain = imageWorkChain {
            await chain.value
            if imageWorkChain == chain { return }
        }
    }

    /// 图片最多等多久。源文件在断开的网络盘、没下载的云盘上时，复制可能一直不返回，不能让文稿跟着写不出来。
    var imageWorkLimit: TimeInterval = 30

    /// 同上，但最多等 `limit` 秒。等不到就放弃那几张：文稿照写，提示几张没插成；迟到的复制按「会话失效」自己删掉文件。
    func awaitPendingImageWork(limit: TimeInterval) async {
        guard let chain = imageWorkChain else { return }
        let deadline = Date().addingTimeInterval(limit)
        var drained = false
        Task { await self.awaitPendingImageWork(); drained = true }   // 都在主线程上读写
        while !drained, !Task.isCancelled {
            guard Date() < deadline else {
                CrashLogger.log("[Recording] image copy still running after \(limit)s — finishing without \(pendingImageFiles) image(s)")
                if pendingImageFiles > 0 { imageNote = L("recording.note.imageCopyFailed", pendingImageFiles) }
                if imageWorkChain == chain { imageWorkChain = nil }   // 之后的图片不再排在它后面
                pendingImageInsertions = 0   // 不等了，界面上的转圈也停；迟到的那批走「会话失效」，不会再来减
                pendingImageFiles = 0
                return
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// 录音中移除一张已插入的图片（删文件；目录空了一并删）。序号不回收。
    /// 有批次在途时绝不删目录（否则在途 copy 的 createDirectory 与 copyItem 之间目录被删）。
    func removeInsertedImage(_ anchor: RecordingImageAnchor) {
        guard canInsertImages, let directory = currentAssetsDirectoryURL else { return }
        imageAssetStore.remove(anchor, in: directory, removeDirectoryIfEmpty: pendingImageInsertions == 0)
        insertedImages.removeAll { $0.id == anchor.id }
        imageThumbnails[anchor.id] = nil
    }

    // MARK: - 翻译

    /// 双语对照视图是否生效
    var bilingualViewActive: Bool {
        translationConfig.enabled && translationCoordinator != nil
    }

    func setTranslationEnabled(_ enabled: Bool) {
        var config = TranslationConfigStore.load()
        config.enabled = enabled
        TranslationConfigStore.save(config)
        refreshTranslationSetup(resetCoordinator: false)
        // coordinator 可能已重建/销毁，字幕订阅需重新绑定到新数据源
        if subtitleEnabled, state == .recording {
            syncSubtitle()
        }
        guard enabled, let coordinator = translationCoordinator else { return }
        // 中途开启：把已有文字立即补译
        if state == .completed, !lastFinalSegments.isEmpty {
            // 完成态用保存的同源段落——transcriptText 分离后是 labeled 文本，
            // 直接喂会让说话人标签进翻译管线（红线）
            coordinator.ingestFinal(segments: lastFinalSegments)
            scheduleBilingualTranscriptSave()
        } else if state == .completed || state == .finishing {
            let text = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { coordinator.ingestFinal(text: text) }
            // finishing 阶段不挂订阅：complete() 送终稿时会重新调度，避免把预览稿写盘
            if state == .completed { scheduleBilingualTranscriptSave() }
        } else if let lastStreamingUpdate {
            coordinator.ingest(update: lastStreamingUpdate)
        }
    }

    func setTranslationTarget(_ target: TranslationTarget) {
        guard target != translationConfig.target else { return }
        var config = translationConfig
        config.target = target
        translationConfig = config
        TranslationConfigStore.save(config)
        translationCoordinator?.setTarget(target)
    }

    /// 从 UserDefaults 重载翻译配置，按需重建 provider/coordinator。
    /// - Parameter resetCoordinator: true 时（每次开始录音）强制换新 coordinator，清掉上一轮状态。
    private func refreshTranslationSetup(resetCoordinator: Bool) {
        let newConfig = TranslationConfigStore.load()
        let configChanged = newConfig != translationConfig
        translationConfig = newConfig

        guard newConfig.enabled else {
            translationCoordinator?.shutdown()
            translationCoordinator = nil
            translationProvider = nil
            bilingualSaveCancellable = nil
            return
        }

        if translationProvider == nil || configChanged {
            translationProvider = Self.makeTranslationProvider(config: newConfig)
        }
        if resetCoordinator || translationCoordinator == nil || configChanged {
            translationCoordinator?.shutdown()
            if let provider = translationProvider {
                translationCoordinator = TranslationCoordinator(provider: provider, target: newConfig.target)
            }
        }
    }

    /// 完成后订阅段落流：全部段落到达终态（无 pending）即把双语对照写到原文旁。
    /// 之后重试/换目标语言引发的再翻译会触发原子覆写，文件始终反映最新终态。
    /// 全部同语言跳过或全部失败时不产出文件。
    private func scheduleBilingualTranscriptSave() {
        bilingualSaveCancellable = nil
        guard let coordinator = translationCoordinator,
              let textURL = (activePreparedOutput ?? lastPreparedFromOutput())?.textURL else { return }
        let bilingualURL = BilingualTranscriptComposer.outputURL(for: textURL)
        let store = outputStore
        bilingualSaveCancellable = coordinator.$paragraphs
            .removeDuplicates()
            .filter { BilingualTranscriptComposer.isReadyToWrite($0) }
            .sink { paragraphs in
                do {
                    try store.writeTranscript(
                        BilingualTranscriptComposer.compose(paragraphs: paragraphs),
                        to: bilingualURL
                    )
                } catch {
                    NSLog("[VowKy][Translation] 双语文件写入失败: \(error.logCode)")
                }
            }
    }

    private static func makeTranslationProvider(config: TranslationConfig) -> TranslationProviding {
        #if canImport(Translation)
        if config.engine == .apple, #available(macOS 15.0, *) {
            return AppleTranslationProvider()
        }
        #endif
        return OpenAICompatibleTranslationProvider(config: config)
    }

    // MARK: - 说话人分离

    func setDiarizationEnabled(_ enabled: Bool) {
        diarizationEnabled = enabled
        DiarizationConfigStore.setRecordingEnabled(enabled)
    }

    func setDiarizationSpeakerCount(_ count: Int) {
        diarizationSpeakerCount = count
        DiarizationConfigStore.setRecordingSpeakerCount(count)
    }

    // MARK: - 音频来源

    /// 录音中不允许换来源（会话按 start 快照定格）；改法与改分离人数一致：取消 → 改 → 重新录音。
    /// persist=false：仅会话内生效不写盘（测试用，避免污染用户的「记住上次选择」）。
    func setAudioSource(_ source: RecordingAudioSource, persist: Bool = true) {
        guard !isActivelyRecording else { return }
        audioSource = source
        if persist {
            RecordingAudioSourceStore.save(source)
        }
    }

    // MARK: - 麦克风数字全零

    /// 只有「整场所有声源都还没有过任何真实信号」且正在录音时才自动丢弃并重启；
    /// 麦克风之前有声、或混合模式下系统一路已录到内容时绝不自动丢弃，只亮告警。
    private func handleMicDigitalZero(_ event: MicDigitalZeroEvent, operationID: UUID) {
        guard isActive(operationID) else { return }
        switch event {
        case .cleared:
            micZeroWarning = nil
        case .detected(let neverHadSignal):
            // 「已自动修复」与全零告警不能同时挂着
            selfHealNote = nil
            guard neverHadSignal, state == .recording else {
                micZeroWarning = appState.isAudioSelfHealAvailable ? .repairable : .manualRestart
                return
            }
            let outcome = appState.requestAudioSelfHeal(
                reason: .recordingDigitalZero(atStart: true),
                restartRecordingSource: activeAudioSource
            )
            if outcome == .throttled {
                micZeroWarning = .manualRestart
                return
            }
            CrashLogger.log("[Recording] mic digital zero at start — discarding empty recording, self-heal \(outcome)")
            // 空录音没有任何内容：删预备输出、结束会话（endRecordingTranscription 放行重启）
            cancel()
            statusMessage = L("recording.micZero.autoRelaunching")
        }
    }

    /// 「修复并重新开始录音」：先正常保存本次录音，**只有保存成功**（complete 成功分支）才登记重启；
    /// 保存失败 / 失败 / 取消都不重启，窗口、提示与已落盘音频原样保留。
    func repairMicAndRestartRecording() {
        guard canStop else { return }
        guard appState.isAudioSelfHealAvailable else {
            micZeroWarning = .manualRestart
            return
        }
        restartAfterSuccessfulSave = true
        stop()
        statusMessage = L("recording.micZero.savingThenRelaunch")
    }

    /// 自愈重启后由 AppState 启动钩子调用：以重启前的同一来源自动重新开录（不改用户记住的来源偏好）。
    /// 只有接着录的这一场沿用重启前的来源；下一场回到用户设置的来源（重启前那场录音中可能刚改过设置）。
    func startAfterSelfHeal(source: RecordingAudioSource) {
        let preferred = audioSource
        setAudioSource(source, persist: false)
        start()
        audioSource = preferred
        if state == .loadingModel {
            selfHealNote = L("recording.note.micAutoRepaired")
        }
    }

    /// 分离后处理产物：labeled 全文（落盘/历史）+ 同一批逐段重识别结果的显示段落
    /// （窗口双语视图/翻译管线用，text 无标签前缀）。两者同源，窗口显示 ≡ 落盘内容。
    struct DiarizedTranscript {
        let labeledText: String
        let displaySegments: [TranslationCoordinator.FinalSegment]
        /// 同一批逐段重识别结果的带时间块（每块都带标签；只用于与插入图片合成落盘 .md）
        let timedBlocks: [TranscriptTimedBlock]
    }

    /// 录完后的说话人分离后处理。开关关/单说话人/任何失败都返回 nil（= 用无标签原文稿）。
    private func runDiarizationPostPass(
        audioURL: URL,
        sampleCount: Int,
        operationID: UUID
    ) async -> DiarizedTranscript? {
        guard let diarizer, diarizationEnabledProvider(), isActive(operationID) else { return nil }
        let sampleRate = 16_000
        let audioDuration = Double(sampleCount) / Double(sampleRate)
        guard audioDuration > 0 else { return nil }

        diarizationPhaseText = L("diarization.status.separating")
        do {
            let raw = try await diarizer.diarize(
                wavURL: audioURL, audioDuration: audioDuration
            ) { _ in }
            guard isActive(operationID), !raw.isEmpty else { return nil }

            let segments = SpeakerSegmentComposer.renumberByFirstAppearance(
                SpeakerSegmentComposer.padAndClip(raw, totalDuration: audioDuration)
            )
            let speakerCount = SpeakerSegmentComposer.distinctSpeakerCount(segments)
            // 单说话人：无需标签，直接沿用原文稿（跳过逐段重识别，保住已验证的质量与耗时）
            guard speakerCount > 1 else { return nil }

            var labeled: [SpeakerSegmentComposer.LabeledSegment] = []
            // 与 labeled 一一对应的段起点（WAV 时间轴秒）；不改 LabeledSegment 结构
            var labeledStarts: [TimeInterval] = []
            for (index, segment) in segments.enumerated() {
                guard isActive(operationID) else { return nil }
                diarizationPhaseText = L("diarization.status.relabeling", index + 1, segments.count)
                let startSample = max(0, Int(segment.start * Double(sampleRate)))
                let endSample = Int(segment.end * Double(sampleRate))
                guard endSample > startSample,
                      let samples = WAVSampleFileWriter.readFloat32Samples(
                        from: audioURL, sampleRange: startSample..<endSample
                      ),
                      !samples.isEmpty else { continue }

                let text: String
                if segment.end - segment.start > 32 {
                    // 超长 speaker 段：复用文件转写的低能量边界二次切块
                    var parts: [String] = []
                    for chunk in FileTranscriptionService.makeChunks(samples: samples, sampleRate: sampleRate) {
                        guard isActive(operationID) else { return nil }
                        if let part = await finalRecognizer.recognize(samples: chunk.samples, sampleRate: sampleRate)?
                            .trimmingCharacters(in: .whitespacesAndNewlines), !part.isEmpty {
                            parts.append(part)
                        }
                    }
                    text = parts.joined(separator: "\n")
                } else {
                    text = (await finalRecognizer.recognize(samples: samples, sampleRate: sampleRate) ?? "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if !text.isEmpty {
                    labeled.append(.init(speaker: segment.speaker, text: text))
                    labeledStarts.append(segment.start)
                }
            }
            guard isActive(operationID) else { return nil }
            let composed = SpeakerSegmentComposer.compose(labeled) { LL("diarization.speakerLabel", $0) }
            guard !composed.isEmpty else { return nil }
            lastDiarizationSpeakerCount = speakerCount
            // 显示段落与 labeled 全文同源：同一批逐段重识别结果。
            // 标签只在说话人变化处出现（与 compose 的连续同人合并口径一致）。
            var displaySegments: [TranslationCoordinator.FinalSegment] = []
            var timedBlocks: [TranscriptTimedBlock] = []
            var previousSpeaker: Int?
            for (index, segment) in labeled.enumerated()
            where !segment.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let label = segment.speaker != previousSpeaker
                    ? LL("diarization.speakerLabel", segment.speaker)
                    : nil
                displaySegments.append(.init(speakerLabel: label, text: segment.text))
                timedBlocks.append(.init(
                    start: labeledStarts[index],
                    text: segment.text,
                    speakerLabel: LL("diarization.speakerLabel", segment.speaker),
                    startsParagraph: segment.speaker != previousSpeaker
                ))
                previousSpeaker = segment.speaker
            }
            return DiarizedTranscript(
                labeledText: composed,
                displaySegments: displaySegments,
                timedBlocks: timedBlocks
            )
        } catch {
            NSLog("[VowKy][Recording] 分离后处理失败，使用无标签文稿: \(error.logCode)")
            if isActive(operationID) {
                diarizationNote = L("diarization.note.fallback")
            }
            return nil
        }
    }

    // MARK: - 极速引擎终稿替换

    /// 极速引擎终稿产物：text 非空、已 trim；blocks 按 joinsInline（""）/ "\n" 拼回 == text。
    private struct AnalyzerFinalPassOutcome {
        let text: String
        let blocks: [TranscriptTimedBlock]
    }

    /// 录完后的极速引擎（SpeechAnalyzer）终稿后处理：对已落盘 wav 整体转写，
    /// 成功则替换 SenseVoice 终稿（照 runDiarizationPostPass 的后处理模式）。
    /// 任何失败返回 nil → complete 回退 SenseVoice 终稿并注记，绝不丢文稿。
    /// 分离场景恒 SenseVoice：分离开启（含录音中途打开）时直接跳过。
    /// auto 模式：按本地终稿文本路由语言——单语言按该 locale 替换；
    /// 混说/粤语保留本地终稿并注记（本地引擎本就是混说唯一能识别的引擎）；其余 keep 静默保留。
    private func runAnalyzerFinalPass(audioURL: URL, senseVoiceText: String, operationID: UUID) async -> AnalyzerFinalPassOutcome? {
        guard isActive(operationID) else { return nil }
        guard !(diarizer != nil && diarizationEnabledProvider()) else { return nil }

        let transcriber: FileTranscribing?
        if let auto = engineAutoFinalPass {
            let installed = await auto.installedLocales()
            switch AnalyzerLocaleRouter.route(text: senseVoiceText, installedLocales: installed) {
            case .analyzer(let locale):
                transcriber = auto.transcriberForLocale(locale)
            case .keepSenseVoice(.mixed), .keepSenseVoice(.likelyCantonese):
                if isActive(operationID) {
                    engineNote = L("recording.note.autoMixedKeptLocal")
                }
                return nil
            case .keepSenseVoice(.notInstalled(let locale)):
                // 本次保留本地终稿；后台按需下载，装好后下次录音自动用极速
                auto.requestAssetInstall?(locale)
                return nil
            case .keepSenseVoice:
                return nil
            }
        } else {
            transcriber = engineFinalPassTranscriber
        }
        guard let transcriber, isActive(operationID) else { return nil }

        diarizationPhaseText = L("recording.status.analyzerPass")
        do {
            // 能回带时间块的转写器（生产 SpeechAnalyzerFileTranscriber）→ 图片按块精确定位；
            // 只实现 FileTranscribing 的（测试 mock）→ 单块（阶段 1 行为）
            if let timed = transcriber as? TimedFileTranscribing {
                let transcript = try await timed.transcribeTimed(url: audioURL) { _ in }
                guard isActive(operationID) else { return nil }
                return Self.makeAnalyzerOutcome(transcript)
            }
            let text = try await transcriber.transcribe(url: audioURL) { _ in }
            guard isActive(operationID) else { return nil }
            return Self.makeAnalyzerOutcome(TimedTranscript(text: text, blocks: []))
        } catch {
            NSLog("[VowKy][Recording] 极速引擎终稿失败，回退本地引擎终稿: \(error.logCode)")
            if isActive(operationID) {
                engineNote = L("recording.note.analyzerFallback")
            }
            return nil
        }
    }

    /// 时间块 → 合成器块；空文本 → nil；blocks 为空或拼回 != text → 单块退化（阶段 1 行为）。
    private static func makeAnalyzerOutcome(_ transcript: TimedTranscript) -> AnalyzerFinalPassOutcome? {
        let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !transcript.blocks.isEmpty, TimedTranscript.joined(transcript.blocks) == text {
            let blocks = transcript.blocks.map {
                TranscriptTimedBlock(
                    start: $0.start,
                    text: $0.text,
                    speakerLabel: nil,
                    startsParagraph: false,
                    joinsInline: !$0.afterNewline
                )
            }
            NSLog("[VowKy][Recording] 极速引擎终稿 %d 块", blocks.count)
            return AnalyzerFinalPassOutcome(text: text, blocks: blocks)
        }
        if !transcript.blocks.isEmpty {
            NSLog("[VowKy][Recording] 极速引擎时间块与文本不一致，退化为单块")
        }
        return AnalyzerFinalPassOutcome(
            text: text,
            blocks: [.init(start: 0, text: text, speakerLabel: nil, startsParagraph: false)]
        )
    }

    // MARK: - 字幕浮窗

    /// persist=false：仅会话内生效不写盘（Debug E2E 钩子用，避免污染用户的「记住上次选择」）。
    func setSubtitleEnabled(_ enabled: Bool, persist: Bool = true) {
        subtitleEnabled = enabled
        if persist {
            UserDefaults.standard.set(enabled, forKey: SubtitleDefaults.enabled)
        }
        syncSubtitle()
    }

    /// 开关 + 状态 + 最新段三因素合一：决定字幕显示/隐藏/更新。
    private func syncSubtitle() {
        let shouldShow = subtitleEnabled && state == .recording
        if shouldShow {
            pushSubtitleContent()
            subtitleController.show()
            bindSubtitleStream()
        } else {
            subtitleController.hide()
            subtitleCancellable = nil
            subtitlePacer.reset()
        }
    }

    /// 翻译开 → 订阅 coordinator 全部段落，交给 pacer 调度上屏（含译文状态刷新）。
    private func bindSubtitleStream() {
        subtitleCancellable = translationCoordinator?.$paragraphs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] paragraphs in
                let worthy = Self.subtitleWorthy(paragraphs)
                Self.debugSubtitleTrace("PARAS", worthy.map(\.text).joined(separator: "|"))
                self?.subtitlePacer.ingest(worthy)
            }
    }

    /// 翻译开 → 喂 coordinator 段落；翻译关 → 把转写全文合成「只显原文」段落喂 pacer。
    private func pushSubtitleContent() {
        if let coordinator = translationCoordinator {
            subtitlePacer.ingest(Self.subtitleWorthy(coordinator.paragraphs))
        } else {
            let update = lastStreamingUpdate
                ?? StreamingRecognitionUpdate(committedText: "", partialText: transcriptText, isFinal: false)
            subtitlePacer.ingest(Self.subtitleWorthy(plainParagraphs(of: update)))
        }
    }

    /// 字幕只播有实际内容的句子：纯标点/数字（静音噪声）一律过滤。
    private static func subtitleWorthy(_ paragraphs: [TranscriptParagraph]) -> [TranscriptParagraph] {
        paragraphs.filter { !TranslationCoordinator.isTrivialText($0.text) }
    }

    /// 字幕实录挂钩：每次真实上屏渲染时记一笔（时间基准与 elapsedSeconds 一致，不含暂停时长）。
    private func recordSubtitleDisplay(_ paragraph: TranscriptParagraph, isNewSentence: Bool) {
        subtitleDisplayRecorder.record(paragraph, isNewSentence: isNewSentence, at: effectiveRecordingSeconds)
    }

    /// 字幕实录落盘：整场没上过屏（未开字幕/零内容）不产文件；
    /// 非关键产物，写失败只记日志，绝不影响 complete 主流程。
    private func writeSubtitleLogIfNeeded(textURL: URL) {
        guard !subtitleDisplayRecorder.isEmpty else { return }
        let markdown = SubtitleDisplayRecorder.compose(
            records: subtitleDisplayRecorder.records,
            startedAt: recordingStartedAt,
            translation: translationConfig
        )
        do {
            try outputStore.writeTranscript(markdown, to: SubtitleDisplayRecorder.outputURL(for: textURL))
        } catch {
            NSLog("[VowKy][SubtitleLog] 字幕实录写入失败: \(error.logCode)")
        }
    }

    /// 翻译关时的字幕数据源：锚定切分全文（已显示短句不因标点漂移合并回改），
    /// 标记为跳过翻译（字幕不渲染译文行）。
    private func plainParagraphs(of update: StreamingRecognitionUpdate) -> [TranscriptParagraph] {
        let split = plainSplitter.split(committed: update.committedText, partial: update.partialText)
        return (split.committed + split.partial).enumerated().map { index, piece in
            TranscriptParagraph(
                id: "plain-\(index)",
                text: piece,
                isPartial: true,
                translation: .skippedSameLanguage
            )
        }
    }

    private func startRecordingPipeline(operationID: UUID) async {
        guard isActive(operationID) else { return }
        if !finalRecognizer.isReady {
            // helper 可能刚崩溃/被回收：先预热（respawn + handshake，阻塞到模型加载完）再判定
            await finalRecognizer.warmUp()
            guard isActive(operationID) else { return }
        }
        guard finalRecognizer.isReady else {
            fail(operationID: operationID, message: L("recording.error.modelNotReady"))
            return
        }

        do {
            let preparedOutput = try outputStore.prepareOutput(startedAt: Date())
            let writer = try WAVSampleFileWriter(url: preparedOutput.audioURL)

            var continuation: AsyncStream<[Float]>.Continuation!
            let audioStream = AsyncStream<[Float]> { streamContinuation in
                continuation = streamContinuation
            }
            sampleContinuation = continuation
            activePreparedOutput = preparedOutput
            preparedBaseName = preparedOutput.audioURL.deletingPathExtension().lastPathComponent

            audioRecorder.onSamplesCaptured = { [weak self] samples in
                continuation.yield(samples)
                let waveformBands = Self.displayWaveformBands(from: samples)
                Task { @MainActor in
                    guard let self else { return }
                    self.noteSamplesArrived()
                    // 波形重绘节流到 ~12fps：识别流不受影响（yield 在上面无条件执行）
                    let now = Date().timeIntervalSinceReferenceDate
                    guard now - self.lastWaveformUpdateAt >= 0.08 else { return }
                    self.lastWaveformUpdateAt = now
                    self.waveformBands = waveformBands
                }
            }
            try audioRecorder.startRecording()

            guard isActive(operationID) else {
                writer.finalize()
                deletePreparedOutput(preparedOutput)
                return
            }

            recordingStartedAt = preparedOutput.startedAt
            // 计时从后端真正开始采样算起（prepareOutput 之前的 startedAt 会早 0.1–2 s，图片锚点会系统性偏晚）；
            // recordingStartedAt / output.startedAt / 字幕实录表头仍用原 startedAt
            currentSegmentStartedAt = Date()
            state = .recording
            startTimer()
            syncSubtitle()

            let engine = RecordingTranscriptionEngine(
                finalRecognizer: finalRecognizer,
                writer: writer,
                sampleRate: 16_000
            )

            workerTask = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let result = try await engine.run(audioChunks: audioStream) { update in
                        self?.apply(update: update, operationID: operationID)
                    } finalizationProgress: { progress in
                        self?.applyFinalization(progress: progress, operationID: operationID)
                    }
                    // 说话人分离后处理（用户拍板：录完后一次性处理，不动录制中字幕冻结架构）。
                    // 任何失败返回 nil → complete 使用无标签原文稿，绝不丢文稿。
                    let diarized = await self?.runDiarizationPostPass(
                        audioURL: preparedOutput.audioURL,
                        sampleCount: writer.sampleCount,
                        operationID: operationID
                    )
                    // 极速引擎终稿替换（引擎快照为 SpeechAnalyzer 且无分离产出时）。
                    // wav 已由 engine.run 的 defer finalize，可整体转写。
                    var analyzerPass: AnalyzerFinalPassOutcome?
                    if diarized == nil {
                        analyzerPass = await self?.runAnalyzerFinalPass(
                            audioURL: preparedOutput.audioURL,
                            senseVoiceText: result.finalText,
                            operationID: operationID
                        )
                    }
                    // 后台图片复制排空后再合成 .md / 改名搬 .assets（保证含全部已选图片、搬目录时无在途写入）
                    await self?.awaitPendingImageWork(limit: self?.imageWorkLimit ?? 0)
                    await self?.complete(
                        result: result,
                        diarized: diarized,
                        analyzerPass: analyzerPass,
                        operationID: operationID
                    )
                } catch is CancellationError {
                    await self?.completeCancellation(operationID: operationID)
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    await self?.fail(operationID: operationID, message: message)
                }
            }

            startupTask = nil
        } catch {
            fail(operationID: operationID, message: error.localizedDescription)
        }
    }

    private func apply(update: StreamingRecognitionUpdate, operationID: UUID) {
        guard isActive(operationID) else { return }
        transcriptText = update.displayText
        lastStreamingUpdate = update
        translationCoordinator?.ingest(update: update)
        // 翻译关时无 coordinator 订阅驱动字幕，这里把按句拆分的全文喂给 pacer 调度
        if subtitleEnabled, state == .recording, translationCoordinator == nil {
            let paragraphs = Self.subtitleWorthy(plainParagraphs(of: update))
            Self.debugSubtitleTrace("PARAS", paragraphs.map(\.text).joined(separator: "|"))
            subtitlePacer.ingest(paragraphs)
        }
    }

    private func applyFinalization(progress: RecordingFinalizationProgress, operationID: UUID) {
        guard isActive(operationID) else { return }
        finalizationProgress = progress
    }

    /// 把草稿名应用到已 prepare 的输出：草稿清洗后为空 → 原样；
    /// 改名失败 → 记注记、原样返回（绝不因改名丢录音）。
    private func applyFileNameDraft(
        to prepared: PreparedRecordingTranscriptionOutput
    ) -> PreparedRecordingTranscriptionOutput {
        guard let desired = RecordingTranscriptionOutputStore.sanitizedBaseName(fileNameDraft) else {
            return prepared
        }
        do {
            return try outputStore.renameOutput(prepared, toBaseName: desired)
        } catch {
            NSLog("[VowKy][Recording] 文件改名失败，沿用默认名: \(error.logCode)")
            fileNameNote = L("recording.note.renameFailed")
            return prepared
        }
    }

    private func complete(
        result: RecordingTranscriptionResult,
        diarized: DiarizedTranscript? = nil,
        analyzerPass: AnalyzerFinalPassOutcome? = nil,
        operationID: UUID
    ) {
        guard isActive(operationID), var preparedOutput = activePreparedOutput else { return }

        // 此刻 writer 已 finalize（句柄关闭、.inprogress 侧车已删）、.md 尚未写：
        // 唯一能安全搬 .wav 的窗口。之后全部下游（.md / 历史库 / 字幕实录 / 双语）都用新 URL。
        let renamed = applyFileNameDraft(to: preparedOutput)
        let customNameApplied = renamed != preparedOutput
        preparedOutput = renamed
        // scheduleBilingualTranscriptSave 从 activePreparedOutput 取 textURL，必须同步改过去
        activePreparedOutput = preparedOutput

        stopTimer()
        resetFinalizationState()
        audioRecorder.onSamplesCaptured = nil
        sampleContinuation = nil
        subtitleController.hide()
        subtitleCancellable = nil
        subtitlePacer.reset()

        // 主文稿用带标签版本（分离成功时）；翻译管线只吃无标签文本
        // （AnchoredParagraphSplitter/字幕/双语对照均不容说话人前缀——这里是唯一分流闸门）。
        // 分离成功时窗口/翻译用同源 displaySegments（与落盘 .md 同一批识别结果），
        // 不再用整段长解码的 result.finalText——两者可能质量悬殊（2026-08-02 P0）。
        // 终稿优先级：labeled（分离） > analyzerPass（极速引擎替换，text 恒非空） > SenseVoice plain。
        let plainText = analyzerPass?.text ?? result.finalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let labeled = diarized?.labeledText.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalText = (labeled?.isEmpty == false) ? labeled! : plainText

        // 终稿带时间块（与 finalText 同优先级）：分离 > 极速引擎时间块（不一致/无时间 → 单块）> SenseVoice 分块
        let timedBlocks: [TranscriptTimedBlock]
        if labeled?.isEmpty == false, let diarized {
            timedBlocks = diarized.timedBlocks
        } else if let analyzerPass {
            timedBlocks = analyzerPass.blocks
        } else {
            timedBlocks = result.finalSegments
        }
        // 图片只进落盘 .md（链接按改名后的基名生成）；窗口/历史/翻译/字数一律纯文本。
        // 零图片时直接写 finalText，与改动前逐字节一致。
        let markdown = insertedImages.isEmpty
            ? finalText
            : RecordingTranscriptComposer.compose(
                blocks: timedBlocks,
                images: insertedImages,
                textURL: preparedOutput.textURL
            )

        do {
            try outputStore.writeTranscript(markdown, to: preparedOutput.textURL)
            transcriptText = finalText

            // 有效录音时长（不含暂停、不含最终稿生成耗时）
            let duration = effectiveRecordingSeconds
            output = RecordingTranscriptionOutput(
                textURL: preparedOutput.textURL,
                audioURL: preparedOutput.audioURL,
                startedAt: preparedOutput.startedAt,
                duration: duration,
                characterCount: finalText.count
            )
            if !finalText.isEmpty {
                resultRecorder(finalText)
                metadataRecorder?(
                    finalText,
                    Self.makeRecordingMetadata(
                        audioURL: preparedOutput.audioURL,
                        markdownURL: preparedOutput.textURL,
                        duration: duration
                    )
                )
            }

            state = .completed
            statusMessage = nil
            var doneData: [String: Any] = [
                "duration_s": Int(duration),
                "char_count": finalText.count,
                "diar": (diarizer != nil && diarizationEnabledProvider()) ? 1 : 0,
                "speakers": lastDiarizationSpeakerCount,
                "engine": analyzerPass != nil ? "sa" : "sv",
                "src": activeAudioSource.rawValue,
            ]
            if diarizationNote != nil {
                doneData["diar_fallback"] = 1
            }
            if engineNote != nil {
                doneData["sa_fallback"] = 1
            }
            if customNameApplied {
                // 只记 0/1，绝不上报文件名
                doneData["named"] = 1
            }
            if !insertedImages.isEmpty {
                // 只记数量，绝不上报文件名
                doneData["images"] = insertedImages.count
            }
            AnalyticsService.shared.track("rec_transcribe_done", data: doneData)

            writeSubtitleLogIfNeeded(textURL: preparedOutput.textURL)

            // 最终稿整稿重新送译，得到双语终态。分离成功=同源段落（带显示标签）；
            // 否则=plain 终稿单段。lastFinalSegments 同时供「完成态中途开翻译」复用。
            if diarized != nil, labeled?.isEmpty == false {
                lastFinalSegments = diarized!.displaySegments
            } else if !plainText.isEmpty {
                lastFinalSegments = [.init(speakerLabel: nil, text: plainText)]
            } else {
                lastFinalSegments = []
            }
            if !lastFinalSegments.isEmpty {
                translationCoordinator?.ingestFinal(segments: lastFinalSegments)
                scheduleBilingualTranscriptSave()
            }

            // 「修复并重新开始录音」：文稿已落盘才登记重启。必须赶在下面
            // clearActiveOperation → endRecordingTranscription 之前，回到空闲时重启才会生效。
            if restartAfterSuccessfulSave {
                restartAfterSuccessfulSave = false
                let outcome = appState.requestAudioSelfHeal(
                    reason: .recordingDigitalZero(atStart: false),
                    restartRecordingSource: activeAudioSource
                )
                if outcome == .throttled {
                    statusMessage = L("recording.micZero.manualRestartWarning")
                }
            }

            // 两段写盘：相对链接版 .md 已落盘（文字不丢），此刻再后台把图片内嵌进 .md 并原子改写
            if embedImagesProvider(), !insertedImages.isEmpty, let output {
                scheduleImageEmbedding(output: output, images: insertedImages, markdown: markdown)
            }
        } catch {
            // 保存失败绝不重启：窗口、失败提示与已落盘音频都要留给用户
            restartAfterSuccessfulSave = false
            state = .failed(L("recording.error.saveFailed", error.localizedDescription))
        }

        clearActiveOperation(operationID: operationID)
    }

    /// 两段写盘第二段：后台编码 → 原子改写 .md 为引用式 data URI；失败/超预算的张改绝对路径并注记。
    /// 改写不依赖 VM 存活（用户关窗口 VM 即释放，文稿仍须写完）：只有转圈与注记两处弱引用 self。
    private func scheduleImageEmbedding(output: RecordingTranscriptionOutput, images: [RecordingImageAnchor], markdown: String) {
        isEmbeddingImages = true
        let textURL = output.textURL
        let directory = output.assetsDirectoryURL
        let fileURLs = images.map { directory.appendingPathComponent($0.fileName) }
        let labels = images.map(RecordingTranscriptComposer.referenceLabel(for:))
        let baseBytes = markdown.utf8.count
        let embedBatch = imageEmbedBatch
        let store = outputStore                                       // 值类型快照，不经 self
        imageEmbeddingTask = Task { [weak self] in                   // 继承 MainActor；编码在 detached 里
            defer { self?.isEmbeddingImages = false }
            let started = Date()
            let result = await Task.detached(priority: .userInitiated) { embedBatch(fileURLs, labels, baseBytes) }.value
            guard RecordingTranscriptionViewModel.rewriteTranscriptWithEmbeddedImages(
                result: result, images: images, markdown: markdown, textURL: textURL, store: store
            ) else { return }
            let missing = result.overBudget.count + result.failed.count
            // 注记只给仍在显示这一场产物的窗口：新一场已经 start() 后不把上一场的注记带进去
            if missing > 0, self?.output?.textURL == textURL {
                self?.imageNote = L("recording.note.imageEmbedPartial", missing)
            }
            NSLog(
                "[VowKy][RecordingImages] 内嵌 %ld/%ld 张（长边 %ld px），耗时 %ld ms",
                result.dataURIs.count, images.count, result.maxPixelUsed,
                Int(Date().timeIntervalSince(started) * 1000)
            )
        }
    }

    /// 第二段改写本体（不触及任何 VM 实例状态）。磁盘内容必须逐字节等于完成瞬间写出的相对链接版才改写：
    /// 用户已打开 .md 改过正文、或已挪走/删掉 → 跳过（绝不覆盖用户修改，挪走的是相对链接版，已接受）。返回是否已改写。
    private static func rewriteTranscriptWithEmbeddedImages(
        result: RecordingImageEmbedder.BatchResult,
        images: [RecordingImageAnchor],
        markdown: String,
        textURL: URL,
        store: RecordingTranscriptionOutputStore
    ) -> Bool {
        guard let current = try? Data(contentsOf: textURL), current == Data(markdown.utf8) else {
            NSLog("[VowKy][RecordingImages] 文稿已被外部修改或挪走，跳过内嵌改写")
            return false
        }
        var uris: [UUID: String] = [:]
        for (index, uri) in result.dataURIs where images.indices.contains(index) {
            uris[images[index].id] = uri
        }
        let rewritten = RecordingTranscriptComposer.embedReferences(
            into: markdown, images: images, textURL: textURL, dataURIs: uris
        )
        do {
            try store.writeTranscript(rewritten, to: textURL)
        } catch {
            NSLog("[VowKy][RecordingImages] 内嵌改写失败，保留相对链接版: \(error.logCode)")
            return false
        }
        return true
    }

    /// 单测/验收等待第二段完成
    func awaitImageEmbedding() async {
        await imageEmbeddingTask?.value
    }

    /// `activePreparedOutput` 在 `clearActiveOperation` 中会被清空；用 `output` 重建一个供完成后的双语落盘使用。
    private func lastPreparedFromOutput() -> PreparedRecordingTranscriptionOutput? {
        guard let output else { return nil }
        return PreparedRecordingTranscriptionOutput(
            textURL: output.textURL,
            audioURL: output.audioURL,
            startedAt: output.startedAt
        )
    }

    private func completeCancellation(operationID: UUID) {
        guard isActive(operationID) else { return }
        restartAfterSuccessfulSave = false
        resetFinalizationState()
        deletePreparedOutput(activePreparedOutput)
        state = .cancelled
        clearActiveOperation(operationID: operationID)
    }

    private func fail(operationID: UUID, message: String) {
        guard isActive(operationID) else { return }
        restartAfterSuccessfulSave = false
        stopTimer()
        resetFinalizationState()
        if state == .recording || state == .paused || state == .finishing {
            _ = audioRecorder.stopRecording()
        }
        audioRecorder.onSamplesCaptured = nil
        (audioRecorder as? SystemAudioSilenceReporting)?.onSystemAudioSilenceChange = nil
        (audioRecorder as? MicDigitalZeroReporting)?.onMicDigitalZeroChange = nil
        sampleContinuation?.finish()
        sampleContinuation = nil
        systemAudioSilenceWarning = false
        micZeroWarning = nil
        // 失败时保留音频，仅清理空的 txt；引擎的 defer 已经 finalize 过 wav header。
        let prepared = activePreparedOutput
        if let prepared {
            try? FileManager.default.removeItem(at: prepared.textURL)
            if let size = (try? FileManager.default.attributesOfItem(atPath: prepared.audioURL.path))?[.size] as? Int,
               size > 44 {
                recoveredAudioURL = prepared.audioURL
            } else {
                // 没有有效音频，wav 文件也清掉（插入的图片目录随之清掉；音频保留时图片目录也保留）
                try? FileManager.default.removeItem(at: prepared.audioURL)
                try? FileManager.default.removeItem(at: prepared.assetsDirectoryURL)
            }
        }
        state = .failed(message)
        statusMessage = nil
        // 在途批次由串行链按 isActive 失效自行清理（按孤儿删除）；不清 imageWorkChain
        pendingImageInsertions = 0
        pendingImageFiles = 0
        AnalyticsService.shared.track("rec_transcribe_fail")
        clearActiveOperation(operationID: operationID)
    }

    private func clearActiveOperation(operationID: UUID) {
        guard activeOperationID == operationID else { return }
        startupTask = nil
        workerTask = nil
        activeOperationID = nil
        activePreparedOutput = nil
        preparedBaseName = nil
        audioLevel = 0
        subtitleController.hide()
        subtitleCancellable = nil
        subtitlePacer.reset()
        appState.endRecordingTranscription()
    }

    private func isActive(_ operationID: UUID) -> Bool {
        activeOperationID == operationID
    }

    private func noteSamplesArrived() {
        lastSamplesAt = ProcessInfo.processInfo.systemUptime
        guard isReportingNoSamples else { return }
        isReportingNoSamples = false
        if activeAudioSource == .system { systemAudioSilenceWarning = false } else { micZeroWarning = nil }
    }

    private func checkSamplesStillArriving() {
        // 已经有提醒亮着就不插手：撤不撤由亮它的那一处定
        let alreadyWarned = activeAudioSource == .system ? systemAudioSilenceWarning : micZeroWarning != nil
        guard state == .recording, !isReportingNoSamples, !alreadyWarned,
              ProcessInfo.processInfo.systemUptime - lastSamplesAt >= noSamplesLimit else { return }
        isReportingNoSamples = true
        CrashLogger.log("[Recording] no samples for \(Int(noSamplesLimit))s, source=\(activeAudioSource)")
        if activeAudioSource == .system {
            systemAudioSilenceWarning = true
        } else {
            selfHealNote = nil
            micZeroWarning = appState.isAudioSelfHealAvailable ? .repairable : .manualRestart
        }
    }

    private func startTimer() {
        stopTimer()
        lastSamplesAt = ProcessInfo.processInfo.systemUptime
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.elapsedSeconds = self.effectiveRecordingSeconds
                self.audioLevel = self.audioRecorder.audioLevel
                self.checkSamplesStillArriving()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func startFinalizationTimer() {
        stopFinalizationTimer()
        finalizationStartedAt = Date()
        finalizationElapsedSeconds = 0
        finalizationTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let startedAt = self.finalizationStartedAt else { return }
                self.finalizationElapsedSeconds = Date().timeIntervalSince(startedAt)
            }
        }
    }

    private func stopFinalizationTimer() {
        finalizationTimer?.invalidate()
        finalizationTimer = nil
    }

    private func resetFinalizationState() {
        stopFinalizationTimer()
        finalizationStartedAt = nil
        finalizationElapsedSeconds = 0
        finalizationProgress = nil
        diarizationPhaseText = nil
    }

    var finalizationFraction: Double? {
        guard let p = finalizationProgress, p.total > 0 else { return nil }
        return min(1, Double(p.completed) / Double(p.total))
    }

    var finalizationETAText: String? {
        guard let p = finalizationProgress else { return nil }
        guard p.inputClosed, p.completed >= 2, p.total > p.completed,
              finalizationElapsedSeconds > 0 else {
            return L("recording.eta.estimating")
        }
        let perSegment = finalizationElapsedSeconds / Double(p.completed)
        let remaining = Int((Double(p.total - p.completed) * perSegment).rounded())
        if remaining < 1 { return L("recording.eta.almostDone") }
        if remaining < 60 { return L("recording.eta.seconds", remaining) }
        let mins = remaining / 60
        let secs = remaining % 60
        return secs == 0 ? L("recording.eta.minutes", mins) : L("recording.eta.minutesSeconds", mins, secs)
    }

    var finalizationDurationText: String {
        let totalSeconds = max(0, Int(finalizationElapsedSeconds.rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    var finalizationSegmentText: String? {
        guard let p = finalizationProgress else { return nil }
        if p.total == 0 {
            return L("recording.segment.preparing")
        }
        return L("recording.segment.progress", p.completed, p.total)
    }

    nonisolated static func displayWaveformBands(from samples: [Float]) -> [RecordingWaveformBand] {
        guard !samples.isEmpty else { return silentWaveformBands }

        var peak: Float = 0
        for sample in samples {
            peak = max(peak, abs(sample))
        }
        guard peak >= 0.01 else {
            return silentWaveformBands
        }

        let gain = min(24, max(6, 0.78 / peak))
        let bucketSize = max(1, Int(ceil(Double(samples.count) / Double(waveformBandCount))))

        return (0..<waveformBandCount).map { bucketIndex in
            let start = bucketIndex * bucketSize
            let end = min(samples.count, start + bucketSize)
            guard start < end else {
                return RecordingWaveformBand(positive: 0, negative: 0)
            }

            var positivePeak: Float = 0
            var negativePeak: Float = 0
            for sample in samples[start..<end] {
                let scaled = sample * gain
                if scaled >= 0 {
                    positivePeak = max(positivePeak, scaled)
                } else {
                    negativePeak = max(negativePeak, abs(scaled))
                }
            }

            return RecordingWaveformBand(
                positive: min(1, positivePeak),
                negative: min(1, negativePeak)
            )
        }
    }

    private func deletePreparedOutput(_ preparedOutput: PreparedRecordingTranscriptionOutput?) {
        guard let preparedOutput else { return }
        try? FileManager.default.removeItem(at: preparedOutput.textURL)
        try? FileManager.default.removeItem(at: preparedOutput.audioURL)
        try? FileManager.default.removeItem(at: preparedOutput.assetsDirectoryURL)
    }
}

