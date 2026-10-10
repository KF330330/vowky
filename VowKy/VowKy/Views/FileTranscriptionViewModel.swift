import AppKit
import SwiftUI
import UniformTypeIdentifiers
// MARK: - State

enum FileTranscriptionJobState: Equatable {
    case queued
    case downloading
    case reading
    case transcribing
    case completed
    case cancelled
    case failed(String)
}

struct FileTranscriptionJob: Identifiable, Equatable {
    /// 本地文件 or 视频链接。
    enum Kind: Equatable { case localFile, remoteURL }

    let id = UUID()
    let url: URL
    var fileName: String
    var fileSize: Int64?
    var state: FileTranscriptionJobState = .queued
    var progress: Double = 0
    var resultText: String = ""
    var currentSegment: Int = 0
    var totalSegments: Int = 0

    /// 实际落盘的 .md 路径；nil 表示尚未写盘（写权限不足 / 转写未完成）
    var markdownURL: URL?

    // MARK: 链接任务专用
    var kind: Kind = .localFile
    /// 原始粘贴的链接（远程任务的去重键）。
    var remoteURLString: String?
    /// 下载完成后的本地媒体文件；nil 表示尚未下载。
    var mediaURL: URL?
    /// 该任务的临时下载目录，用完即删。
    var workDir: URL?
    /// 下载子阶段（准备工具 / 解析 / 下载 / 提取音频），用于显示更准确的状态文案。
    var downloadPhase: DownloadProgress.Phase?
    /// 「准备下载工具」阶段的细节（第几个/共几个、字节、速度）；离开该阶段即置 nil。
    var toolProgress: ToolProvisionProgress?
    /// 文字来源：直接拉到平台字幕时记录人工/自动，nil 表示走本地 ASR 转写。
    var transcriptSource: TranscriptSource?

    // MARK: 说话人分离
    /// 转写子阶段（分离路径会经过 .separating），用于状态文案。
    var transcriptionPhase: FileTranscriptionProgress.Phase?
    /// 分离相关注记（分离失败已降级 / 用了平台字幕未分离），显示在结果区。
    var diarizationNote: String?
    /// 分离检出的说话人数（完成后 >0 才有意义）。
    var speakerCount: Int = 0

    /// 实际喂给转写管线的本地文件 URL：链接任务用下载产物，本地任务用自身 url。
    var transcriptionInputURL: URL { mediaURL ?? url }

    var isFinished: Bool {
        switch state {
        case .completed, .cancelled, .failed:
            return true
        case .queued, .downloading, .reading, .transcribing:
            return false
        }
    }
}

// MARK: - View Model

@MainActor
final class FileTranscriptionViewModel: ObservableObject {
    /// UserDefaults 里存 cookie 来源（与 SettingsView 共用）。
    static let cookieSourceDefaultsKey = "urlDownload.cookieSource"
    /// UserDefaults 里存字幕优先级（与 SettingsView 共用）。
    static let subtitlePriorityDefaultsKey = "urlDownload.subtitlePriority"

    @Published private(set) var jobs: [FileTranscriptionJob] = []
    @Published private(set) var selectedJobID: UUID?
    @Published private(set) var hasInsertionTarget = false
    @Published private(set) var statusMessage: String?
    /// URL 输入框绑定。
    @Published var urlInputText: String = ""
    /// 「区分说话人」开关（记住上次选择；转写运行中改动只影响下一次开始的任务）。
    @Published var diarizationEnabled: Bool = DiarizationConfigStore.isFileEnabled() {
        didSet { DiarizationConfigStore.setFileEnabled(diarizationEnabled) }
    }
    /// 说话人数：0 = 自动估计，≥2 = 强制指定（已知人数时更准）。
    @Published var diarizationSpeakerCount: Int = DiarizationConfigStore.fileSpeakerCount() {
        didSet { DiarizationConfigStore.setFileSpeakerCount(diarizationSpeakerCount) }
    }
    /// 分离模型是否在 bundle 里（缺失时开关禁用）。
    let diarizationModelsAvailable = DiarizationModelCatalog.availableInBundle()

    private let appState: AppState
    private let fileTranscriptionServiceFactory: () -> FileTranscribing
    private let urlDownloadServiceFactory: () -> URLMediaDownloading
    private let cookieSourceProvider: () -> CookieSource
    private let subtitlePriorityProvider: () -> SubtitlePriority
    private let yieldToVoiceInput: () async -> Void
    private let resultRecorder: (String) -> Void
    /// 带元数据写历史库的闭包。仅生产环境（窗口控制器）注入；测试不注入即为 nil，绝不触碰真实 DB。
    private let metadataRecorder: ((String, TranscriptionMetadata) -> Void)?
    private var transcriptionTask: Task<Void, Never>?
    private var activeTargetJobIDs: Set<UUID>?

