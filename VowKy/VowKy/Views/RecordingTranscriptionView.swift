import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Recording Transcription Window Controller

@MainActor
final class RecordingTranscriptionWindowController {
    static let shared = RecordingTranscriptionWindowController()

    private var window: NSWindow?
    private var viewModel: RecordingTranscriptionViewModel?
    /// willClose 观察者 token：窗口关闭时移除，避免每次开→关累积一个僵尸注册
    private var closeObserver: NSObjectProtocol?
    /// 窗口委托（NSWindow.delegate 是弱引用，由控制器持有）：提供不注册拖放类型的 field editor
    private let windowDelegate = RecordingWindowDelegate()

    /// 供 AppDelegate.applicationShouldTerminate 检查/驱动当前的录音流程。
    var activeViewModel: RecordingTranscriptionViewModel? { viewModel }

    /// 录音窗口本身（「插入图片」的文件选择器以 sheet 挂在它上面）。
    var hostWindow: NSWindow? { window }

    static func makeWindow(rootView: some View) -> NSWindow {
        // SwiftUI 视图直接当窗口内容时，内容一变它就重写窗口最小尺寸（实测 660 被改成 228，关掉 sizingOptions 则改成 0），
        // 能拉到把底下那排按钮切掉。中间垫一层普通视图，它就只管自己。
        let hosting = NSHostingController(rootView: rootView)
        hosting.sizingOptions = []
        let container = NSViewController()
        container.view = NSView(frame: NSRect(origin: .zero, size: RecordingTranscriptionView.defaultContentSize))
        container.addChild(hosting)
        hosting.view.frame = container.view.bounds
        hosting.view.autoresizingMask = [.width, .height]
        container.view.addSubview(hosting.view)
        let window = NSWindow(contentViewController: container)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        // 屏幕调成「更大文字」的小笔记本放不下最小高度：按屏幕收，别让底下那排按钮跑到屏幕外
        let titleBar = window.frame.height - window.contentLayoutRect.height
        let available = (window.screen ?? NSScreen.main).map { $0.visibleFrame.height - titleBar } ?? .greatestFiniteMagnitude
        let size = RecordingTranscriptionView.contentSizes(availableHeight: available)
        window.setContentSize(size.initial)
        window.contentMinSize = size.min
        return window
    }

    /// - Parameter startAction: 窗口就绪后如何开录；nil = 普通 `start()`（自愈重启后改走 `startAfterSelfHeal`）。
    func showWindow(appState: AppState, startAction: ((RecordingTranscriptionViewModel) -> Void)? = nil) {
        NSApp.setActivationPolicy(.regular)
        let startAction = startAction ?? { $0.start() }

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if let viewModel {
                startAction(viewModel)
            }
            return
        }

        let viewModel = RecordingTranscriptionViewModel(
            appState: appState,
            metadataRecorder: { text, meta in
                HistoryStore.shared.insertWithMetadata(content: text, sourceType: meta.sourceType, metadata: meta)
            },
            diarizer: SubprocessSpeakerDiarizer(numSpeakers: { DiarizationConfigStore.recordingSpeakerCount() }),
            // 全自动终稿路由（按本地终稿文本判语言；macOS 26+ 自动生效，分离开启/旧系统为 nil）
            analyzerAutoFinalPassProvider: RecordingTranscriptionViewModel.liveAnalyzerAutoFinalPassProvider(),
            // 完成后把插入的图片内嵌进 .md（隐藏开关 recording.images.embed，缺省开）
            embedImagesProvider: RecordingTranscriptionViewModel.liveEmbedImagesProvider()
        )
        let view = RecordingTranscriptionView(viewModel: viewModel)
            .environmentObject(LocalizationManager.shared)
        let window = Self.makeWindow(rootView: view)
        window.title = L("window.recording.title")
        window.backgroundColor = NSColor(
            red: 247.0 / 255.0,
            green: 250.0 / 255.0,
            blue: 240.0 / 255.0,
            alpha: 1
        )
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        // 给文件名框提供不注册拖放类型的 field editor：编辑态下落在文件名框上的图片拖放也穿透到内容区 .onDrop
        window.delegate = windowDelegate
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if let token = self.closeObserver {
                    NotificationCenter.default.removeObserver(token)
                    self.closeObserver = nil
                }
                // 退出流程中由 AppDelegate 驱动 stop()，这里不能 cancel 否则会删除正在保存的文件
                if self.viewModel?.isFinalizingForQuit != true {
                    self.viewModel?.cancel()
                }
                self.viewModel = nil
                self.window = nil
                NSApp.setActivationPolicy(.accessory)
            }
        }

        self.viewModel = viewModel
        self.window = window
        startAction(viewModel)
    }
}

