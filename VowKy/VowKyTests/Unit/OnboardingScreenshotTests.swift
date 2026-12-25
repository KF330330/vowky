import AppKit
import SwiftUI
import XCTest
@testable import VowKy

/// 引导里「授权」那一步：macOS 27.3 的步骤多，中英文都要装得下，底下的按钮不能被挤出去。
/// 设了 VOWKY_SCREENSHOT_DIR（tools/ui-shots.sh）时顺便拍下来。
@MainActor
final class OnboardingScreenshotTests: XCTestCase {

    private func makeViewModel(override: Bool, limited: Bool) -> OnboardingViewModel {
        let viewModel = OnboardingViewModel()
        viewModel.usesOverridePane = override
        viewModel.isLimitedToChosenApps = limited
        viewModel.currentStep = .permissions
        return viewModel
    }

    func testPermissionStep_fitsWindow() throws {
        try XCTSkipIf(LocalizationManager.string("onboarding.permission.title", language: .en) == "onboarding.permission.title",
                      "不起 App 时读不到界面文案")
        let original = LanguagePreferenceStore.load()
        defer { LanguagePreferenceStore.save(original) }
        for language in [AppLanguage.zhHans, .en] {
            LanguagePreferenceStore.save(language)
            let loc = LocalizationManager()
            for (name, override, limited) in [("old", false, false), ("override", true, false), ("limited", true, true)] {
                let viewModel = makeViewModel(override: override, limited: limited)
                let step = NSHostingView(rootView: PermissionsStepView(viewModel: viewModel).environmentObject(loc)
                    .frame(width: viewModel.windowSize.width - 64))
                // 上下各 32 的边距，加底下那条按钮栏（约 57）
                XCTAssertLessThanOrEqual(step.fittingSize.height, viewModel.windowSize.height - 64 - 57, "\(language.rawValue) \(name)")
                try capture(viewModel, loc: loc, name: "onboarding_permission_\(name)_\(language.rawValue).png")
            }
        }
    }

    private func capture(_ viewModel: OnboardingViewModel, loc: LocalizationManager, name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["VOWKY_SCREENSHOT_DIR"], !dir.isEmpty else { return }
        let limited = viewModel.isLimitedToChosenApps
        let window = NSWindow(contentViewController: NSHostingController(rootView: OnboardingView(viewModel: viewModel).environmentObject(loc)))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        viewModel.stopPermissionPolling()
        viewModel.isAccessibilityGranted = false
        viewModel.isLimitedToChosenApps = limited
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let view = try XCTUnwrap(window.contentView)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
}