    init(
        appState: AppState,
        fileTranscriptionServiceFactory: (() -> FileTranscribing)? = nil,
        urlDownloadServiceFactory: (() -> URLMediaDownloading)? = nil,
        cookieSourceProvider: (() -> CookieSource)? = nil,
        subtitlePriorityProvider: (() -> SubtitlePriority)? = nil,
        yieldToVoiceInput: (() async -> Void)? = nil,
        resultRecorder: ((String) -> Void)? = nil,
        metadataRecorder: ((String, TranscriptionMetadata) -> Void)? = nil
    ) {
        self.appState = appState
        self.fileTranscriptionServiceFactory = fileTranscriptionServiceFactory ?? {
            appState.makeFileTranscriptionService()
        }
        self.urlDownloadServiceFactory = urlDownloadServiceFactory ?? {
            appState.makeURLDownloadService()
        }
        self.cookieSourceProvider = cookieSourceProvider ?? {
            let raw = UserDefaults.standard.string(forKey: FileTranscriptionViewModel.cookieSourceDefaultsKey) ?? "none"
            return CookieSource.fromRawValue(raw)
        }
        self.subtitlePriorityProvider = subtitlePriorityProvider ?? {
            let raw = UserDefaults.standard.string(forKey: FileTranscriptionViewModel.subtitlePriorityDefaultsKey) ?? "all"
            return SubtitlePriority.fromRawValue(raw)
        }
        self.yieldToVoiceInput = yieldToVoiceInput ?? { [weak appState] in
            await appState?.waitWhileVoiceInputActive()
        }
        self.resultRecorder = resultRecorder ?? { text in
            // 只更新菜单栏最近结果；历史库由 metadataRecorder 带元数据写入，避免重复插入。
            appState.recordRecognitionResult(text: text, sourceType: "file", persistToHistory: false)
        }
        self.metadataRecorder = metadataRecorder
        refreshInsertionTarget()
    }

    /// 为文件/链接转录结果构造历史元数据（标题=文件名/视频标题，路径=落盘的 .md）。
    private static func makeFileMetadata(title: String, markdownURL: URL?) -> TranscriptionMetadata {
        TranscriptionMetadata(
            id: UUID(),
            title: title,
            summary: "",
            audioPath: nil,
            markdownPath: markdownURL?.path ?? "",
            generatedAt: Date(),
            durationSeconds: nil,
            provider: "local",
            sourceType: "file",
            aiEnhancementSucceeded: false,
            warnings: []
        )
    }

    var isRunning: Bool {
        transcriptionTask != nil
    }

    var selectedJob: FileTranscriptionJob? {
        guard let selectedJobID else { return jobs.first }
        return jobs.first { $0.id == selectedJobID } ?? jobs.first
    }

    var fileName: String {
        selectedJob?.fileName ?? ""
    }

    var resultText: String {
        selectedJob?.resultText ?? ""
    }

    var progress: Double {
        guard !jobs.isEmpty else { return 0 }
        let total = jobs.reduce(0) { $0 + min(1, max(0, $1.progress)) }
        return total / Double(jobs.count)
    }

    var canUseResult: Bool {
        !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isRunning
    }