/// 整个录音窗口是图片拖放落点。只在录音中/暂停中接受（validateDrop），其他状态系统显示禁止光标、不高亮。
/// performDrop 同步从拖拽剪贴板读文件 URL（不用 NSItemProvider 异步解析）：松手即入链，stop() 必等到这一批。
private struct RecordingImageDropDelegate: DropDelegate {
    let viewModel: RecordingTranscriptionViewModel
    @Binding var isTargeted: Bool

    func validateDrop(info: DropInfo) -> Bool {
        viewModel.canInsertImages && info.hasItemsConforming(to: [.fileURL])
    }

    func dropEntered(info: DropInfo) { isTargeted = true }

    func dropExited(info: DropInfo) { isTargeted = false }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }

    func performDrop(info: DropInfo) -> Bool {
        isTargeted = false   // 成功落下后系统不再回调 dropExited，这里自己收尾
        let objects = NSPasteboard(name: .drag).readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [NSURL] ?? []
        return viewModel.handleImageDrop(urls: objects.map { $0 as URL })
    }
}

// MARK: - View

struct RecordingTranscriptionView: View {
    /// 窗口最小内容高要装得下最挤的情形：插了图、三条黄条都亮、英文、窗口最窄。
    /// 往窗口里加东西先看 RecordingWindowScreenshotTests。
    static let defaultContentSize = NSSize(width: 740, height: 680)
    static let minContentSize = NSSize(width: 540, height: 660)

    static func contentSizes(availableHeight: CGFloat) -> (initial: NSSize, min: NSSize) {
        (NSSize(width: defaultContentSize.width, height: min(defaultContentSize.height, availableHeight)),
         NSSize(width: minContentSize.width, height: min(minContentSize.height, availableHeight)))
    }

    @EnvironmentObject private var loc: LocalizationManager
    @ObservedObject var viewModel: RecordingTranscriptionViewModel
    /// 窗口实在太矮（小屏幕上几条提示全亮）时，收掉转写卡片的底部，底下「取消、暂停、完成」那排永远留在窗口里。
    /// 单测量内容真正要多高时关掉。
    var cutsCardWhenShort = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 文件名输入框是否聚焦：聚焦时把 Esc 从「取消录音」上摘掉，只用来失焦。
    @FocusState private var isFileNameFocused: Bool
    /// 图片拖拽悬停在窗口上（且本次拖放可接受）：显示虚线高亮遮罩。
    @State private var isImageDropTargeted = false

