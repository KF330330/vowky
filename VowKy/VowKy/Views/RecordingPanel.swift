import SwiftUI
import AppKit
import Combine

// MARK: - RecordingPanel (NSPanel manager)

@MainActor
final class RecordingPanel {
    private var panel: NSPanel?
    private var cancellables = Set<AnyCancellable>()
    /// unowned 打破 AppState.recordingPanel ↔ RecordingPanel.appState 的强引用环。
    /// 两者同为 app 生命周期对象，AppState 必然比本面板长寿。
    private unowned let appState: AppState
    private var toastWorkItem: DispatchWorkItem?
    private var previousState: AppState.State = .idle

    init(appState: AppState) {
        self.appState = appState
        observeState()
    }

    // MARK: - Show / Hide

    func show() {
        if panel == nil {
            createPanel()
        }
        panel?.orderFront(nil)
    }

    func hide() {
        toastWorkItem?.cancel()
        toastWorkItem = nil
        panel?.orderOut(nil)
    }

    // MARK: - Private

    private func createPanel() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 64),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // 锁定 Light Mode 外观（SwiftUI 文字色按 Light 渲染，不跟随系统转暗）
        panel.appearance = NSAppearance(named: .aqua)

        // Position: top-center of main screen
        if let screen = NSScreen.main {
            let screenFrame = screen.visibleFrame
            let x = screenFrame.midX - 120 // panel width 240 / 2
            let y = screenFrame.maxY - 120
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }

        let hostingView = NSHostingView(
            rootView: RecordingPanelContent()
                .environmentObject(appState)
                .environmentObject(LocalizationManager.shared)
        )

        // 胶囊形 + 对角渐变背景（accentMain → accentDeep）
        let bg = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 64))
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 32  // 高度一半，胶囊形
        bg.layer?.masksToBounds = true

        let gradient = CAGradientLayer()
        gradient.frame = bg.bounds
        gradient.colors = [
            NSColor(srgbRed: 0xB8 / 255.0, green: 0xD4 / 255.0, blue: 0x58 / 255.0, alpha: 1.0).cgColor, // accentMain
            NSColor(srgbRed: 0x8A / 255.0, green: 0xAE / 255.0, blue: 0x3A / 255.0, alpha: 1.0).cgColor  // accentDeep
        ]
        gradient.startPoint = CGPoint(x: 0, y: 1) // 左上（macOS y 向上）
        gradient.endPoint   = CGPoint(x: 1, y: 0) // 右下
        bg.layer?.addSublayer(gradient)

        hostingView.frame = bg.bounds
        hostingView.autoresizingMask = [.width, .height]
        bg.addSubview(hostingView)

        panel.contentView = bg
        self.panel = panel
    }

    private func observeState() {
        appState.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newState in
                guard let self else { return }
                let oldState = self.previousState
                self.previousState = newState

                switch newState {
                case .recording, .recognizing:
                    self.toastWorkItem?.cancel()
                    self.toastWorkItem = nil
                    self.show()

                case .idle:
                    // Coming from recognizing with no new result = recognition failed
                    if oldState == .recognizing {
                        // 识别出了字、出字却没成（隔着远程桌面时远端没确认）：浮窗已随识别结果收起，重新亮出来写明原因
                        if self.appState.isShowingOutputFailure { self.show() }
                        self.showToastThenHide()
                    } else if oldState == .recording && self.appState.isShowingMicZeroError {
                        // 麦克风全零：停录后直接回空闲，「即将自动重启 / 请手动重启」提示必须留给用户看见
                        self.showToastThenHide()
                    } else {
                        self.hide()
                    }

                case .loading, .outputting:
                    self.hide()
                }
            }
            .store(in: &cancellables)

        // If lastResult is set, immediately hide (successful recognition)
        appState.$lastResult
            .receive(on: DispatchQueue.main)
            .dropFirst()
            .compactMap { $0 }
            .sink { [weak self] _ in
                self?.hide()
            }
            .store(in: &cancellables)
    }

    private func showToastThenHide() {
        toastWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        toastWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: workItem)
    }
}

// MARK: - SwiftUI Content View

struct RecordingPanelContent: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var loc: LocalizationManager

    var body: some View {
        Group {
            switch appState.state {
            case .recording:
                recordingView
            case .recognizing:
                recognizingView
            default:
                toastView
            }
        }
        .frame(width: 240, height: 64)
    }

    private var recordingView: some View {
        HStack(spacing: 12) {
            ButterflyIcon()
            VStack(alignment: .leading, spacing: 4) {
                Text(loc.string("recordingPanel.listening"))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
                WaveformBars(levelProvider: { appState.audioLevel })
                    .frame(height: 16)
            }
        }
        .padding(.horizontal, 22)
    }

    private var recognizingView: some View {
        HStack(spacing: 12) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)
            Text(loc.string("recordingPanel.recognizing"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 22)
    }

    private var toastView: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.white)
            // 优先显示真实失败原因（如「识别失败，录音已保存」），无具体错误才回退默认文案
            Text(appState.errorMessage ?? loc.string("recordingPanel.noVoice"))
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
        }
        .padding(.horizontal, 22)
    }
}