    /// 转录中也允许复制已识别的部分文本（不要求 !isRunning）
    var canCopyResult: Bool {
        !resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canEditSelectedResult: Bool {
        guard let selectedJob,
              !isRunning else {
            return false
        }

        switch selectedJob.state {
        case .completed, .cancelled:
            return true
        case .queued, .downloading, .reading, .transcribing, .failed:
            return false
        }
    }

    var canSaveAllResults: Bool {
        !isRunning && jobs.contains { !$0.resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var canStartTranscription: Bool {
        !isRunning && jobs.contains { isStartable($0.state) }
    }

    var completedCount: Int {
        jobs.filter { $0.state == .completed }.count
    }

    var failedCount: Int {
        jobs.filter {
            if case .failed = $0.state { return true }
            return false
        }.count
    }

    var cancelledCount: Int {
        jobs.filter { $0.state == .cancelled }.count
    }

    var startableCount: Int {
        jobs.filter { isStartable($0.state) }.count
    }

    var totalFileSizeText: String? {
        let totalSize = jobs.compactMap(\.fileSize).reduce(Int64(0), +)
        guard totalSize > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: totalSize, countStyle: .file)
    }

    var queueSummaryText: String {
        guard !jobs.isEmpty else { return L("file.summary.chooseOrDrop") }
        if isRunning {
            return L("file.summary.completedOfTotal", completedCount, jobs.count)
        }
        if failedCount > 0 {
            return L("file.summary.completedFailed", completedCount, failedCount)
        }
        if completedCount == jobs.count {
            return L("file.summary.allCompleted")
        }
        if jobs.allSatisfy({ $0.state == .cancelled }) {
            return L("file.summary.cancelledCanRestart")
        }
        return L("file.summary.pendingCount", startableCount)
    }

    var selectedJobStatusText: String {
        selectedJob.map(jobStatusText) ?? L("file.selectFile")
    }

    var selectedJobErrorMessage: String? {
        guard let selectedJob,
              case .failed(let message) = selectedJob.state else {
            return nil
        }
        return message
    }

    var canRetrySelectedJob: Bool {
        guard !isRunning,
              let selectedJob,
              case .failed = selectedJob.state else {
            return false
        }
        return true
    }

    func queueRowStatusText(for job: FileTranscriptionJob) -> String {
        switch job.state {
        case .queued:
            return L("file.row.waiting")
        case .downloading:
            // 准备工具子阶段单列：有确定进度时带百分比，避免队列行长时间只显示「下载中」。
            if job.downloadPhase == .provisioningTools {
                if let toolProgress = job.toolProgress,
                   toolProgress.phase == .downloading,
                   toolProgress.fractionCompleted >= 0 {
                    return L("file.phase.provisioningTools")
                        + " \(Int(clampedProgress(job.progress) * 100))%"
                }
                return L("file.phase.provisioningTools")
            }
            // 真正下载阶段显示百分比；拉字幕子阶段显示「获取字幕」；其余子阶段显示短词。
            if job.downloadPhase == .downloading, job.progress > 0 {
                return "\(Int(clampedProgress(job.progress) * 100))%"
            }
            if job.downloadPhase == .fetchingSubtitles {
                return L("file.phase.fetchingSubtitle")
            }
            return L("file.row.downloading")
        case .reading, .transcribing:
            return "\(Int(clampedProgress(job.progress) * 100))%"
        case .completed:
            return L("file.row.completed")
        case .cancelled:
            return L("file.row.cancelled")
        case .failed:
            return L("file.row.failed")
        }
    }

    func shouldShowProgress(for job: FileTranscriptionJob) -> Bool {
        switch job.state {
        case .downloading, .reading, .transcribing:
            return true
        case .queued, .completed, .cancelled, .failed:
            return false
        }
    }

    func canRemoveJob(_ job: FileTranscriptionJob) -> Bool {
        switch job.state {
        case .downloading, .reading, .transcribing:
            return false
        case .queued, .completed, .cancelled, .failed:
            return true
        }
    }

    func fileSizeText(for job: FileTranscriptionJob) -> String? {
        guard let fileSize = job.fileSize else { return nil }
        return ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    func canStartJob(_ job: FileTranscriptionJob) -> Bool {
        !isRunning && isStartable(job.state)
    }

    func updateSelectedResultText(_ text: String) {
        guard canEditSelectedResult,
              let selectedJobID = selectedJob?.id else {
            return
        }
        updateJob(id: selectedJobID) { job in
            job.resultText = text
        }
    }

    func retrySelectedJob() {
        guard canRetrySelectedJob,
              let selectedJobID = selectedJob?.id else {
            return
        }
        updateJob(id: selectedJobID) { job in
            job.state = .queued
            job.progress = 0
            job.currentSegment = 0
            job.totalSegments = 0
            job.mediaURL = nil          // 链接任务重试需重新下载
            job.downloadPhase = nil
        }
        startTranscription(id: selectedJobID)
    }

    var hasStatusMessage: Bool {
        statusMessage != nil
    }

    var queueHeaderStatusText: String {
        if let statusMessage {
            return statusMessage
        }
        if isRunning {
            return L("file.header.transcribingCanAdd")
        }
        if canStartTranscription {
            if jobs.contains(where: { $0.state == .cancelled })
                && !jobs.contains(where: { $0.state == .queued }) {
                return L("file.header.cancelledCanRestart")
            }
            return L("file.header.readyToTranscribe")
        }
        return statusText
    }

    var statusText: String {
        guard !jobs.isEmpty else { return L("file.status.chooseOrDropMedia") }

        if isRunning {
            let finishedCount = jobs.filter(\.isFinished).count
            if let selectedJob {
                return "\(jobStatusText(selectedJob)) · \(finishedCount) / \(jobs.count)"
            }
            return L("file.status.transcribingProgress", finishedCount, jobs.count)
        }

        let failedCount = jobs.filter {
            if case .failed = $0.state { return true }
            return false
        }.count
        let completedCount = jobs.filter { $0.state == .completed }.count
        if failedCount > 0 {
            return L("file.status.completedFailedCount", completedCount, failedCount)
        }
        if completedCount == jobs.count {
            return L("file.status.allCompleted")
        }
        if jobs.allSatisfy({ $0.state == .cancelled }) {
            return L("file.status.cancelled")
        }
        return selectedJob.map(jobStatusText) ?? L("file.header.readyToTranscribe")
    }

    func refreshInsertionTarget() {
        hasInsertionTarget = appState.hasTextInsertionTarget
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.title = L("file.picker.chooseMedia")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Self.allowedContentTypes
        panel.allowsOtherFileTypes = false

        guard panel.runModal() == .OK else { return }
        appendJobs(urls: panel.urls)
    }

    func appendJobs(urls: [URL]) {
        var seen = Set(jobs.map { normalizedFileKey($0.url) })
        let uniqueURLs = urls.reduce(into: [URL]()) { result, url in
            guard seen.insert(normalizedFileKey(url)).inserted else { return }
            result.append(url)
        }
        guard !uniqueURLs.isEmpty else { return }

        statusMessage = nil
        let newJobs = uniqueURLs.map {
            FileTranscriptionJob(
                url: $0,
                fileName: $0.lastPathComponent,
                fileSize: fileSize(for: $0)
            )
        }
        let shouldSelectFirstNewJob = !isRunning || selectedJobID == nil || jobs.isEmpty
        jobs.append(contentsOf: newJobs)
        if shouldSelectFirstNewJob {
            selectedJobID = newJobs.first?.id
        }
    }

    /// 从一段文本抽取 http(s) 链接，建为「链接转写」任务（支持多条、去重、非法提示）。
    func appendURLJobs(rawText: String) {
        let candidates = Self.extractURLs(from: rawText)
        guard !candidates.isEmpty else {
            if !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                statusMessage = L("file.url.invalid")
            }
            return
        }
        var seen = Set(jobs.compactMap { $0.remoteURLString })
        let fresh = candidates.filter { seen.insert($0).inserted }
        urlInputText = ""
        guard !fresh.isEmpty else { return }

        statusMessage = nil
        let newJobs = fresh.map { urlString -> FileTranscriptionJob in
            var job = FileTranscriptionJob(
                url: URL(string: urlString) ?? URL(fileURLWithPath: "/"),
                fileName: Self.displayName(forURLString: urlString),
                fileSize: nil
            )
            job.kind = .remoteURL
            job.remoteURLString = urlString
            // 频道 / 播放列表链接入队即判失败：不占用队列、不启动任何下载。
            if let reason = URLDownloadService.rejectionReason(for: urlString) {
                job.state = .failed(reason.errorDescription ?? L("file.url.error.unsupported"))
            }
            return job
        }
        let shouldSelectFirstNewJob = !isRunning || selectedJobID == nil || jobs.isEmpty
        jobs.append(contentsOf: newJobs)
        if shouldSelectFirstNewJob {
            selectedJobID = newJobs.first?.id
        }
    }

    /// 空状态「转录」按钮：抽取链接入队，并立即开始转写（无有效链接则只提示、不启动）。
    func addURLsAndStart(rawText: String) {
        let before = jobs.count
        appendURLJobs(rawText: rawText)
        guard jobs.count > before else { return }
        startTranscription()
    }

    /// 解析空白/换行分隔的多条 http(s) 链接。
    static func extractURLs(from text: String) -> [String] {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'")) }
            .filter { ($0.hasPrefix("http://") || $0.hasPrefix("https://")) && URL(string: $0) != nil }
    }

    static func displayName(forURLString urlString: String) -> String {
        URL(string: urlString)?.host ?? urlString
    }

    func startTranscription() {
        startTranscription(targetJobIDs: nil)
    }

    func startTranscription(id: UUID) {
        startTranscription(targetJobIDs: [id])
    }

    private func startTranscription(targetJobIDs: Set<UUID>?) {
        guard !isRunning,
              jobs.contains(where: { shouldStartJob($0, targetJobIDs: targetJobIDs) }) else {
            return
        }

        if let reason = appState.beginFileTranscription() {
            statusMessage = reason
            return
        }
        statusMessage = nil
        activeTargetJobIDs = targetJobIDs

        transcriptionTask = Task { [weak self] in
            guard let self else { return }
            defer {
                appState.endFileTranscription()
                transcriptionTask = nil
                activeTargetJobIDs = nil
                refreshInsertionTarget()
            }

            while let index = jobs.firstIndex(where: { shouldStartJob($0, targetJobIDs: targetJobIDs) }) {
                guard !Task.isCancelled else {
                    markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                    return
                }

                let jobID = jobs[index].id
                let job = jobs[index]
                selectedJobID = jobID

                // 链接任务：先把视频下成本地 .m4a，再走与本地文件完全相同的转写路径。
                if job.kind == .remoteURL, job.mediaURL == nil {
                    await yieldToVoiceInput()   // 礼让实时语音输入后再开始重活
                    guard !Task.isCancelled else {
                        markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                        return
                    }
                    let workDir = Self.makeWorkDir()
                    updateJob(id: jobID) { item in
                        item.state = .downloading
                        item.downloadPhase = .provisioningTools
                        item.toolProgress = nil
                        item.progress = 0
                        item.resultText = ""
                        item.currentSegment = 0
                        item.totalSegments = 0
                        item.workDir = workDir
                        item.transcriptionPhase = nil
                        item.diarizationNote = nil
                        item.speakerCount = 0
                    }
                    let downloader = urlDownloadServiceFactory()
                    do {
                        let result = try await downloader.download(
                            urlString: job.remoteURLString ?? "",
                            into: workDir,
                            cookies: cookieSourceProvider(),
                            subtitlePriority: subtitlePriorityProvider()
                        ) { [weak self] update in
                            self?.applyDownload(update, to: jobID)
                        }
                        guard !Task.isCancelled else {
                            updateJob(id: jobID) { $0.state = .cancelled }
                            cleanupWorkDir(for: jobID)
                            markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                            return
                        }
                        switch result {
                        case .media(let media):
                            updateJob(id: jobID) { item in
                                item.mediaURL = media.mediaURL
                                item.fileName = Self.sanitizedFileNameStatic(media.rawTitle)
                                item.downloadPhase = nil
                            }
                            // 落到下面与本地文件相同的 reading/transcribing 路径。
                        case .transcript(let text, let source, let title):
                            // 直接拿到平台字幕：跳过下载媒体 + ASR，直接出文字并落盘。
                            let displayTitle = Self.sanitizedFileNameStatic(title)
                            let diarizationWasOn = diarizationEnabled && diarizationModelsAvailable
                            updateJob(id: jobID) { item in
                                item.fileName = displayTitle
                                item.resultText = text
                                item.transcriptSource = source
                                item.downloadPhase = nil
                                item.progress = 1
                                item.state = .completed
                                // 字幕直返分支无音频,物理上不可分离——保持字幕快速路径优先,只做一次性注记
                                if diarizationWasOn {
                                    item.diarizationNote = L("diarization.note.subtitleSource")
                                }
                            }
                            resultRecorder(text)
                            let via: String
                            switch source {
                            case .manualSubtitle: via = "subtitle_manual"
                            case .autoSubtitle: via = "subtitle_auto"
                            }
                            AnalyticsService.shared.track("link_transcribe_done", data: [
                                "site": Self.siteCategory(for: job.remoteURLString),
                                "via": via,
                                "char_count": text.count,
                            ])
                            let mdURL = Self.resolveMarkdownOutputURL(forRemoteTitle: displayTitle)
                            do {
                                try text.write(to: mdURL, atomically: true, encoding: .utf8)
                                updateJob(id: jobID) { $0.markdownURL = mdURL }
                            } catch {
                                print("[VowKy][FileTranscription] 字幕落盘失败: \(error.localizedDescription)")
                            }
                            metadataRecorder?(text, Self.makeFileMetadata(title: displayTitle, markdownURL: mdURL))
                            cleanupWorkDir(for: jobID)
                            continue   // 跳过 reading/transcribing
                        }
                    } catch is CancellationError {
                        updateJob(id: jobID) { $0.state = .cancelled }
                        cleanupWorkDir(for: jobID)
                        markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                        return
                    } catch {
                        // 取消可能被下游包成别的错误（如 URLSession 取消 → toolSetupFailed），
                        // 先按取消处理，避免把「用户点了取消」显示成「下载失败」。
                        guard !Task.isCancelled else {
                            updateJob(id: jobID) { $0.state = .cancelled }
                            cleanupWorkDir(for: jobID)
                            markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                            return
                        }
                        var message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        if case URLDownloadError.toolSetupFailed = error {
                            // 工具准备失败：把日志路径给出去，用户/支持能一眼定位是哪一段网络卡住。
                            message += "\n" + L("file.tool.error.logHint", ToolLogger.logFilePath)
                        }
                        updateJob(id: jobID) { $0.state = .failed(message) }
                        cleanupWorkDir(for: jobID)
                        AnalyticsService.shared.track("file_transcribe_fail", data: [
                            "kind": "link", "stage": "download",
                        ])
                        continue
                    }
                }

                // 取最新快照（链接任务此时已带 mediaURL），决定喂给转写管线的本地 URL 与 .md 命名方式。
                let isRemote = job.kind == .remoteURL
                let inputURL = jobs.first(where: { $0.id == jobID })?.transcriptionInputURL ?? job.url

                updateJob(id: jobID) { item in
                    item.state = .reading
                    item.progress = 0
                    item.resultText = ""
                    item.currentSegment = 0
                    item.totalSegments = 0
                    item.transcriptionPhase = nil
                    item.diarizationNote = nil
                    item.speakerCount = 0
                }

                let service = fileTranscriptionServiceFactory()
                do {
                    let finalText = try await service.transcribe(url: inputURL) { [weak self] update in
                        self?.apply(progressUpdate: update, to: jobID)
                    }
                    guard !Task.isCancelled else {
                        cleanupWorkDir(for: jobID)
                        markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                        return
                    }
                    updateJob(id: jobID) { job in
                        job.resultText = finalText
                        job.progress = 1
                        job.state = .completed
                    }
                    resultRecorder(finalText)
                    let finishedJob = jobs.first(where: { $0.id == jobID })
                    let diarizationWasOn = diarizationEnabled && diarizationModelsAvailable
                    let resolvedEngine = SpeechEngineConfigStore.resolvedEngine(diarizationOn: diarizationWasOn)
                    var doneData: [String: Any] = [
                        "char_count": finalText.count,
                        "diar": diarizationWasOn ? 1 : 0,
                        "speakers": finishedJob?.speakerCount ?? 0,
                        "engine": resolvedEngine == .speechAnalyzer ? "speechanalyzer" : "sensevoice",
                    ]
                    if finishedJob?.diarizationNote != nil {
                        doneData["diar_fallback"] = 1
                    }
                    if isRemote {
                        doneData["site"] = Self.siteCategory(for: job.remoteURLString)
                        doneData["via"] = "asr"
                        AnalyticsService.shared.track("link_transcribe_done", data: doneData)
                    } else {
                        AnalyticsService.shared.track("file_transcribe_done", data: doneData)
                    }

                    // 转写一完成就自动落盘 raw text .md（与录音流程一致）。
                    // 链接任务的「源」是即将删除的临时文件，必须落到固定的 Recordings 目录、用视频标题命名。
                    let mdURL: URL = isRemote
                        ? Self.resolveMarkdownOutputURL(forRemoteTitle: jobs.first(where: { $0.id == jobID })?.fileName ?? L("file.defaultName"))
                        : Self.resolveMarkdownOutputURL(for: inputURL)
                    do {
                        try finalText.write(to: mdURL, atomically: true, encoding: .utf8)
                        updateJob(id: jobID) { $0.markdownURL = mdURL }
                    } catch {
                        print("[VowKy][FileTranscription] 自动落盘失败: \(error.localizedDescription)")
                    }
                    let fileTitle = jobs.first(where: { $0.id == jobID })?.fileName ?? mdURL.deletingPathExtension().lastPathComponent
                    metadataRecorder?(finalText, Self.makeFileMetadata(title: fileTitle, markdownURL: mdURL))
                    cleanupWorkDir(for: jobID)   // 转写完即删临时媒体
                } catch is CancellationError {
                    cleanupWorkDir(for: jobID)
                    updateJob(id: jobID) { job in
                        job.state = .cancelled
                    }
                    markUnfinishedJobsCancelled(targetJobIDs: targetJobIDs)
                    return
                } catch {
                    cleanupWorkDir(for: jobID)
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    updateJob(id: jobID) { job in
                        job.state = .failed(message)
                    }
                    AnalyticsService.shared.track("file_transcribe_fail", data: [
                        "kind": isRemote ? "link" : "file", "stage": "transcribe",
                    ])
                }
            }
        }
    }

    func selectJob(_ id: UUID) {
        selectedJobID = id
        refreshInsertionTarget()
    }

    func removeJob(_ id: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == id }),
              canRemoveJob(jobs[index]) else {
            return
        }

        if let workDir = jobs[index].workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
        let removedSelectedJob = selectedJobID == id
        jobs.remove(at: index)
        if jobs.isEmpty {
            selectedJobID = nil
            statusMessage = nil
        } else if removedSelectedJob || selectedJobID == nil {
            selectedJobID = jobs[min(index, jobs.count - 1)].id
        }
        refreshInsertionTarget()
    }

