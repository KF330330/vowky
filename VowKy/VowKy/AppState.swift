import AppKit
import Foundation
import Combine

@MainActor
final class AppState: ObservableObject {

    // MARK: - State Enum

    enum State: Equatable {
        case loading
        case idle
        case recording
        case recognizing
        case outputting
    }

    // MARK: - Published Properties

    @Published var state: State = .idle {
        didSet { releaseVoiceInputWaitersIfIdle(); attemptSelfHealIfIdle(); attemptLaunchRecordingRestartIfIdle() }
    }
    @Published var errorMessage: String?
    @Published var lastResult: String?
    @Published var recentResults: [String] = [] // 最近 3 次识别结果
    @Published var isFileTranscriptionInProgress = false
    @Published var isRecordingTranscriptionInProgress = false

    /// 后台文件转录的「礼让闸」等待者：实时语音输入活动(录音/识别)期间，文件转录在每个分块前挂起到此，
    /// 回到 .idle 时一次性放行。让出共用 helper，保证语音输入低延迟、不与文件分块争抢引擎。
    private var voiceInputWaiters: [CheckedContinuation<Void, Never>] = []

    // MARK: - Dependencies

    private let speechRecognizer: SpeechRecognizerProtocol
    let audioRecorder: AudioRecorderProtocol
    private let permissionChecker: PermissionCheckerProtocol
    private let backupService: AudioBackupProtocol?
    /// 固定 locale 的极速识别器提供者。默认全自动策略后生产不再注入（恒 nil），
    /// 保留注入缝供单测覆盖「固定引擎优先→回落」契约。
    private let analyzerDictationRecognizerProvider: () -> SpeechRecognizerProtocol?
    /// auto 模式（语言=「自动」，lazy sticky）听写上下文提供者：引擎为 SpeechAnalyzer 且选「自动」时返回上下文，否则 nil。
    private let analyzerAutoDictationProvider: () -> AnalyzerAutoDictationContext?

    /// Optional services wired during setup()
    var hotkeyManager: HotkeyManager?
    var textOutputService: TextOutputService?
    var recordingPanel: RecordingPanel?
    private var remoteInsertReceiver: RemoteInsertReceiver?

    /// Timestamp when recording started (for duration tracking)
    private var recordingStartTime: Date?
    private var workspaceActivationObserver: NSObjectProtocol?
    private var lastTextInsertionTarget: NSRunningApplication?

    // MARK: - 音频卡死自愈

    /// 已决定重启、但还在等空闲窗口（录音/识别中不能重启，否则用户说的话直接没了）。
    private(set) var pendingSelfHeal = false
    /// 已排队重启的缓冲时长（随请求原因而定）。
    private var pendingSelfHealDelay: TimeInterval = AudioSelfHealPolicy.relaunchDelay
    /// 重启后要以同一来源自动重新开录的录音来源；nil = 不重开。
    private(set) var pendingRecordingRestartSource: RecordingAudioSource?
    private var selfHealTask: Task<Void, Never>?
    /// 单测缝：默认真重启。
    var selfHealRelaunch: () -> Void = { AppRelauncher.relaunch() }
    /// 单测缝：默认真 UserDefaults（节流时间戳要跨进程存活）。
    var selfHealDefaults: UserDefaults = .standard
    /// 单测缝：默认真时钟。
    var selfHealNow: () -> Date = Date.init

    /// 本次启动消费到的「自愈重启后以同一来源自动重新开录」来源；打开录音窗后清空。
    private var launchRecordingRestartSource: RecordingAudioSource?
    /// 启动钩子就绪标志：`state` 的 didSet 会先于 `checkForRecovery()` 触发，就绪前一律不开录音窗。
    private var launchRestartArmed = false
    /// 单测缝：默认打开录音窗并以给定来源自动开录。
    var openRecordingWindowForRestart: @MainActor (AppState, RecordingAudioSource) -> Void = { appState, source in
        RecordingTranscriptionWindowController.shared.showWindow(appState: appState) {
            $0.startAfterSelfHeal(source: source)
        }
    }

    // MARK: - Init