// MARK: - Pulsing Mic Icon
//
// 不再用于悬浮窗（已替换为 ButterflyIcon），但 OnboardingView 的"试一试"流程仍引用。
// 保留定义以维持向后兼容。

struct PulsingMicIcon: View {
    @State private var isPulsing = false

    var body: some View {
        Image(systemName: "mic.fill")
            .font(.system(size: 24))
            .foregroundColor(.red)
            .scaleEffect(isPulsing ? 1.15 : 1.0)
            .animation(
                .easeInOut(duration: 0.6).repeatForever(autoreverses: true),
                value: isPulsing
            )
            .onAppear { isPulsing = true }
    }
}

// MARK: - Butterfly Icon

struct ButterflyIcon: View {
    var body: some View {
        Image(nsImage: Self.butterflyImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 32, height: 32)
            .foregroundColor(.white)
    }

    private static let butterflyImage: NSImage = {
        let img = NSImage(named: "ButterflyLarge") ?? NSImage()
        img.isTemplate = true
        return img
    }()
}

// MARK: - Waveform Bars
//
// 16 条竖向频谱条，按 audioLevel + 各自相位 sin 振荡。
// 没有真 FFT — 视觉上像 EQ，但每条与音频频段无对应关系，等同 HTML 方案 B 的实现。
// baseline 有微弱呼吸，保证没说话时也能看出"在听"。
//
// level 用 () -> Float 闭包传入：AudioRecorder.audioLevel 不是 @Published，
// 父 view body 不会因它变化重新评估。改用闭包，让 TimelineView 每帧 fire 时
// 从 appState 直接拿最新音量，否则 bar 永远停在 view 首次评估那一刻的 RMS 快照。

struct WaveformBars: View {
    let levelProvider: () -> Float

    private static let barCount: Int = 16
    private static let phases: [Double] = (0..<barCount).map { i in
        Double(i) * 0.83 + sin(Double(i) * 1.7)
    }

    var body: some View {
        // GeometryReader 提到 TimelineView 外面：避免 SwiftUI 把内嵌的 GeometryReader 当稳定布局缓存，
        // 每帧 fire 时仍能拿到 geo.size 并真实重算 bar 高度。
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let level = levelProvider()
                HStack(alignment: .center, spacing: 2) {
                    ForEach(0..<Self.barCount, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(Color.white.opacity(0.92))
                            .frame(
                                width: 4,
                                height: Self.barHeight(
                                    index: i,
                                    time: t,
                                    level: level,
                                    maxHeight: geo.size.height
                                )
                            )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
    }

    private static func barHeight(
        index: Int,
        time: TimeInterval,
        level: Float,
        maxHeight: CGFloat
    ) -> CGFloat {
        let n = Double(barCount)
        let mid = (n - 1) / 2.0
        let centerWeight = 1.0 - abs(Double(index) - mid) / mid * 0.55
        let osc = 0.5 + 0.5 * sin(time * 7.5 + phases[index])
        // RMS 是平方均方根，正常说话只在 0.05~0.25 区间。
        // sqrt × 2.5 大放大；osc 影响降到 0.85~1.0 区间（弱抑制），让 level 主导 bar 高度。
        // 预期：RMS 0.04 → 50%，0.10 → 79%，0.16 → 100%。
        let rawLev = Double(min(max(level, 0), 1))
        let lev = min(1.0, sqrt(rawLev) * 2.5)
        let baselineBreath = 0.06 + 0.03 * (0.5 + 0.5 * sin(time * 1.6 + phases[index] * 0.7))
        let dynamic = lev * centerWeight * (0.85 + 0.15 * osc) * 0.95
        let h = min(1.0, baselineBreath + dynamic)
        return maxHeight * CGFloat(h)
    }
}

// MARK: - Panel Theme Tokens
//
// RecordingTheme 定义在 RecordingTranscriptionView.swift 中且为 private，
// 这里只取 RecordingPanel 用到的几个 token，避免改动跨文件可见性。
// 数值同步自 RecordingTheme（accentBright / accentDeep）。

private enum PanelTheme {
    static let accentBright = Color(    // #D4E87C
        red: 0xD4 / 255.0,
        green: 0xE8 / 255.0,
        blue: 0x7C / 255.0
    )
    static let accentMain = Color(      // #B8D458
        red: 0xB8 / 255.0,
        green: 0xD4 / 255.0,
        blue: 0x58 / 255.0
    )
    static let accentDeep = Color(      // #8AAE3A
        red: 0x8A / 255.0,
        green: 0xAE / 255.0,
        blue: 0x3A / 255.0
    )
    static let accentDarkest = Color(   // #4A5A22
        red: 0x4A / 255.0,
        green: 0x5A / 255.0,
        blue: 0x22 / 255.0
    )
    static let barGradient = LinearGradient(
        colors: [accentBright, accentDeep],
        startPoint: .top,
        endPoint: .bottom
    )
}

// MARK: - AppState audio level accessor

extension AppState {
    /// Read audio level from the injected AudioRecorderProtocol.
    var audioLevel: Float { audioRecorder.audioLevel }
}
