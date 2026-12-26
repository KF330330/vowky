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
            for (name, override, limited, aside) in [("old", false, false, false), ("override", true, false, false), ("limited", true, true, false),
                                                     ("aside", true, false, true), ("aside_limited", true, true, true)] {
                let viewModel = makeViewModel(override: override, limited: limited)
                viewModel.isStandingAside = aside
                let margins: CGFloat = aside ? 40 : 64
                let step = NSHostingView(rootView: PermissionsStepView(viewModel: viewModel).environmentObject(loc)
                    .frame(width: viewModel.windowSize.width - margins))
                // 上下边距，加底下那条按钮栏（约 57）
                XCTAssertLessThanOrEqual(step.fittingSize.height, viewModel.windowSize.height - margins - 57, "\(language.rawValue) \(name)")
                try capture(viewModel, loc: loc, name: "onboarding_permission_\(name)_\(language.rawValue).png")
            }
        }
    }

    func testAsideWindow_staysOnScreen() {
        let visible = NSRect(x: 0, y: 80, width: 1_440, height: 790)
        let height: CGFloat = 668
        for top in [visible.maxY, 700, visible.minY + 10 + 548, visible.maxY + 40] {   // 贴顶、居中、拖到底边、越过顶边
            let origin = OnboardingWindowController.asideOrigin(height: height, top: top, visible: visible)
            XCTAssertTrue(visible.contains(NSRect(origin: origin, size: NSSize(width: 320, height: height))), "\(top) → \(origin)")
        }
        XCTAssertEqual(OnboardingWindowController.asideOrigin(height: height, top: 800, visible: visible).y, 800 - height)   // 放得下就不挪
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