    init(
        speechRecognizer: SpeechRecognizerProtocol,
        audioRecorder: AudioRecorderProtocol,
        permissionChecker: PermissionCheckerProtocol,
        backupService: AudioBackupProtocol? = nil,
        analyzerDictationRecognizerProvider: (() -> SpeechRecognizerProtocol?)? = nil,
        analyzerAutoDictationProvider: (() -> AnalyzerAutoDictationContext?)? = nil
    ) {
        self.speechRecognizer = speechRecognizer
        self.audioRecorder = audioRecorder
        self.permissionChecker = permissionChecker
        self.backupService = backupService
        // 默认惰性（恒 nil = 纯 SenseVoice）；此缝现仅单测注入（生产走 auto provider）。
        // 绝不在这里内嵌读真实 UserDefaults 的默认——单测大量直接构造 AppState，
        // 会随用户当前引擎设置漂移甚至在测试宿主里拉起真 SpeechAnalyzer。
        self.analyzerDictationRecognizerProvider = analyzerDictationRecognizerProvider ?? { nil }
        // 同上 DI 红线：默认惰性恒 nil；生产端显式注入 liveAnalyzerAutoDictationProvider()。
        self.analyzerAutoDictationProvider = analyzerAutoDictationProvider ?? { nil }
        hotkeyConfigObserver = NotificationCenter.default.publisher(for: HotkeyConfig.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// 生产用 auto 模式听写上下文（lazy sticky）——快速模式下的唯一听写极速入口
    /// （2026-08-04 用户拍板：默认标准速度恒本地，设置页切快速后 SA 可用即生效）。
    /// SA 实例按 locale 字典缓存（至多四候选）；sticky 存 UserDefaults（跨启动保留）。
    /// installedLocales 只在后台检测/回落路径消费（不在极速出字关键路径），每次现查不缓存。
    static func liveAnalyzerAutoDictationProvider() -> () -> AnalyzerAutoDictationContext? {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            var recognizers: [String: SpeechRecognizerProtocol] = [:]
            let recognizerFor: (String) -> SpeechRecognizerProtocol? = { locale in
                if let cached = recognizers[locale] { return cached }
                let recognizer = SpeechAnalyzerSpeechRecognizer(localeIdentifier: locale)
                recognizers[locale] = recognizer
                return recognizer
            }
            return {
                guard SpeechEngineConfigStore.autoPolicyActive(diarizationOn: false) else {
                    return nil
                }
                var context = AnalyzerAutoDictationContext(
                    recognizerForLocale: recognizerFor,
                    stickyLocale: { SpeechEngineConfigStore.autoStickyLocale() },
                    updateStickyLocale: { SpeechEngineConfigStore.saveAutoStickyLocale($0) },
                    installedLocales: {
                        await SpeechAnalyzerAssetStatus.installedSubset(
                            of: SpeechEngineConfigStore.autoRoutableLocales
                        )
                    },
                    scheduleDetection: { work in Task { await work() } },
                    requestAssetInstall: { locale in
                        Task { @MainActor in SpeechAnalyzerAssetAutoInstaller.requestInstall(locale) }
                    }
                )
                // 低置信回落取数管道：p10 由 SpeechAnalyzerSpeechRecognizer 聚合(时长加权)
                context.recognizeWithConfidence = { locale, samples, sampleRate in
                    guard let recognizer = recognizerFor(locale) as? SpeechAnalyzerSpeechRecognizer else {
                        return nil
                    }
                    guard let result = await recognizer.recognizeWithConfidence(
                        samples: samples, sampleRate: sampleRate
                    ) else { return nil }
                    return (result.text, result.confidence?.p10)
                }
                return context
            }
        }
        #endif
        return { nil }
    }

    /// 听写识别统一入口（热键主流程与崩溃恢复共用）：
    /// 「自动」模式（lazy sticky）→ AnalyzerAutoDictation 编排：极速按上一句语言立即出字，
    /// 本地引擎后台检测本句语言、只影响下一句（用户拍板「极速优先」2026-08-02）；
    /// 固定 locale 模式先试极速引擎——返回 nil（资产未装/会话失败）即回落；
    /// 否则/回落走原封不动的 SenseVoice 路径（含 helper 崩溃重试一次）。
    /// 音频保全判据不变：调用方仍只看 speechRecognizer.isReady（SenseVoice transport 状态），
    /// 极速引擎单独失败绝不触发保全（回落后由 SenseVoice 结果决定）。
    private func recognizeForDictation(samples: [Float]) async -> String? {
        if let autoContext = analyzerAutoDictationProvider() {
            return await AnalyzerAutoDictation.recognize(
                samples: samples,
                sampleRate: 16000,
                senseVoice: { [weak self] in await self?.senseVoiceRecognizeInChunks(samples: $0) ?? nil },
                context: autoContext
            )
        }
        if let analyzer = analyzerDictationRecognizerProvider() {
            if let text = await analyzer.recognize(samples: samples, sampleRate: 16000) {
                return text
            }
            CrashLogger.log("[Recognize] SpeechAnalyzer dictation failed, falling back to SenseVoice")
        }
        return await senseVoiceRecognizeInChunks(samples: samples)
    }

    /// SenseVoice 识别（含 helper 崩溃重试一次），手动/auto 两路共用；保全判据（isReady）唯一来源不动。
    private func senseVoiceRecognizeWithRetry(samples: [Float]) async -> String? {
        var result = await speechRecognizer.recognize(samples: samples, sampleRate: 16000)
        // nil + isReady=false ⇒ 传输/helper 失败（transport 失败路径都会同步清 readyState），
        // 重试一次让 transport 自动 respawn helper；nil + isReady=true ⇒ 真没识别到内容。
        if result == nil && !speechRecognizer.isReady {
            CrashLogger.log("[Recognize] Infra failure (helper down), retrying once...")
            result = await speechRecognizer.recognize(samples: samples, sampleRate: 16000)
        }
        return result
    }

    /// 标准引擎一次听超过 30 秒会丢字，严重时整段写成碎片（见 `RecordingTranscriptionEngine`）：说得快、混英文、背后有人说话时，
    /// 合成语音量过，整段给比切开给少写一到两成（2026-12-26）。所以长话在安静处切成 30 秒以内的几段；30 秒以内和原来一样。
    private func senseVoiceRecognizeInChunks(samples: [Float]) async -> String? {
        guard samples.count > 30 * 16_000 else { return await senseVoiceRecognizeWithRetry(samples: samples) }
        var chunks = FileTranscriptionService.makeChunks(
            samples: samples, sampleRate: 16_000, targetDuration: 27, lowEnergyThreshold: .infinity   // 环境吵也别从字中间切开
        ).map(\.samples)
        // 最后剩下不到半秒的并进前一块（加起来仍不到 30 秒）：太短的声音单独给它，会凭空写字
        if chunks.count > 1, let tail = chunks.last, tail.count < 8_000 {
            chunks.removeLast()
            chunks[chunks.count - 1] += tail
        }
        var parts: [String] = []
        for chunk in chunks {
            if let part = await senseVoiceRecognizeWithRetry(samples: chunk) {
                parts.append(part)
            } else if !speechRecognizer.isReady {
                return nil   // 识别进程坏了：不交半截，照原来的办法把整段录音留下来
            }
        }
        return parts.isEmpty ? nil : Self.joinDictationParts(parts)
    }

    /// 各段拼回一句：中文直接接，两边都是英文、数字时补一个空格。
    static func joinDictationParts(_ parts: [String]) -> String {
        parts.reduce(into: "") { whole, part in
            if let last = whole.last, let first = part.first, last.isASCII, first.isASCII,
               !last.isWhitespace, first.isLetter || first.isNumber {
                whole += " "
            }
            whole += part
        }
    }

    // MARK: - Setup (called once at app launch)

    /// - Parameter skipHotkey: 新手引导期间跳过热键创建，避免触发系统辅助功能对话框
    func setup(skipHotkey: Bool = false) {
        CrashLogger.log("[AppState] setup() start, skipHotkey: \(skipHotkey)")

        // 自愈重启后的「自动重新开录」标记：开头同步消费（一次性），新手引导期间直接丢弃
        consumeLaunchRecordingRestartMarker(onboardingComplete: !skipHotkey)

        // 0. Open history database
        HistoryStore.shared.open()
        CrashLogger.log("[AppState] HistoryStore opened")
        startApplicationFocusTracking()

        // 1. 预热进程外语音 helper(spawn + 加载模型)。helper 自行加载模型,
        //    warmUp() 会等到 handshake 就绪;就绪后再切到 .idle 并尝试崩溃恢复。
        state = .loading
        CrashLogger.log("[AppState] Warming up speech helper...")
        if let remote = speechRecognizer as? RemoteSpeechRecognizer {
            Task.detached(priority: .userInitiated) {
                await remote.warmUp()
                CrashLogger.log("[AppState] Speech helper ready")
                await MainActor.run {
                    self.state = .idle
                    self.checkForRecovery()
                    self.armLaunchRecordingRestart()
                }
            }
        } else {
            state = .idle
            checkForRecovery()
            armLaunchRecordingRestart()
        }

        // 2. Wire backup service to audio recorder
        if let recorder = audioRecorder as? AudioRecorder {
            recorder.backupService = backupService
            recorder.onWedged = { [weak self] phase in
                Task { @MainActor in self?.handleAudioWedged(phase: phase) }
            }
        }

        // 3. Create recording panel
        recordingPanel = RecordingPanel(appState: self)

        // 4. Create text output service
        textOutputService = TextOutputService()
        startRemoteInsertReceiver()

        // 5. Wire hotkey manager (skip during onboarding to avoid system dialog)
        if !skipHotkey {
            startHotkey()
        }
        #if DEBUG
        setupDebugRecordingHooks()
        #endif
        CrashLogger.log("[AppState] setup() complete")
        print("[VowKy][AppState] setup() complete, skipHotkey: \(skipHotkey)")
    }

    /// 接收别的 Mac 经 ssh 交过来的听写结果，在本机打到光标处；带编号的打完给发送端回执（见 `RemoteInsert`、`RemoteInsertReceiver`）。
    /// 偏好里没打开接收就不理、也不回（每次收到时现读，改偏好不用重启）；日志只记字数。
    private func startRemoteInsertReceiver() {
        let receiver = RemoteInsertReceiver(
            isTrusted: { [permissionChecker] in permissionChecker.isAccessibilityGranted() },
            insert: { [weak self] text, startBy in
                let service = self?.textOutputService ?? TextOutputService()
                switch await service.insertText(text, source: .forwarded(startBy: startBy)) {
                case .done: return nil
                case .expired: return .expired
                case .failed: return .notTyped
                }
            }
        )
        remoteInsertReceiver = receiver
        DistributedNotificationCenter.default().addObserver(
            forName: RemoteInsert.notificationName, object: nil, queue: .main
        ) { note in
            MainActor.assumeIsolated { receiver.handle(note.userInfo) }
        }
    }

    #if DEBUG
    /// 自动化 E2E 钩子（仅 Debug 构建）：通过分布式通知远程驱动录音转写窗，
    /// 供脚本化验证字幕/转写行为，不依赖脆弱的 GUI 自动化。
    private func setupDebugRecordingHooks() {
        let center = DistributedNotificationCenter.default()
        let pairs: [(String, (RecordingTranscriptionViewModel) -> Void)] = [
            ("com.vowky.debug.recording.start", { $0.setSubtitleEnabled(true, persist: false); $0.start() }),
            ("com.vowky.debug.recording.stop", { $0.stop() }),
            ("com.vowky.debug.recording.cancel", { $0.cancel() }),
        ]
        for (name, action) in pairs {
            center.addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    RecordingTranscriptionWindowController.shared.showWindow(appState: self)
                    if let viewModel = RecordingTranscriptionWindowController.shared.activeViewModel {
                        action(viewModel)
                    }
                }
            }
        }

