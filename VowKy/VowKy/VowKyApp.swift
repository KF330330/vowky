import SwiftUI
import Sparkle

@main
struct VowKyApp: App {
    // 必须是第一个属性：单测宿主里先把 UserDefaults.standard 换成临时 suite，再初始化后面任何会读写偏好的东西
    private let testHostSandbox: Void = TestHostSandbox.installIfNeeded()
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    static let automaticUpdateChecksDefaultsKey = "automaticUpdateChecksEnabled"

    private let updateCoordinator = UpdateReminderCoordinator()
    private let updater: SPUUpdater
    private let userDriver: VowKyUpdaterUserDriver

    // ONNX 推理已移出主进程:语音识别通过共享的 HelperTransport 转发给常驻 helper(vowky-speechd)。
    // 标点由 SenseVoice(use_itn)在识别时直接产出,不再有独立标点模型。
    // 主进程不再链接 onnxruntime,活签名保持有效,Sparkle 自更新得以通过 Sequoia/Tahoe 校验。
    @StateObject private var appState = AppState(
        speechRecognizer: RemoteSpeechRecognizer(transport: .shared),
        audioRecorder: AudioRecorder(helperBackendFactory: AudioRecorder.liveHelperBackendFactory),
        permissionChecker: RealPermissionChecker(),
        backupService: AudioBackupService(),
        // 听写极速入口（快速模式 opt-in 且 macOS 26+ 才生效，默认标准速度恒本地；lazy sticky，
        // 检测只影响下一句；失败自动回落 SenseVoice）。固定 locale 注入缝仅测试使用，生产不再注入。
        analyzerAutoDictationProvider: AppState.liveAnalyzerAutoDictationProvider()
    )

    init() {
        // 让 Sparkle 与系统标准 UI 跟随 App 内语言：在 Sparkle 初始化前用持久化偏好覆盖进程的 AppleLanguages。
        // 默认偏好为中文（LanguagePreferenceStore 读不到 → .zhHans），所以默认整个进程（含 Sparkle 下载/安装/出错弹窗、
        // 系统标准对话框）都是中文。我们自绘 UI 仍由 LocalizationManager 实时切换，与此正交、不冲突。
        UserDefaults.standard.set([LanguagePreferenceStore.load().rawValue], forKey: "AppleLanguages")

        let coordinator = updateCoordinator

        // 自定义 user driver:「发现新版本」弹窗与下载/解压/安装进度均为 VowKy 自绘
        // (同一窗口变身,可最小化);检查中/无更新/错误/权限仍走 Sparkle 标准 UI。
        let driver = VowKyUpdaterUserDriver(hostBundle: .main, delegate: nil)
        let updater = SPUUpdater(
            hostBundle: .main,
            applicationBundle: .main,
            userDriver: driver,
            delegate: coordinator
        )
        driver.presentUpdate = { appcastItem, reply in
            // Sparkle 在主线程回调 user driver
            MainActor.assumeIsolated {
                let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
                UpdateAvailableWindowController.shared.present(
                    appcastItem: appcastItem,
                    currentVersion: current,
                    updater: updater,
                    reply: reply
                )
            }
        }
        driver.progressSink = { event in
            MainActor.assumeIsolated {
                UpdateAvailableWindowController.shared.handleProgressEvent(event)
            }
        }

        // 默认开启自动检查；用户在 Settings 关闭后从 UserDefaults 读取
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.automaticUpdateChecksDefaultsKey) == nil {
            defaults.set(true, forKey: Self.automaticUpdateChecksDefaultsKey)
        }
        updater.automaticallyChecksForUpdates = defaults.bool(forKey: Self.automaticUpdateChecksDefaultsKey)
        updater.updateCheckInterval = 86400 // 每天检查一次

        do {
            try updater.start()
            UpdateLogger.logSessionStart(
                autoCheck: updater.automaticallyChecksForUpdates,
                autoDownload: updater.automaticallyDownloadsUpdates,
                interval: updater.updateCheckInterval,
                lastCheck: updater.lastUpdateCheckDate
            )
        } catch {
            CrashLogger.log("[Update] startUpdater failed: \(error.localizedDescription)")
            UpdateLogger.log("❌ updater.start() 失败: \(error.localizedDescription)")
        }

        self.userDriver = driver
        self.updater = updater
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                appState: appState,
                updater: updater,
                updateCoordinator: updateCoordinator
            )
            .environmentObject(LocalizationManager.shared)
        } label: {
            Image(nsImage: Self.butterflyTemplateImage)
                .opacity(menuBarIconActive ? 1.0 : 0.85)
                .task {
                    let needsOnboarding = !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
                    if appState.hotkeyManager == nil {
                        // 新手引导期间跳过热键创建，避免弹出系统辅助功能对话框
                        appState.setup(skipHotkey: needsOnboarding)
                    }
                    if needsOnboarding {
                        checkOnboarding()
                    } else {
                        // 仅在已完成 onboarding 的用户上触发新版功能弹窗，避免新用户被两个窗口同时打扰
                        WhatsNewWindowController.presentIfNeeded()
                    }
                    AnalyticsService.shared.trackInstall()
                    AnalyticsService.shared.trackDAU()
                }
        }
        .menuBarExtraStyle(.window)
    }

    private func checkOnboarding() {
        let hasCompleted = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        guard !hasCompleted else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            OnboardingWindowController.shared.showWindow(appState: appState)
        }
    }

    private static let butterflyTemplateImage: NSImage = {
        let img = NSImage(named: "ButterflyTemplate") ?? NSImage()
        img.isTemplate = true
        img.size = NSSize(width: 22, height: 22)
        return img
    }()

    private var menuBarIconActive: Bool {
        if appState.isRecordingTranscriptionInProgress {
            return true
        }
        switch appState.state {
        case .recording:
            return true
        default:
            return false
        }
    }
}

// MARK: - Real PermissionChecker

struct RealPermissionChecker: PermissionCheckerProtocol {
    func isAccessibilityGranted() -> Bool {
        AXIsProcessTrusted()
    }

    func isLimitedToChosenApps() -> Bool {
        AccessibilityPermission.status == .chosenAppsOnly
    }
}
