import XCTest
import AppKit
import SwiftUI
@testable import VowKy

/// 设置页截图钩子：开头一屏和「通用」那一屏各一张 PNG 供目检。默认跳过，用 tools/ui-shots.sh 出图。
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
        try capture(view, to: dir, name: "settings.png")

        // 页面比窗口高：滚到「通用」那一段再拍一张
        let scroll = try XCTUnwrap(Self.firstScrollView(in: view))
        let clip = scroll.contentView
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(560, maxY)))
        scroll.reflectScrolledClipView(clip)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        try capture(view, to: dir, name: "settings_general.png")
    }

    private func capture(_ view: NSView, to dir: String, name: String) throws {
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { firstScrollView(in: $0) }.first
    }
}