        // 录音窗插入图片：userInfo["paths"] 为 \n 分隔的绝对路径，按当前时刻插入（不弹选择器）。
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.recording.insertImages"),
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                RecordingTranscriptionWindowController.shared.showWindow(appState: self)
                guard let paths = note.userInfo?["paths"] as? String else { return }
                let urls = paths.split(separator: "\n")
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                    .map { URL(fileURLWithPath: $0) }
                RecordingTranscriptionWindowController.shared.activeViewModel?.insertImages(urls: urls)
            }
        }

        // 文件/链接转写窗：show 打开窗口；addURL 用 userInfo["url"] 入队一条链接任务（脚本化验证链接转写 UI）。
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.fileTranscription.show"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                FileTranscriptionWindowController.shared.showWindow(appState: self)
            }
        }
        // 听写：toggle 等同按一次听写快捷键（开始/停止）；insertText 把 userInfo["text"] 按真实出字路径打到当前前台程序。
        // 供脚本化验证出字（如隔着屏幕共享落到远端光标处），不用合成快捷键。
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.dictation.toggle"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleHotkeyToggle() }
        }
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.insertText"),
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let text = note.userInfo?["text"] as? String else { return }
                let service = self.textOutputService ?? TextOutputService()
                Task { @MainActor in await service.insertText(text) }
            }
        }

        center.addObserver(
            forName: Notification.Name("com.vowky.debug.fileTranscription.addURL"),
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                FileTranscriptionWindowController.shared.showWindow(appState: self)
                let url = (note.userInfo?["url"] as? String) ?? "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
                FileTranscriptionWindowController.shared.activeViewModel?.appendURLJobs(rawText: url)
            }
        }
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.fileTranscription.addFile"),
            object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                FileTranscriptionWindowController.shared.showWindow(appState: self)
                guard let path = note.userInfo?["path"] as? String else { return }
                FileTranscriptionWindowController.shared.activeViewModel?
                    .appendJobs(urls: [URL(fileURLWithPath: path)])
            }
        }
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.fileTranscription.start"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard self != nil else { return }
                FileTranscriptionWindowController.shared.activeViewModel?.startTranscription()
            }
        }

        // 设置窗：直接打开，供脚本化截图验证设置 UI（引擎选择器等）。
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.settings.show"),
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                SettingsWindowController.shared.showWindow(appState: self)
            }
        }

        // 转录/录音历史窗：直接打开，供脚本化截图验证「历史」窗口 UI。
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.transcriptionHistory.showFile"),
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                TranscriptionHistoryWindowController.shared.showWindow(filter: .file)
            }
        }
        center.addObserver(
            forName: Notification.Name("com.vowky.debug.transcriptionHistory.showRecording"),
            object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                TranscriptionHistoryWindowController.shared.showWindow(filter: .recording)
            }
        }
    }
    #endif

    /// 创建并启动热键管理器（新手引导完成后调用）
    func startHotkey() {
        guard hotkeyManager == nil else {
            CrashLogger.log("[AppState] startHotkey() skipped, already initialized")
            print("[VowKy][AppState] startHotkey() skipped, already initialized")
            return
        }
        let config = HotkeyConfig.current
        CrashLogger.log("[AppState] startHotkey() config: \(config.displayName) (keyCode=\(config.keyCode))")
        let hotkeyMgr = HotkeyManager()
        hotkeyMgr.onHotkeyPressed = { [weak self] in
            self?.handleHotkeyToggle()
        }
        hotkeyMgr.onHotkeyReleased = { [weak self] in
            self?.handleHotkeyRelease()
        }
        hotkeyMgr.onCancelPressed = { [weak self] in
            self?.cancelRecording()
        }
        hotkeyMgr.shouldInterceptCancel = { [weak self] in
            self?.state == .recording
        }
        hotkeyMgr.onFirstKeyEvent = { [weak self] in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        let started = hotkeyMgr.start()
        self.hotkeyManager = hotkeyMgr

        hotkeyAwaitsFullAccess = started && permissionChecker.isLimitedToChosenApps()
        if !started || hotkeyAwaitsFullAccess {
            CrashLogger.log("[AppState] startHotkey() \(started ? "limited to chosen apps" : "failed"), starting permission polling")
            startPermissionPolling()
        }
        CrashLogger.log("[AppState] startHotkey() complete, hotkey active: \(started)")
        print("[VowKy][AppState] startHotkey() complete, hotkey active: \(started)")
    }

    // MARK: - Permission Polling

    /// 监听是在「只给了部分 App」时建的：建得成，但收不到按键。等授权给全了要重建一次。
    private var hotkeyAwaitsFullAccess = false {
        didSet { if hotkeyAwaitsFullAccess != oldValue { objectWillChange.send() } }
    }
    private var hotkeyConfigObserver: AnyCancellable?
    /// 菜单里该不该提醒去授权。真收到过按键就不提醒，免得新查法对老授权报错了，把好好的用户吓一跳。
    var hotkeyNeedsAccess: Bool {
        guard let hotkeyManager else { return false }
        return !hotkeyManager.isRunning || (hotkeyAwaitsFullAccess && !hotkeyManager.hasSeenKeyEvent)
    }
    private var permissionPollTimer: Timer?
    private var permissionPollTicks = 0

    /// 轮询辅助功能权限，授权后自动启动快捷键。
    /// 前 3 分钟每 1.5s 查一次；此后降频到每 6s（跳过 3/4 的 tick），
    /// 既不放弃"用户很晚才授权"的场景，也不长期高频空转。
    private func startPermissionPolling() {
        print("[VowKy][AppState] Starting permission polling...")
        permissionPollTicks = 0
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.permissionPollTicks += 1
                if self.permissionPollTicks > 120 && self.permissionPollTicks % 4 != 0 { return }
                self.checkAndRetryHotkey()
            }
        }
    }

    private func checkAndRetryHotkey() {
        guard let hotkeyMgr = hotkeyManager, !hotkeyMgr.isRunning || hotkeyAwaitsFullAccess else {
            stopPermissionPolling()
            return
        }

        guard permissionChecker.isAccessibilityGranted() else { return }
        let isLimited = permissionChecker.isLimitedToChosenApps()
        if hotkeyMgr.isRunning {
            guard !isLimited else { return }
            hotkeyMgr.stop()   // 给全了：把收不到按键的那个监听换掉
        }

        // 权限已授予，重试启动快捷键
        let started = hotkeyMgr.start()
        hotkeyAwaitsFullAccess = started && isLimited
        objectWillChange.send()   // 菜单头一行从「需要授权」换成「就绪」
        if started && !isLimited {
            stopPermissionPolling()
            print("[VowKy][AppState] Permission granted, hotkey now active!")
        }
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
        print("[VowKy][AppState] Permission polling stopped")
    }

    // MARK: - Hotkey Handler (Toggle Mode)

    func handleHotkeyToggle() {
        CrashLogger.log("[Hotkey] handleHotkeyToggle() state=\(state)")
        print("[VowKy][AppState] handleHotkeyToggle() called, current state: \(state)")

        // Clear previous error
        errorMessage = nil

        // 文件转录期间允许语音输入：文件转录只读文件解码器、不碰麦克风，二者无硬冲突；
        // 共用的离线 helper 由 waitWhileVoiceInputActive() 礼让闸协调，语音输入优先。
        // 录音转写仍需屏蔽——它和语音输入都占用麦克风，存在硬冲突。
        if isRecordingTranscriptionInProgress {
            errorMessage = L("appState.error.recordingBusy")
            CrashLogger.log("[Hotkey] Ignored while recording transcription is running")
            return
        }

        switch state {
        case .idle:
            startRecordingFromIdle()

        case .recording:
            if !HotkeyConfig.current.isHoldMode {
                stopRecordingAndRecognize()
            }
            // 长按模式：录音中收到 keyDown 忽略，等松手再停止

        case .loading:
            if !speechRecognizer.isReady {
                errorMessage = L("appState.error.modelLoading")
                CrashLogger.log("[Hotkey] Model still loading, ignored")
                print("[VowKy][AppState] Model still loading, ignoring toggle")
            }

        case .recognizing, .outputting:
            CrashLogger.log("[Hotkey] Ignored in state: \(state)")
            print("[VowKy][AppState] Ignoring toggle in state: \(state)")
        }
    }

    private func startRecordingFromIdle() {
        // Check accessibility permission
        guard permissionChecker.isAccessibilityGranted() else {
            errorMessage = L("appState.error.needAccessibility")
            CrashLogger.log("[Recording] Accessibility not granted")
            print("[VowKy][AppState] Accessibility not granted")
            return
        }

        // Try to start recording
        do {
            try audioRecorder.startRecording()
            try? backupService?.startBackup()
            state = .recording
            recordingStartTime = Date()
            AnalyticsService.shared.trackVoiceStart()
            CrashLogger.log("[Recording] Started")
            print("[VowKy][AppState] Recording started → state = .recording")
        } catch {
            state = .idle
            errorMessage = error.localizedDescription
            CrashLogger.log("[Recording] Failed: \(error.localizedDescription)")
            print("[VowKy][AppState] Recording failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Hold Mode Release

    func handleHotkeyRelease() {
        CrashLogger.log("[Hotkey] handleHotkeyRelease() state=\(state)")
        print("[VowKy][AppState] handleHotkeyRelease() called, current state: \(state)")
        guard state == .recording else { return }
        stopRecordingAndRecognize()
    }

    // MARK: - Cancel Recording

    func cancelRecording() {
        guard state == .recording else {
            print("[VowKy][AppState] cancelRecording() ignored, state: \(state)")
            return
        }
        _ = audioRecorder.stopRecording()
        backupService?.deleteBackup()
        AnalyticsService.shared.trackVoiceCancel()
        state = .idle
        print("[VowKy][AppState] Recording cancelled → state = .idle")
    }

    private func stopRecordingAndRecognize() {
        let stoppedAt = Date()  // 诊断：「停止→插入」耗时（字母 a 问题出在松手前就插入）
        let samples = audioRecorder.stopRecording()
        CrashLogger.log("[Recognize] Stopped recording, \(samples.count) samples")
        print("[VowKy][AppState] Recording stopped, samples count: \(samples.count)")

        // 静音检测：录音波形几乎为 0 时直接给出明确提示，避免把垃圾喂给识别引擎产生乱码。
        // 判定优先用录音器的会话统计（O(1)），取不到时扫样本兜底（早退出：长录音不必在主线程扫全量数组）。
        if !samples.isEmpty {
            let verdict: DictationSignalVerdict
            if let stats = (audioRecorder as? MicCaptureStatsProviding)?.lastSessionStats {
                verdict = DictationSignalVerdict.classify(
                    sampleCount: stats.sampleCount,
                    preGainPeak: stats.preGainPeak,
                    nonZeroCount: stats.nonZeroCount
                )
            } else {
                verdict = DictationSignalVerdict.classify(samples: samples)
            }
            switch verdict {
            case .proceed:
                break
            case .silent:
                CrashLogger.log("[Recognize] Audio is silent, aborting recognition")
                backupService?.deleteBackup()
                errorMessage = L("appState.error.noVoice")
                state = .idle
                return
            case .digitalZero:
                // 麦克风送来的是精确 0（10-09 实锤：长寿进程在声道翻转后新开的采集恒为 0），
                // 进程内重开采集无效，只能重启 App 恢复。
                CrashLogger.log("[Recognize] Mic delivered digital zeros (\(samples.count) samples), requesting self-heal")
                backupService?.deleteBackup()
                let outcome = requestAudioSelfHeal(reason: .dictationDigitalZero)
                errorMessage = outcome == .throttled
                    ? L("appState.error.micZeroManualRestart")
                    : L("appState.error.micZeroRelaunching")
                state = .idle
                return
            }
        }

        state = .recognizing

        Task { @MainActor in
            CrashLogger.log("[Recognize] Starting speech recognition...")
            print("[VowKy][AppState] Starting recognition...")
            let result = await recognizeForDictation(samples: samples)
            let resultDesc = result.map { "\($0.count) chars" } ?? "nil"
            CrashLogger.log("[Recognize] Result: \(resultDesc)")
            print("[VowKy][AppState] Recognition result: \(resultDesc)")

            // If result is nil or empty, go back to idle without outputting
            guard let text = result, !text.isEmpty else {
                if result == nil && !speechRecognizer.isReady {
                    // 基础设施失败：绝不删用户音频，保全到 VowKy Recordings 供文件转写补救
                    let savedURL = backupService?.preserveBackup(
                        to: RecordingTranscriptionOutputStore.defaultOutputDirectory(),
                        baseName: L("appState.backup.unrecognizedFilename")
                    )
                    if let savedURL {
                        errorMessage = L("appState.error.recognitionFailedAudioSaved")
                        CrashLogger.log("[Recognize] Infra failure, audio preserved at \(savedURL.path)")
                    } else {
                        // preserve 失败：备份留在原地，下次启动 checkForRecovery 兜底
                        errorMessage = L("appState.error.recognitionFailed")
                        CrashLogger.log("[Recognize] Infra failure, preserveBackup failed, backup kept in place")
                    }
                } else {
                    backupService?.deleteBackup()
                }
                AnalyticsService.shared.trackVoiceFailure()
                state = .idle
                print("[VowKy][AppState] Empty result → state = .idle")
                return
            }

            // 标点由 SenseVoice 识别(use_itn)直接产出，无需额外标点步骤。
            let finalText = text
            print("[VowKy][AppState] Final text: \(finalText.count) chars")

            // Valid result: insert text and return to idle
            recordRecognitionResult(text: finalText, sourceType: "voice")
            let autoCopy = UserDefaults.standard.bool(forKey: "autoCopyToClipboard")
            let stopToInsertMs = Int(Date().timeIntervalSince(stoppedAt) * 1000)
            CrashLogger.log("[Recognize] Inserting text, autoCopyToClipboard=\(autoCopy), stop→insert=\(stopToInsertMs)ms")
            reportOutputFailure(await textOutputService?.insertText(finalText, copyToClipboard: autoCopy))
            backupService?.finalizeAndDelete()
            AnalyticsService.shared.trackRecognition()
            let durationMs = Int((Date().timeIntervalSince(self.recordingStartTime ?? Date())) * 1000)
            AnalyticsService.shared.trackVoiceComplete(durationMs: durationMs, charCount: finalText.count)
            state = .idle
            CrashLogger.log("[Recognize] Complete → idle")
            print("[VowKy][AppState] Text inserted → state = .idle")
        }
    }

    // MARK: - Recent Results

    func recordRecognitionResult(text: String, sourceType: String = "voice", persistToHistory: Bool = true) {
        lastResult = text
        addToRecentResults(text, sourceType: sourceType, persistToHistory: persistToHistory)
    }

    private func addToRecentResults(_ text: String, sourceType: String, persistToHistory: Bool = true) {
        recentResults.insert(text, at: 0)
        if recentResults.count > 3 {
            recentResults.removeLast()
        }
        // 文件转录 / 录音走 metadataRecorder 写库（带标题与文件路径），此处只更新菜单栏最近结果，
        // 避免与之重复插入一条无元数据的历史。语音听写仍走默认 true，行为不变。
        if persistToHistory {
            HistoryStore.shared.insert(content: text, sourceType: sourceType)
        }
    }

    // MARK: - File Transcription

    func beginFileTranscription() -> String? {
        if isFileTranscriptionInProgress {
            return L("appState.error.fileTaskRunning")
        }
        if isRecordingTranscriptionInProgress {
            return L("appState.error.recordingBusy")
        }
        if state == .loading || !speechRecognizer.isReady {
            return L("appState.error.modelLoading")
        }
        guard state == .idle else {
            return L("appState.error.voiceInputBusy")
        }
        isFileTranscriptionInProgress = true
        return nil
    }

    func endFileTranscription() {
        isFileTranscriptionInProgress = false
        attemptSelfHealIfIdle()
    }

    func makeFileTranscriptionService() -> FileTranscribing {
        // 分离开关按任务启动瞬间快照(本工厂每个任务调一次);模型缺失时静默视为关闭(UI 侧开关也会禁用)。
        let diarizationOn = DiarizationConfigStore.isFileEnabled() && DiarizationModelCatalog.availableInBundle()

        // 引擎策略:分离开启恒 SenseVoice;快速模式(macOS 26+,设置页 opt-in)走抽样检测包装器
        // (头/中/尾窗探测语言,单语言极速全量,混说回落本地切块);默认标准速度恒本地。
        #if compiler(>=6.2)
        if #available(macOS 26.0, *),
           SpeechEngineConfigStore.autoPolicyActive(diarizationOn: diarizationOn) {
            return AutoRoutingFileTranscriber(
                decoder: MediaAudioDecoder(fallbackDecoder: FFmpegAudioFallbackDecoder()),
                probeRecognizer: speechRecognizer,
                senseVoiceService: makeSenseVoiceFileTranscriptionService(diarizationOn: diarizationOn),
                analyzerFactory: { [weak self] locale in
                    SpeechAnalyzerFileTranscriber(
                        decoder: MediaAudioDecoder(fallbackDecoder: FFmpegAudioFallbackDecoder()),
                        localeIdentifier: locale,
                        yieldToVoiceInput: { await self?.waitWhileVoiceInputActive() }
                    )
                },
                installedLocales: {
                    await SpeechAnalyzerAssetStatus.installedSubset(
                        of: SpeechEngineConfigStore.autoRoutableLocales
                    )
                },
                requestAssetInstall: { locale in
                    Task { @MainActor in SpeechAnalyzerAssetAutoInstaller.requestInstall(locale) }
                },
                yieldToVoiceInput: { [weak self] in await self?.waitWhileVoiceInputActive() }
            )
        }
        #endif

        return makeSenseVoiceFileTranscriptionService(diarizationOn: diarizationOn)
    }

    /// 本地引擎（SenseVoice 切块）文件转录服务——既有构造原样抽取，SA 分支与 auto 包装器共用。
    private func makeSenseVoiceFileTranscriptionService(diarizationOn: Bool) -> FileTranscribing {
        FileTranscriptionService(
            decoder: MediaAudioDecoder(fallbackDecoder: FFmpegAudioFallbackDecoder()),
            speechRecognizer: speechRecognizer,
            yieldToVoiceInput: { [weak self] in await self?.waitWhileVoiceInputActive() },
            diarizer: diarizationOn
                ? SubprocessSpeakerDiarizer(numSpeakers: { DiarizationConfigStore.fileSpeakerCount() })
                : nil,
            speakerLabel: { LL("diarization.speakerLabel", $0) }
        )
    }

    /// 「从链接转文字」的下载服务：spawn 已就绪的 yt-dlp 把视频链接下成本地 .m4a，再走上面的转写管线。
    /// 无状态；工具二进制由 ToolProvisioner 首次按需联网下载并缓存。
    func makeURLDownloadService() -> URLDownloadService {
        URLDownloadService()
    }

    // MARK: - 语音输入礼让闸（供后台文件转录每个分块前调用）

    /// 实时语音输入是否正在占用引擎（录音中或识别中）。`.outputting` 为死状态，一并算上以防未来启用。
    private var isVoiceInputActive: Bool {
        state == .recording || state == .recognizing || state == .outputting
    }

    /// 文件转录在每个分块前 await 此方法：语音输入活动时挂起，回到 .idle 时由 didSet 放行。
    /// 取消安全——任务在闸内被取消会立即唤醒，让循环的 `Task.checkCancellation()` 干净退出，
    /// 避免 `endFileTranscription()` 不执行而把 `isFileTranscriptionInProgress` 永久卡 true。
    func waitWhileVoiceInputActive() async {
        if !isVoiceInputActive { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                // 闭包内 re-check：避免 check 与 append 之间状态已翻转导致错过唤醒。
                if !isVoiceInputActive || Task.isCancelled {
                    cont.resume()
                    return
                }
                voiceInputWaiters.append(cont)
            }
        } onCancel: {
            Task { @MainActor in self.resumeAllVoiceInputWaiters() }
        }
    }

    /// 回到 .idle 时一次性放行所有等待者。先快照清空再 resume，杜绝重复 resume（会 fatalError）。
    // MARK: - 音频卡死自愈

    /// 音频采集层卡死的上报入口（`AudioRecorder.onWedged` → 主队列）。
    /// 看门狗已经保证 UI 不会被拖死，这里负责把进程恢复到干净状态：节流内提示手动重启，否则排队自动重启。
    func handleAudioWedged(phase: String) {
        CrashLogger.log("[AppState] audio wedged phase=\(phase) pending=\(pendingSelfHeal)")
        switch requestAudioSelfHeal(reason: .audioWedged(phase: phase)) {
        case .scheduled:
            errorMessage = L("appState.error.audioWedgedRelaunching")
        case .throttled:
            errorMessage = L("appState.error.audioWedgedManualRestart")
        case .alreadyPending:
            break
        }
    }

    /// 所有自愈重启的统一入口（卡死 / 听写全零 / 录音全零共享同一份节流）。
    /// 已排队 → 只并入重开录音的来源；否则按节流决定，`.scheduled` 时在空闲窗口重启。
    /// 提示文案由调用方按返回值自行设置。
    @discardableResult
    func requestAudioSelfHeal(
        reason: AudioSelfHealReason,
        restartRecordingSource: RecordingAudioSource? = nil
    ) -> AudioSelfHealRequestOutcome {
        let outcome: AudioSelfHealRequestOutcome
        if pendingSelfHeal {
            if let restartRecordingSource {
                pendingRecordingRestartSource = restartRecordingSource
            }
            outcome = .alreadyPending
        } else {
            switch AudioSelfHealPolicy.decide(
                now: selfHealNow(),
                lastRelaunchAt: AudioSelfHealStore.loadLastRelaunchAt(defaults: selfHealDefaults)
            ) {
            case .throttled:
                outcome = .throttled
            case .relaunch:
                pendingSelfHeal = true
                pendingSelfHealDelay = reason.relaunchDelay
                pendingRecordingRestartSource = restartRecordingSource
                outcome = .scheduled
            }
        }

        let decision: String
        switch outcome {
        case .scheduled: decision = "scheduled"
        case .alreadyPending: decision = "pending"
        case .throttled: decision = "throttled"
        }
        let src = restartRecordingSource?.rawValue ?? "none"
        CrashLogger.log("[AppState] self-heal request reason=\(reason.analyticsTag) decision=\(decision) src=\(src)")
        if outcome == .throttled {
            CrashLogger.log("[AppState] self-heal throttled — user must restart manually")
        }
        AnalyticsService.shared.track("mic_self_heal", data: [
            "reason": reason.analyticsTag,
            "decision": decision,
            "src": src,
        ])

        if outcome == .scheduled {
            attemptSelfHealIfIdle()
        }
        return outcome
    }

    /// 现在请求自愈能否真的重启（已排队，或不在节流期内）。
    var isAudioSelfHealAvailable: Bool {
        if pendingSelfHeal { return true }
        return AudioSelfHealPolicy.decide(
            now: selfHealNow(),
            lastRelaunchAt: AudioSelfHealStore.loadLastRelaunchAt(defaults: selfHealDefaults)
        ) == .relaunch
    }

    /// 悬浮窗据此判断：停录后直接回到空闲时，是否要把「麦克风全零」提示留给用户看。
    var isShowingMicZeroError: Bool {
        guard let errorMessage else { return false }
        return errorMessage == L("appState.error.micZeroRelaunching")
            || errorMessage == L("appState.error.micZeroManualRestart")
    }

    /// 悬浮窗据此判断：识别出了字、出字却没成时（隔着远程桌面、远端没确认），要把已随识别结果收起的浮窗重新亮出来写明原因。
    /// 只有设置过远端主机的电脑会出现这种情况；没设置的浮窗行为不变。
    var isShowingOutputFailure: Bool {
        guard let errorMessage, let outputFailureMessage else { return false }
        return errorMessage == outputFailureMessage
    }
    private var outputFailureMessage: String?

    /// 出字没成（远程出字没拿到回执，字已在剪贴板）：浮窗写明卡在哪一环。
    func reportOutputFailure(_ result: TextOutputService.InsertResult?) {
        guard case .failed(let message?)? = result else { return }
        outputFailureMessage = message
        errorMessage = message
    }

    /// 只在空闲窗口重启：录音/识别/录音转写/文件转录进行中一律推迟，
    /// 等 `state` 的 didSet、`endRecordingTranscription()` 或 `endFileTranscription()` 回到空闲时再来一次。
    private func attemptSelfHealIfIdle() {
        guard pendingSelfHeal, selfHealTask == nil, state == .idle,
              !isRecordingTranscriptionInProgress, !isFileTranscriptionInProgress else { return }
        let delay = pendingSelfHealDelay
        selfHealTask = Task { @MainActor in
            // 缓冲一下，让「即将自动重启」的提示先被用户看见
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            selfHealTask = nil
            // 缓冲期内又开始干活了就先不重启；回到空闲时上面几个入口会再触发
            guard state == .idle,
                  !isRecordingTranscriptionInProgress, !isFileTranscriptionInProgress else { return }
            // 时间戳必须在真正重启之前落盘，否则重启后读不到、节流失效 → 有崩溃环风险
            AudioSelfHealStore.saveLastRelaunchAt(selfHealNow(), defaults: selfHealDefaults)
            if let source = pendingRecordingRestartSource {
                // 新进程启动时消费这枚一次性标记，以同一来源自动重新开录（时间戳取真正重启时刻）
                RecordingAutoRestartStore.save(source: source, at: selfHealNow(), defaults: selfHealDefaults)
                pendingRecordingRestartSource = nil
            }
            pendingSelfHeal = false
            CrashLogger.log("[AppState] self-heal relaunch")
            selfHealRelaunch()
        }
    }

    // MARK: - 自愈重启后自动重新开录

    /// 启动时同步消费「自动重新开录」标记（一次性，无论新旧一律删除）；新手引导期间直接丢弃。
    func consumeLaunchRecordingRestartMarker(onboardingComplete: Bool) {
        guard let source = RecordingAutoRestartStore.consume(now: selfHealNow(), defaults: selfHealDefaults) else {
            return
        }
        guard onboardingComplete else {
            CrashLogger.log("[AppState] recording auto-restart marker dropped during onboarding")
            return
        }
        launchRecordingRestartSource = source
        CrashLogger.log("[AppState] recording auto-restart pending src=\(source.rawValue)")
    }

    /// 启动流程走完（`checkForRecovery()` 之后）才放行自动开录。
    func armLaunchRecordingRestart() {
        launchRestartArmed = true
        attemptLaunchRecordingRestartIfIdle()
    }

    /// 只在空闲窗口打开录音窗：崩溃恢复识别/录音/文件转录/又排上了自愈重启时一律推迟，回到 .idle 时由 didSet 再来一次。
    func attemptLaunchRecordingRestartIfIdle() {
        guard launchRestartArmed, let source = launchRecordingRestartSource, state == .idle,
              !isRecordingTranscriptionInProgress, !isFileTranscriptionInProgress,
              !pendingSelfHeal else { return }
        launchRecordingRestartSource = nil
        CrashLogger.log("[AppState] auto-restarting recording after self-heal src=\(source.rawValue)")
        AnalyticsService.shared.track("rec_auto_restart", data: ["src": source.rawValue])
        openRecordingWindowForRestart(self, source)
    }

    private func releaseVoiceInputWaitersIfIdle() {
        guard state == .idle else { return }
        resumeAllVoiceInputWaiters()
    }

    private func resumeAllVoiceInputWaiters() {
        guard !voiceInputWaiters.isEmpty else { return }
        let waiters = voiceInputWaiters
        voiceInputWaiters = []
        waiters.forEach { $0.resume() }
    }

    // MARK: - Recording Transcription

    func beginRecordingTranscription() -> String? {
        if isRecordingTranscriptionInProgress {
            return L("appState.error.recordingTaskRunning")
        }
        if isFileTranscriptionInProgress {
            return L("appState.error.fileTranscribingBusy")
        }
        if state == .loading {
            return L("appState.error.modelLoading")
        }
        guard state == .idle else {
            return L("appState.error.voiceInputBusy")
        }
        // 等着自动重启的那一两秒里，用户自己又录了一场：录完照样重启修好麦克风，但不再替他自动开录，否则停了还在录
        pendingRecordingRestartSource = nil
        isRecordingTranscriptionInProgress = true
        return nil
    }

    func endRecordingTranscription() {
        isRecordingTranscriptionInProgress = false
        attemptSelfHealIfIdle()
    }

    func finalSpeechRecognizerForRecordingTranscription() -> SpeechRecognizerProtocol {
        speechRecognizer
    }

    var hasTextInsertionTarget: Bool {
        guard let app = lastTextInsertionTarget else { return false }
        return !app.isTerminated
    }

    func captureCurrentTextInsertionTarget() {
        rememberTextInsertionTarget(NSWorkspace.shared.frontmostApplication)
    }

    func activateTextInsertionTarget() -> Bool {
        guard hasTextInsertionTarget, let app = lastTextInsertionTarget else {
            return false
        }
        return app.activate(options: [.activateIgnoringOtherApps])
    }

    deinit {
        // AppState 实际是 app 生命周期单例，此处属兜底清理（removeObserver 线程安全）
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
        }
    }

    private func startApplicationFocusTracking() {
        captureCurrentTextInsertionTarget()
        guard workspaceActivationObserver == nil else { return }

        workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            Task { @MainActor in
                self?.rememberTextInsertionTarget(app)
            }
        }
    }

    private func rememberTextInsertionTarget(_ app: NSRunningApplication?) {
        guard let app, app.bundleIdentifier != Bundle.main.bundleIdentifier else { return }
        lastTextInsertionTarget = app
    }

    // MARK: - Recovery

    private func checkForRecovery() {
        CrashLogger.log("[Recovery] checkForRecovery() start, hasBackup: \(backupService?.hasBackup ?? false)")
        guard let backup = backupService, backup.hasBackup else { return }
        print("[VowKy][AppState] Found backup recording, attempting recovery...")

        guard let samples = backup.recoverSamples(), !samples.isEmpty else {
            backup.deleteBackup()
            CrashLogger.log("[Recovery] Backup empty or corrupt, deleted")
            print("[VowKy][AppState] Backup empty or corrupt, deleted")
            return
        }
        CrashLogger.log("[Recovery] Recovered \(samples.count) samples, starting recognition")

        // Recognize the recovered audio
        state = .recognizing
        Task { @MainActor in
            let result = await recognizeForDictation(samples: samples)
            CrashLogger.log("[Recovery] Recognition result: \(result.map { "\($0.count) chars" } ?? "nil")")
            guard let text = result, !text.isEmpty else {
                if result == nil && !speechRecognizer.isReady {
                    // 基础设施失败：保全音频而不是删除（与 stopRecordingAndRecognize 同判别）
                    let savedURL = backup.preserveBackup(
                        to: RecordingTranscriptionOutputStore.defaultOutputDirectory(),
                        baseName: L("appState.backup.unrecognizedFilename")
                    )
                    CrashLogger.log("[Recovery] Infra failure, audio preserved: \(savedURL?.path ?? "failed, backup kept")")
                } else {
                    backup.deleteBackup()
                    print("[VowKy][AppState] Recovery: empty result, deleted backup")
                }
                state = .idle
                return
            }

            let finalText = text
            recordRecognitionResult(text: finalText, sourceType: "voice")
            let autoCopy = UserDefaults.standard.bool(forKey: "autoCopyToClipboard")
            reportOutputFailure(await textOutputService?.insertText(finalText, copyToClipboard: autoCopy))
            backup.deleteBackup()
            AnalyticsService.shared.trackRecovery()
            state = .idle
            CrashLogger.log("[Recovery] Complete: \(finalText.count) chars")
            print("[VowKy][AppState] Recovery complete: \(finalText.count) chars")
        }
    }
}
