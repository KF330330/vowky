import AppKit
import XCTest
@testable import VowKy

/// 录音窗口委托：文件名框编辑态的 field editor 不注册拖放类型，图片拖放才能穿透到内容区 .onDrop。
/// 全程离屏窗口（绝不 orderFront），不打扰桌面。
@MainActor
final class RecordingWindowDelegateTests: XCTestCase {
    private func makeOffscreenWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private func addTextField(to window: NSWindow, y: CGFloat) -> NSTextField {
        let textField = NSTextField(frame: NSRect(x: 20, y: y, width: 200, height: 24))
        textField.isEditable = true
        window.contentView?.addSubview(textField)
        return textField
    }

    func testFieldEditorRegistersNoDragTypesAndStillAcceptsInput() throws {
        let window = makeOffscreenWindow()
        let delegate = RecordingWindowDelegate()
        window.delegate = delegate
        defer { window.makeFirstResponder(nil) }

        let first = addTextField(to: window, y: 200)
        XCTAssertTrue(window.makeFirstResponder(first))
        let editor = try XCTUnwrap(first.currentEditor() as? RecordingNoDropFieldEditor)
        XCTAssertTrue(editor.registeredDraggedTypes.isEmpty, "\(editor.registeredDraggedTypes)")

        editor.insertText("ab", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(first.stringValue, "ab")

        // 换到第二个文本框再切回来：AppKit 重新挂 field editor 时也不得重新注册
        let second = addTextField(to: window, y: 120)
        XCTAssertTrue(window.makeFirstResponder(second))
        let secondEditor = try XCTUnwrap(second.currentEditor() as? RecordingNoDropFieldEditor)
        XCTAssertTrue(secondEditor.registeredDraggedTypes.isEmpty, "\(secondEditor.registeredDraggedTypes)")

        XCTAssertTrue(window.makeFirstResponder(first))
        let backEditor = try XCTUnwrap(first.currentEditor() as? RecordingNoDropFieldEditor)
        XCTAssertTrue(backEditor.registeredDraggedTypes.isEmpty, "\(backEditor.registeredDraggedTypes)")
    }

    /// 对照：不设委托时系统 field editor 注册了文件拖放类型（这正是要换 field editor 的原因）。
    func testDefaultFieldEditorRegistersFileDragTypes() throws {
        let window = makeOffscreenWindow()
        defer { window.makeFirstResponder(nil) }

        let textField = addTextField(to: window, y: 200)
        XCTAssertTrue(window.makeFirstResponder(textField))
        let editor = try XCTUnwrap(textField.currentEditor() as? NSTextView)
        XCTAssertFalse(editor is RecordingNoDropFieldEditor)
        let types = editor.registeredDraggedTypes
        XCTAssertFalse(types.isEmpty)
        XCTAssertTrue(
            types.contains(NSPasteboard.PasteboardType("NSFilenamesPboardType")) || types.contains(.fileURL),
            "\(types)"
        )
    }
}