    var body: some View {
        ZStack {
            VStack(spacing: 8) {
                header
                recordingCard
                transcriptCard
                footer
            }
            .padding(12)
            .frame(minWidth: Self.minContentSize.width)   // 不写最矮：写了会盖住内容真正要的高度，装不下也看不出来
            .background(
                LinearGradient(
                    colors: [
                        TranscriptionTheme.background,
                        TranscriptionTheme.secondaryBackground,
                        TranscriptionTheme.elevatedBackground
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )

            if isImageDropTargeted {
                imageDropOverlay
            }

            if viewModel.isFinalizingForQuit {
                finalizingForQuitOverlay
            }
        }
        .background(translationHost)
        // 挂在最外层 ZStack：高亮遮罩是其子视图，悬停在遮罩上仍属同一落点，不会抖动
        .onDrop(
            of: [.fileURL],
            delegate: RecordingImageDropDelegate(viewModel: viewModel, isTargeted: $isImageDropTargeted)
        )
    }

    /// Apple 翻译引擎的 session 宿主（不可见）。LLM 引擎或翻译关闭时为空。
    @ViewBuilder
    private var translationHost: some View {
        #if canImport(Translation)
        if #available(macOS 15.0, *),
           viewModel.translationConfig.enabled,
           viewModel.translationConfig.engine == .apple,
           let provider = viewModel.translationProvider as? AppleTranslationProvider,
           let coordinator = viewModel.translationCoordinator {
            AppleTranslationHostView(
                provider: provider,
                coordinator: coordinator,
                target: viewModel.translationConfig.target
            )
        }
        #endif
    }

    /// 音频来源选择。系统声音走 macOS 14.4+ 的 process tap,低版本整个控件不渲染。
    /// 录音中置灰(会话按 start 快照定格),改法=取消 → 改 → 重新录音。
    @ViewBuilder
    private var audioSourceControls: some View {
        if #available(macOS 14.4, *) {
            Menu {
                ForEach(RecordingAudioSource.allCases, id: \.self) { source in
                    Button {
                        viewModel.setAudioSource(source)
                    } label: {
                        if source == viewModel.displayedAudioSource {
                            Label(loc.string(source.localizationKey), systemImage: "checkmark")
                        } else {
                            Text(loc.string(source.localizationKey))
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: viewModel.displayedAudioSource.symbolName)
                        .font(.system(size: 10, weight: .semibold))
                    Text(loc.string(viewModel.displayedAudioSource.localizationKey))
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundColor(TranscriptionTheme.accentDark)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(viewModel.isActivelyRecording)
            .help(loc.string("recording.audioSource.help"))
        }
    }

    private var translationControls: some View {
        HStack(spacing: 8) {
            audioSourceControls

            Toggle(isOn: Binding(
                get: { viewModel.translationConfig.enabled },
                set: { viewModel.setTranslationEnabled($0) }
            )) {
                Text(loc.string("recording.translation.toggle"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TranscriptionTheme.textSecondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .fixedSize()

            if viewModel.translationConfig.enabled {
                Menu {
                    ForEach(TranslationTarget.presets, id: \.target) { preset in
                        Button {
                            viewModel.setTranslationTarget(preset.target)
                        } label: {
                            if preset.target == viewModel.translationConfig.target {
                                Label(preset.name, systemImage: "checkmark")
                            } else {
                                Text(preset.name)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "globe")
                            .font(.system(size: 10, weight: .semibold))
                        Text(viewModel.translationConfig.target.displayName)
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundColor(TranscriptionTheme.accentDark)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Toggle(isOn: Binding(
                get: { viewModel.subtitleEnabled },
                set: { viewModel.setSubtitleEnabled($0) }
            )) {
                Text(loc.string("recording.subtitle.toggle"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TranscriptionTheme.textSecondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .fixedSize()
            .help(loc.string("recording.subtitle.help"))

            Toggle(isOn: Binding(
                get: { viewModel.diarizationEnabled },
                set: { viewModel.setDiarizationEnabled($0) }
            )) {
                Text(loc.string("diarization.toggle"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TranscriptionTheme.textSecondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .fixedSize()
            .disabled(!viewModel.diarizationModelsAvailable)
            .help(viewModel.diarizationModelsAvailable
                ? loc.string("diarization.help.toggle")
                : loc.string("diarization.help.modelsMissing"))

            if viewModel.diarizationEnabled {
                Menu {
                    Button {
                        viewModel.setDiarizationSpeakerCount(0)
                    } label: {
                        if viewModel.diarizationSpeakerCount == 0 {
                            Label(loc.string("diarization.speakerCount.auto"), systemImage: "checkmark")
                        } else {
                            Text(loc.string("diarization.speakerCount.auto"))
                        }
                    }
                    ForEach(2...6, id: \.self) { count in
                        Button {
                            viewModel.setDiarizationSpeakerCount(count)
                        } label: {
                            if viewModel.diarizationSpeakerCount == count {
                                Label(loc.string("diarization.speakerCount.value", count), systemImage: "checkmark")
                            } else {
                                Text(loc.string("diarization.speakerCount.value", count))
                            }
                        }
                    }
                } label: {
                    Text(viewModel.diarizationSpeakerCount == 0
                        ? loc.string("diarization.speakerCount.auto")
                        : loc.string("diarization.speakerCount.value", viewModel.diarizationSpeakerCount))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(TranscriptionTheme.accentDark)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(loc.string("diarization.speakerCount.help"))
            }
        }
    }

    private var finalizingForQuitOverlay: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text(loc.string("recording.quitOverlay.title"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                Text(loc.string("recording.quitOverlay.subtitle"))
                    .font(.system(size: 11))
                    .foregroundColor(.white.opacity(0.7))
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color.black.opacity(0.55))
            )
        }
        .transition(.opacity)
    }

    /// 图片拖拽悬停高亮：虚线落区 + 居中提示。配色与文件转写页落区一致；不拦截点击/拖放命中。
    private var imageDropOverlay: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16)
                .fill(TranscriptionTheme.accentBright.opacity(0.16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(
                            TranscriptionTheme.accentMain,
                            style: StrokeStyle(lineWidth: 2, dash: [8, 5])
                        )
                )
                .padding(6)
            VStack(spacing: 10) {
                Image(systemName: "photo.badge.plus")
                    .font(.system(size: 34))
                    .foregroundColor(TranscriptionTheme.accentDark)
                Text(loc.string("recording.images.dropHint"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(TranscriptionTheme.textSecondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 10)
                            .fill(TranscriptionTheme.cardBackground)
                    )
            }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(TranscriptionTheme.accentDark)
                .frame(width: 34, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(TranscriptionTheme.accentBright.opacity(0.35))
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(loc.string("recording.header.title"))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(TranscriptionTheme.textPrimary)
                Text(loc.string("recording.header.subtitle"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TranscriptionTheme.textMuted)
                    .lineLimit(1)
            }

            Spacer()

            Button {
                TranscriptionHistoryWindowController.shared.showWindow(filter: .recording)
            } label: {
                Label(loc.string("recording.action.history"), systemImage: "clock.arrow.circlepath")
            }
            .buttonStyle(TranscriptionGhostButtonStyle())
            .help(loc.string("recording.action.history"))

            statusPill
        }
        .padding(.leading, 2)
        .padding(.trailing, 4)
        .frame(height: 42)
    }

    private var statusPill: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(statusDotColor)
                .frame(width: 7, height: 7)
                .overlay(
                    Circle()
                        .stroke(statusDotColor.opacity(isLiveState ? 0.28 : 0), lineWidth: isLiveState ? 5 : 0)
                )
            Text(statusBadgeText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(TranscriptionTheme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            Capsule()
                .fill(TranscriptionTheme.cardBackground.opacity(0.82))
                .overlay(
                    Capsule()
                        .stroke(TranscriptionTheme.borderLight, lineWidth: 1)
                )
        )
    }

    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                RecordingPulseIcon(
                    state: viewModel.state,
                    level: viewModel.audioLevel,
                    reduceMotion: reduceMotion
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(cardTitle)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(TranscriptionTheme.textPrimary)
                        .lineLimit(1)

                    Text(headerSubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(TranscriptionTheme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 3) {
                    Text(headerDurationText)
                        .font(.system(size: 30, weight: .semibold, design: .monospaced))
                        .foregroundColor(TranscriptionTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    Text(durationCaption)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(TranscriptionTheme.textMuted)
                }
            }

            RecordingWaveformView(
                bands: viewModel.waveformBands,
                isActive: viewModel.state == .recording,
                isProcessing: viewModel.state == .loadingModel || viewModel.state == .finishing
            )
            .frame(height: 36)

            if viewModel.state == .finishing {
                VStack(alignment: .leading, spacing: 6) {
                    if let fraction = viewModel.finalizationFraction {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .tint(TranscriptionTheme.accentDeep)
                            .frame(height: 8)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .tint(TranscriptionTheme.accentDeep)
                            .frame(height: 8)
                    }
                    Text(loc.string("recording.finishing.hint"))
                        .font(.system(size: 11))
                        .foregroundColor(TranscriptionTheme.textMuted)
                        .lineLimit(2)
                }
            } else if viewModel.state == .loadingModel {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(TranscriptionTheme.accentDeep)
                    .frame(height: 4)
            }
        }
        .padding(14)
        .frame(minHeight: 104)
        .transcriptionCardStyle()
    }

    /// 转写卡底部「保存为」栏（用户 2026-09-15 选定的布局 4）：
    /// 目录标签 + 文件名（录音进行中可编辑，完成时按此名落盘；其余状态只读显示最终名）+ 格式徽章。
    private var saveAsRow: some View {
        HStack(spacing: 8) {
            Text(loc.string("recording.saveAs.label"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(TranscriptionTheme.textSecondary)
                .fixedSize()

            // 目录固定为 文稿/VowKy Recordings，标签很短：fixedSize 保证它不被文件名输入框挤成零宽
            Text(outputDirectoryLabel)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(TranscriptionTheme.accentDarkest)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(TranscriptionTheme.accentBright.opacity(0.32))
                )

            if viewModel.canEditFileName {
                TextField(fileNamePlaceholder, text: $viewModel.fileNameDraft)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .font(.system(size: 14))
                    .frame(maxWidth: .infinity)
                    .focused($isFileNameFocused)
                    .onSubmit { isFileNameFocused = false }
                    // Esc 只失焦，不能顺着响应链去触发「取消录音」（那会删掉音频）
                    .onExitCommand { isFileNameFocused = false }
                    .help(loc.string("recording.fileName.help"))
            } else {
                // 有真实产物时显示最终名；空闲/取消/无产物失败态只显示灰色占位，别伪装成一个名字
                Text(finalFileName ?? loc.string("recording.fileName.placeholder"))
                    .font(.system(size: 14, weight: finalFileName == nil ? .regular : .medium))
                    .foregroundColor(finalFileName == nil ? TranscriptionTheme.textMuted : TranscriptionTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            formatChip(".md")
            formatChip(".wav")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TranscriptionTheme.secondaryBackground)
        )
    }

    /// 转写卡底部「已插入图片」条：张数 + 横向缩略图（带 mm:ss），录音中可点 × 移除。样式对齐 saveAsRow。
    private var insertedImagesRow: some View {
        HStack(spacing: 8) {
            if !viewModel.insertedImages.isEmpty {
                Label(loc.string("recording.images.count", viewModel.insertedImages.count), systemImage: "photo")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(TranscriptionTheme.textSecondary)
                    .fixedSize()
            }
            // 有图片批次在后台复制/生成缩略图，或完成后正把图片内嵌进文稿：小转圈
            if viewModel.pendingImageInsertions > 0 || viewModel.isEmbeddingImages {
                ProgressView().controlSize(.small)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.insertedImages) { image in
                        insertedImageThumbnail(image)
                    }
                }
                // 给右上角 × 按钮的外溢留出空间，避免被 ScrollView 裁掉
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(TranscriptionTheme.secondaryBackground)
        )
    }

    private func insertedImageThumbnail(_ image: RecordingImageAnchor) -> some View {
        VStack(spacing: 2) {
            Group {
                if let thumbnail = viewModel.imageThumbnails[image.id] {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo")
                        .font(.system(size: 14))
                        .foregroundColor(TranscriptionTheme.textMuted)
                }
            }
            .frame(width: 36, height: 36)
            .background(TranscriptionTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topTrailing) {
                if viewModel.canInsertImages {
                    Button {
                        viewModel.removeInsertedImage(image)
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(TranscriptionIconButtonStyle(tint: TranscriptionTheme.textMuted))
                    .scaleEffect(0.7)
                    .offset(x: 8, y: -8)
                    .help(loc.string("recording.images.remove"))
                }
            }

            Text(insertedImageTimeText(image.displaySeconds))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(TranscriptionTheme.textMuted)
        }
    }

    /// 与落盘 .md 的 alt 文本同口径：displaySeconds 向下取整的 mm:ss
    private func insertedImageTimeText(_ seconds: TimeInterval) -> String {
        let totalSeconds = max(0, Int(seconds.rounded(.down)))
        return String(format: "%02d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    private func formatChip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(TranscriptionTheme.accentDarkest)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(TranscriptionTheme.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(TranscriptionTheme.border, lineWidth: 1)
            )
    }

    /// 目录标签：父目录的 Finder 显示名（中文系统下「文稿」）+ 目录名，如「文稿/VowKy Recordings/」。
    private var outputDirectoryLabel: String {
        let directory: URL
        if let output = viewModel.output {
            directory = output.textURL.deletingLastPathComponent()
        } else if let recovered = viewModel.recoveredAudioURL {
            directory = recovered.deletingLastPathComponent()
        } else {
            directory = RecordingTranscriptionOutputStore.defaultOutputDirectory()
        }
        let parent = FileManager.default.displayName(atPath: directory.deletingLastPathComponent().path)
        return "\(parent)/\(directory.lastPathComponent)/"
    }

    private var fileNamePlaceholder: String {
        viewModel.preparedBaseName ?? loc.string("recording.fileName.placeholder")
    }

    /// 已落盘的最终基名（完成态取 .md，失败保留音频时取 .wav）；没有产物为 nil。
    private var finalFileName: String? {
        if let textURL = viewModel.output?.textURL {
            return textURL.deletingPathExtension().lastPathComponent
        }
        if let audioURL = viewModel.recoveredAudioURL {
            return audioURL.deletingPathExtension().lastPathComponent
        }
        return nil
    }

    private var headerSubtitle: String {
        if viewModel.state == .finishing {
            let segment = viewModel.finalizationSegmentText ?? loc.string("recording.segment.preparing")
            if let eta = viewModel.finalizationETAText {
                return loc.string("recording.headerSubtitle.segmentETA", segment, eta)
            }
            return segment
        }
        return viewModel.statusText
    }

    private var headerDurationText: String {
        viewModel.state == .finishing ? viewModel.finalizationDurationText : viewModel.durationText
    }

    private var transcriptNotes: [String] {
        [viewModel.diarizationNote, viewModel.engineNote, viewModel.fileNameNote, viewModel.imageNote].compactMap { $0 }
    }

    @ViewBuilder
    private var transcriptTitle: some View {
        Image(systemName: transcriptIconName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(TranscriptionTheme.accentDark)

        Text(loc.string("recording.transcript.title"))
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(TranscriptionTheme.textPrimary)
            .lineLimit(1)

        Text(transcriptBadgeText)
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(TranscriptionTheme.accentDarkest)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(TranscriptionTheme.accentBright.opacity(0.32))
            )

        if viewModel.state == .loadingModel || viewModel.state == .finishing {
            ProgressView()
                .controlSize(.small)
                .tint(TranscriptionTheme.accentDeep)
        }
    }

    @ViewBuilder
    private var transcriptCharCount: some View {
        if !viewModel.transcriptText.isEmpty {
            Text(loc.string("recording.transcript.charCount", viewModel.transcriptText.count))
                .font(.system(size: 11))
                .foregroundColor(TranscriptionTheme.textMuted)
                .lineLimit(1)
        }
    }

    private var transcriptCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    transcriptTitle
                    Spacer(minLength: 0)
                    translationControls
                    transcriptCharCount
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        transcriptTitle
                        Spacer(minLength: 0)
                        transcriptCharCount
                    }
                    translationControls
                }
            }

            // 这几句放进标题那一行会被截断：单独占一条，写全。
            if !transcriptNotes.isEmpty {
                Label(transcriptNotes.joined(separator: "\n"), systemImage: "exclamationmark.circle")
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundColor(TranscriptionTheme.warning)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(TranscriptionTheme.warning.opacity(0.14))
                    )
                    .transition(.opacity)
            }

            // 系统声音路连续 ≥10s 全零的非阻断告警:混合模式下麦克风会照常出字,
            // 没有这条黄条用户看不出系统声一路已失效(会原样复现「只录到自己」的故障)。
            if viewModel.systemAudioSilenceWarning {
                Label(loc.string("recording.systemAudio.silenceWarning"), systemImage: "speaker.slash")
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)   // 占够行数：后半句是该怎么办，不能截掉
                    .foregroundColor(TranscriptionTheme.warning)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(TranscriptionTheme.warning.opacity(0.14))
                    )
                    .transition(.opacity)
            }

            // 麦克风数字全零告警：中途变全零（或混合模式下系统一路已有内容）只提醒、不打断，
            // 可修复时带「修复并重新开始录音」按钮（先保存本次录音，成功后才重启）。
            if let warning = viewModel.micZeroWarning {
                HStack(spacing: 8) {
                    Label(
                        loc.string(warning == .repairable
                            ? "recording.micZero.midSessionWarning"
                            : "recording.micZero.manualRestartWarning"),
                        systemImage: "mic.slash"
                    )
                    .font(.system(size: 11, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundColor(TranscriptionTheme.warning)
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if warning == .repairable {
                        Button {
                            viewModel.repairMicAndRestartRecording()
                        } label: {
                            Text(loc.string("recording.micZero.repairButton"))
                        }
                        .buttonStyle(TranscriptionSecondaryButtonStyle())
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(TranscriptionTheme.warning.opacity(0.14))
                )
                .transition(.opacity)
            }

            if let note = viewModel.selfHealNote {
                Label(note, systemImage: "checkmark.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(TranscriptionTheme.accentDark)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(TranscriptionTheme.accentBright.opacity(0.32))
                    )
                    .transition(.opacity)
            }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(TranscriptionTheme.secondaryBackground.opacity(0.72))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(TranscriptionTheme.borderLight, lineWidth: 1)
                    )

                if let coordinator = viewModel.translationCoordinator, viewModel.bilingualViewActive {
                    BilingualTranscriptView(
                        coordinator: coordinator,
                        emptyText: emptyTranscriptText
                    )
                } else {
                    if viewModel.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(emptyTranscriptText)
                            .font(.system(size: 14))
                            .foregroundColor(TranscriptionTheme.textMuted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                    }

                    LiveTranscriptTextView(text: viewModel.transcriptText, followsTail: viewModel.isActivelyRecording)
                }
            }
            .frame(minHeight: 48, maxHeight: .infinity)   // 挤的时候让正文先缩，按钮和提示不能少
            .clipShape(RoundedRectangle(cornerRadius: 10))

            if !viewModel.insertedImages.isEmpty || viewModel.pendingImageInsertions > 0 {
                insertedImagesRow
            }

            saveAsRow
        }
        .padding(12)
        .frame(minHeight: cutsCardWhenShort ? 0 : nil, maxHeight: .infinity, alignment: .top)
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.systemAudioSilenceWarning)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.micZeroWarning)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: transcriptNotes)
        .transcriptionCardStyle()
    }

    private var footer: some View {
        HStack(spacing: 9) {
            sessionButtons
                .layoutPriority(2)   // 地方不够时先保这几个的字，再轮到右边两个

            Spacer(minLength: 0)

            ViewThatFits(in: .horizontal) {
                outputButtons
                outputButtons.labelStyle(.iconOnly)
            }
            .layoutPriority(1)
        }
        .controlSize(.small)
        .frame(height: 34)
    }

    private var sessionButtons: some View {
        HStack(spacing: 9) {
            if viewModel.canCancel {
                Button {
                    viewModel.cancel()
                } label: {
                    Label(loc.string("recording.button.cancel"), systemImage: "xmark")
                }
                .buttonStyle(TranscriptionGhostButtonStyle())
                // 输入框聚焦时摘掉 Esc：否则在文件名里按 Esc 会取消录音并删除音频
                .keyboardShortcut(isFileNameFocused ? nil : .cancelAction)
            } else {
                Button {
                    viewModel.start()
                } label: {
                    Label(loc.string("recording.button.reRecord"), systemImage: "record.circle")
                }
                .buttonStyle(TranscriptionPrimaryButtonStyle())
                .disabled(!viewModel.canStart)
                .keyboardShortcut(.return, modifiers: [])
            }

            if viewModel.canPause {
                Button {
                    viewModel.pause()
                } label: {
                    Label(loc.string("recording.button.pause"), systemImage: "pause.circle")
                }
                .buttonStyle(TranscriptionSecondaryButtonStyle())
                .keyboardShortcut("p", modifiers: .command)
            } else if viewModel.canResume {
                Button {
                    viewModel.resume()
                } label: {
                    Label(loc.string("recording.button.resume"), systemImage: "play.circle.fill")
                }
                .buttonStyle(TranscriptionPrimaryButtonStyle())
                .keyboardShortcut("p", modifiers: .command)
            }

            if viewModel.canStop {
                // 暂停态「继续」升为主按钮，「完成」降为次按钮；录音态维持原主次
                if viewModel.state == .paused {
                    Button {
                        viewModel.stop()
                    } label: {
                        Label(loc.string("recording.button.finish"), systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(TranscriptionSecondaryButtonStyle())
                } else {
                    Button {
                        viewModel.stop()
                    } label: {
                        Label(loc.string("recording.button.finish"), systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(TranscriptionPrimaryButtonStyle())
                }
            }

            if viewModel.canInsertImages {
                Button {
                    viewModel.insertImages(presentingWindow: RecordingTranscriptionWindowController.shared.hostWindow)
                } label: {
                    Label(loc.string("recording.button.insertImages"), systemImage: "photo.badge.plus")
                }
                .buttonStyle(TranscriptionSecondaryButtonStyle())
                .keyboardShortcut("i", modifiers: .command)
                .help(loc.string("recording.images.help"))
            }
        }
    }

    private var outputButtons: some View {
        HStack(spacing: 9) {
            Button {
                viewModel.copyResult()
            } label: {
                Label(loc.string("recording.button.copy"), systemImage: "doc.on.doc")
            }
            .buttonStyle(TranscriptionSecondaryButtonStyle())
            .help(loc.string("recording.button.copy"))
            .disabled(!viewModel.canCopyResult)

            Button {
                viewModel.openOutputFolder()
            } label: {
                Label(loc.string("recording.button.openFolder"), systemImage: "folder")
            }
            .buttonStyle(TranscriptionSecondaryButtonStyle())
            .help(loc.string("recording.button.openFolder"))
            .disabled(!viewModel.canOpenOutputFolder)
        }
    }

    private var isLiveState: Bool {
        viewModel.state == .recording || viewModel.state == .loadingModel || viewModel.state == .finishing
    }

    private var statusBadgeText: String {
        switch viewModel.state {
        case .idle:
            return loc.string("recording.badge.ready")
        case .loadingModel:
            return loc.string("recording.badge.loading")
        case .recording:
            return loc.string("recording.badge.live")
        case .paused:
            return loc.string("recording.badge.paused")
        case .finishing:
            return loc.string("recording.badge.finalizing")
        case .completed:
            return loc.string("recording.badge.saved")
        case .cancelled:
            return loc.string("recording.badge.cancelled")
        case .failed:
            return loc.string("recording.badge.failed")
        }
    }

    private var cardTitle: String {
        switch viewModel.state {
        case .idle:
            return loc.string("recording.cardTitle.idle")
        case .loadingModel:
            return loc.string("recording.cardTitle.loadingModel")
        case .recording:
            return loc.string("recording.cardTitle.recording")
        case .paused:
            return loc.string("recording.cardTitle.paused")
        case .finishing:
            return loc.string("recording.cardTitle.finishing")
        case .completed:
            return loc.string("recording.cardTitle.completed")
        case .cancelled:
            return loc.string("recording.cardTitle.cancelled")
        case .failed:
            return loc.string("recording.cardTitle.failed")
        }
    }

    private var durationCaption: String {
        switch viewModel.state {
        case .completed:
            return loc.string("recording.durationCaption.total")
        case .finishing:
            return loc.string("recording.durationCaption.processing")
        case .paused:
            return loc.string("recording.durationCaption.paused")
        default:
            return loc.string("recording.durationCaption.current")
        }
    }

    private var transcriptBadgeText: String {
        switch viewModel.state {
        case .completed:
            return loc.string("recording.transcriptBadge.completed")
        case .finishing:
            return loc.string("recording.transcriptBadge.finishing")
        case .recording:
            return loc.string("recording.transcriptBadge.recording")
        case .paused:
            return loc.string("recording.transcriptBadge.paused")
        case .failed:
            return loc.string("recording.transcriptBadge.failed")
        default:
            return loc.string("recording.transcriptBadge.waiting")
        }
    }

    private var transcriptIconName: String {
        switch viewModel.state {
        case .completed:
            return "checkmark.seal.fill"
        case .failed:
            return "exclamationmark.triangle.fill"
        default:
            return "text.quote"
        }
    }

    private var emptyTranscriptText: String {
        switch viewModel.state {
        case .loadingModel:
            return loc.string("recording.empty.loadingModel")
        case .recording:
            return loc.string("recording.empty.recording")
        case .paused:
            return loc.string("recording.empty.paused")
        case .finishing:
            return loc.string("recording.empty.finishing")
        case .completed:
            return loc.string("recording.empty.completed")
        case .failed:
            return viewModel.recoveredAudioURL == nil
                ? loc.string("recording.empty.failedNoAudio")
                : loc.string("recording.empty.failedWithAudio")
        case .cancelled:
            return loc.string("recording.empty.cancelled")
        case .idle:
            return loc.string("recording.empty.idle")
        }
    }

    private var statusDotColor: Color {
        switch viewModel.state {
        case .idle, .completed:
            return TranscriptionTheme.accentDeep
        case .loadingModel, .finishing:
            return TranscriptionTheme.accentMain
        case .recording:
            return TranscriptionTheme.recordingRed
        case .paused:
            return TranscriptionTheme.warning
        case .cancelled:
            return TranscriptionTheme.warning
        case .failed:
            return TranscriptionTheme.recordingRed
        }
    }
}