    func cancel() {
        guard isRunning else { return }
        transcriptionTask?.cancel()
        markUnfinishedJobsCancelled(targetJobIDs: activeTargetJobIDs)
        sweepAllWorkDirs()   // 兜底清掉链接任务的临时下载目录（窗口关闭/取消时 weak self 可能来不及清）
    }

    func clear() {
        guard !isRunning else { return }
        sweepAllWorkDirs()
        jobs = []
        selectedJobID = nil
        statusMessage = nil
        refreshInsertionTarget()
    }

    /// 删除所有任务残留的临时下载目录。
    private func sweepAllWorkDirs() {
        for index in jobs.indices {
            if let workDir = jobs[index].workDir {
                try? FileManager.default.removeItem(at: workDir)
                jobs[index].workDir = nil
            }
        }
    }

    func copyResult() {
        guard canCopyResult else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(resultText, forType: .string)
        AnalyticsService.shared.trackHistoryCopy()
    }

    func saveResult() {
        guard canUseResult, let selectedJob else { return }

        let panel = NSSavePanel()
        panel.title = L("file.action.saveAs")
        // 允许 .md 和 .txt（用户可在 SavePanel 自由编辑扩展名）
        panel.allowedContentTypes = [.plainText, .data]
        panel.allowsOtherFileTypes = true
        panel.nameFieldStringValue = defaultSaveName(for: selectedJob)

        guard panel.runModal() == .OK, let url = panel.url else { return }

        let content = resultText
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            updateJob(id: selectedJob.id) { job in
                job.state = .failed(L("file.error.saveFailed", error.localizedDescription))
            }
        }
    }

    func saveAllResults() {
        guard canSaveAllResults else { return }

        let panel = NSOpenPanel()
        panel.title = L("file.picker.chooseFolder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        var usedNames: Set<String> = []
        for job in jobs where !job.resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let (content, ext) = (job.resultText, "txt")
            let fileURL = uniqueOutputFileURL(
                in: folderURL,
                baseName: (job.fileName as NSString).deletingPathExtension,
                ext: ext,
                usedNames: &usedNames
            )
            do {
                try content.write(to: fileURL, atomically: true, encoding: .utf8)
            } catch {
                updateJob(id: job.id) { item in
                    item.state = .failed(L("file.error.saveFailed", error.localizedDescription))
                }
            }
        }
    }

    /// 在 Finder 中显示当前选中 job 自动落盘的 .md 文件。
    func revealMarkdownInFinder() {
        guard let url = selectedJob?.markdownURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    var canRevealMarkdownInFinder: Bool {
        selectedJob?.markdownURL != nil
    }

    func insertResult() {
        guard canUseResult, hasInsertionTarget else { return }
        guard appState.activateTextInsertionTarget() else {
            hasInsertionTarget = false
            return
        }

        let text = resultText
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [appState] in
            Task { @MainActor in
                await (appState.textOutputService ?? TextOutputService()).insertText(text)
            }
        }
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !fileProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls = Array<URL?>(repeating: nil, count: fileProviders.count)

        for (index, provider) in fileProviders.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let nsURL = item as? NSURL {
                    url = nsURL as URL
                } else {
                    url = item as? URL
                }

                lock.lock()
                urls[index] = url
                lock.unlock()
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            self?.appendJobs(urls: urls.compactMap { $0 })
        }

        return true
    }

    private func applyDownload(_ update: DownloadProgress, to jobID: UUID) {
        updateJob(id: jobID) { job in
            job.state = .downloading
            // 阶段切换即归零：否则「准备工具」阶段涨到的进度会带进下一阶段，
            // 表现为「显示下载中但进度条已满」（工具准备完成后到第一条真实进度之间的空窗）。
            if job.downloadPhase != update.phase {
                job.progress = 0
            }
            job.downloadPhase = update.phase
            job.toolProgress = update.phase == .provisioningTools ? update.toolProgress : nil
            // 工具准备收尾（.ready）：外层 phase 没变，不会触发上面的阶段切换归零，
            // 而最后一个工具刚跑到 100% 时进度已是满格 —— 必须显式清零等下一阶段，
            // 否则又回到「显示下载中但进度条已满」。
            if update.phase == .provisioningTools, update.toolProgress?.phase == .ready {
                job.progress = 0
            }
            if let toolProgress = update.toolProgress,
               toolProgress.toolCount > 0,
               toolProgress.phase == .downloading,
               toolProgress.fractionCompleted >= 0 {
                // 多个工具串行下载：把「第 i 个的百分比」摊进整体 0...1。
                job.progress = (Double(toolProgress.toolIndex - 1) + toolProgress.fractionCompleted)
                    / Double(toolProgress.toolCount)
            } else if update.phase != .provisioningTools, update.fractionCompleted >= 0 {
                job.progress = min(1, max(0, update.fractionCompleted))
            }
        }
    }

    /// 为链接任务建唯一临时下载目录（NSTemporaryDirectory 下，OS 会自动回收，适合大且短命的媒体）。
    /// 埋点用站点分类：只报白名单类别，绝不上报原始 URL（隐私红线）。
    private static func siteCategory(for urlString: String?) -> String {
        guard let urlString, let host = URL(string: urlString)?.host?.lowercased() else { return "other" }
        if host.contains("youtube.com") || host.contains("youtu.be") { return "youtube" }
        if host.contains("bilibili.com") || host.contains("b23.tv") { return "bilibili" }
        return "other"
    }

    private static func makeWorkDir() -> URL {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("VowKy-URLDownloads", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 删除某任务的临时下载目录并清空其媒体引用（转写完/失败/取消都调用）。
    private func cleanupWorkDir(for jobID: UUID) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        if let workDir = jobs[index].workDir {
            try? FileManager.default.removeItem(at: workDir)
        }
        jobs[index].workDir = nil
        jobs[index].mediaURL = nil
        jobs[index].downloadPhase = nil
        jobs[index].toolProgress = nil
    }

    private func apply(progressUpdate: FileTranscriptionProgress, to jobID: UUID) {
        updateJob(id: jobID) { job in
            job.progress = min(1, max(0, progressUpdate.progress))
            job.currentSegment = progressUpdate.currentSegment
            job.totalSegments = progressUpdate.totalSegments
            job.resultText = progressUpdate.partialText
            job.transcriptionPhase = progressUpdate.phase
            if progressUpdate.diarizationFellBack, job.diarizationNote == nil {
                job.diarizationNote = L("diarization.note.fallback")
            }
            if progressUpdate.speakerCount > 0 {
                job.speakerCount = progressUpdate.speakerCount
            }

            switch progressUpdate.phase {
            case .reading:
                job.state = .reading
            case .separating, .transcribing:
                job.state = .transcribing
            case .finishing:
                job.state = .completed
            }
        }
    }

    private func updateJob(id: UUID, mutate: (inout FileTranscriptionJob) -> Void) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        mutate(&jobs[index])
    }

    private func normalizedFileKey(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private func markUnfinishedJobsCancelled(targetJobIDs: Set<UUID>?) {
        for index in jobs.indices
            where !jobs[index].isFinished && shouldIncludeJob(jobs[index], targetJobIDs: targetJobIDs) {
            jobs[index].state = .cancelled
        }
    }

    private func shouldStartJob(_ job: FileTranscriptionJob, targetJobIDs: Set<UUID>?) -> Bool {
        shouldIncludeJob(job, targetJobIDs: targetJobIDs) && isStartable(job.state)
    }

    private func shouldIncludeJob(_ job: FileTranscriptionJob, targetJobIDs: Set<UUID>?) -> Bool {
        guard let targetJobIDs else { return true }
        return targetJobIDs.contains(job.id)
    }

    private func isStartable(_ state: FileTranscriptionJobState) -> Bool {
        switch state {
        case .queued, .cancelled:
            return true
        case .downloading, .reading, .transcribing, .completed, .failed:
            return false
        }
    }

    /// 「准备下载工具」阶段的状态文案（纯函数，便于单测）。
    /// 下载中形如「正在下载 yt-dlp（1/2）· 18.2 MB / 36.4 MB · 2.1 MB/秒」。
    static func provisioningStatusText(_ toolProgress: ToolProvisionProgress?) -> String {
        guard let toolProgress else { return L("file.status.provisioningTools") }
        switch toolProgress.phase {
        case .checking, .ready:
            return toolProgress.isRefresh
                ? L("file.status.refreshingTools")
                : L("file.status.provisioningTools")
        case .downloading:
            var detail = toolProgress.totalBytes > 0
                ? "\(Self.formatBytes(toolProgress.bytesReceived)) / \(Self.formatBytes(toolProgress.totalBytes))"
                : Self.formatBytes(toolProgress.bytesReceived)
            if toolProgress.bytesPerSecond >= 0 {
                detail += " · " + L("file.status.tool.perSecond",
                                    Self.formatBytes(Int64(toolProgress.bytesPerSecond)))
            }
            return L("file.status.tool.downloading",
                     toolProgress.tool,
                     "\(toolProgress.toolIndex)/\(toolProgress.toolCount)",
                     detail)
        case .verifying:
            return L("file.status.tool.verifying", toolProgress.tool)
        case .installing:
            return L("file.status.tool.installing", toolProgress.tool)
        }
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// internal（非 private）：单测要直接断言各阶段的状态文案。
    func jobStatusText(_ job: FileTranscriptionJob) -> String {
        switch job.state {
        case .queued:
            return L("file.row.waiting")
        case .downloading:
            switch job.downloadPhase {
            case .provisioningTools: return Self.provisioningStatusText(job.toolProgress)
            case .resolving:         return L("file.status.resolving")
            case .fetchingSubtitles: return L("file.status.fetchingSubtitles")
            case .extractingAudio:   return L("file.status.extractingAudio")
            case .downloading, .none: return L("file.status.downloading")
            }
        case .reading:
            return L("file.status.readingAudio")
        case .transcribing:
            if job.transcriptionPhase == .separating {
                return L("diarization.status.separating")
            }
            guard job.totalSegments > 0 else { return L("file.status.transcribing") }
            return L("file.status.transcribingSegment", job.currentSegment, job.totalSegments)
        case .completed:
            return L("file.status.transcribeCompleted")
        case .cancelled:
            return job.resultText.isEmpty ? L("file.status.cancelled") : L("file.status.cancelledKeptResult")
        case .failed(let message):
            return message
        }
    }

    private func defaultSaveName(for job: FileTranscriptionJob) -> String {
        let baseName = (job.fileName as NSString).deletingPathExtension
        let base = baseName.isEmpty ? L("file.defaultName") : baseName
        return "\(base).txt"
    }

    private func uniqueOutputFileURL(
        in folderURL: URL,
        baseName: String,
        ext: String,
        usedNames: inout Set<String>
    ) -> URL {
        let cleanBaseName = sanitizedFileName(baseName.isEmpty ? L("file.defaultName") : baseName)
        var candidate = "\(cleanBaseName).\(ext)"
        var suffix = 2
        while usedNames.contains(candidate)
            || FileManager.default.fileExists(atPath: folderURL.appendingPathComponent(candidate).path) {
            candidate = "\(cleanBaseName)-\(suffix).\(ext)"
            suffix += 1
        }
        usedNames.insert(candidate)
        return folderURL.appendingPathComponent(candidate)
    }

    private func sanitizedFileName(_ name: String) -> String {
        Self.sanitizedFileNameStatic(name)
    }

    private static func sanitizedFileNameStatic(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:")
        let parts = name.components(separatedBy: invalid)
        let cleaned = parts.joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? L("file.defaultName") : cleaned
    }

    /// 为给定音频 URL 选一个可写的 .md 落盘位置：优先音频同目录；
    /// 同目录不可写时回退到 `~/Documents/VowKy Recordings/`。同名时加 `-2` / `-3` 后缀。
    static func resolveMarkdownOutputURL(for audioURL: URL) -> URL {
        let baseName = (audioURL.lastPathComponent as NSString).deletingPathExtension
        let safeBase = sanitizedFileNameStatic(baseName)

        let audioDir = audioURL.deletingLastPathComponent()
        if FileManager.default.isWritableFile(atPath: audioDir.path) {
            return pickNonExisting(dir: audioDir, base: safeBase)
        }

        let fallback = RecordingTranscriptionOutputStore.defaultOutputDirectory()
        try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
        return pickNonExisting(dir: fallback, base: safeBase)
    }

    /// 链接任务的 .md 落盘：固定存到 `~/Documents/VowKy Recordings/`，用视频标题命名（临时媒体目录会被删，不能落那）。
    static func resolveMarkdownOutputURL(forRemoteTitle title: String) -> URL {
        let safeBase = sanitizedFileNameStatic(title)
        let dir = RecordingTranscriptionOutputStore.defaultOutputDirectory()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return pickNonExisting(dir: dir, base: safeBase)
    }

    private static func pickNonExisting(dir: URL, base: String) -> URL {
        var url = dir.appendingPathComponent("\(base).md")
        var suffix = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base)-\(suffix).md")
            suffix += 1
        }
        return url
    }

    private func clampedProgress(_ value: Double) -> Double {
        min(1, max(0, value))
    }

    private func fileSize(for url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize else {
            return nil
        }
        return Int64(fileSize)
    }

    private static var allowedContentTypes: [UTType] {
        let explicitTypes = [
            "wav", "mp3", "m4a", "aac", "aiff", "aif", "flac",
            "mp4", "mov", "m4v"
        ].compactMap { UTType(filenameExtension: $0) }
        return [.audio, .movie] + explicitTypes
    }
}
