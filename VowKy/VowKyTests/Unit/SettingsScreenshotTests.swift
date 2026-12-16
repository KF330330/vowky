import XCTest
import AppKit
import SwiftUI
@testable import VowKy

/// 设置页截图钩子：整页渲染成一张 PNG 供目检。默认跳过，用 tools/ui-shots.sh 出图。
@MainActor
final class SettingsScreenshotTests: XCTestCase {

    func testCaptureSettings() throws {
        guard let dir = ProcessInfo.processInfo.environment["VOWKY_SCREENSHOT_DIR"], !dir.isEmpty else {
            throw XCTSkip("未设置 VOWKY_SCREENSHOT_DIR,跳过截图(仅供 UI 目检使用)")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let window = NSWindow(contentViewController: NSHostingController(
            rootView: SettingsView().environmentObject(LocalizationManager.shared)
        ))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        let view = try XCTUnwrap(window.contentView)
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("settings.png"))
    }
}
