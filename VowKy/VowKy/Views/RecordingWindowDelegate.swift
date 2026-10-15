import AppKit

/// 录音窗口的窗口委托：只做一件事——给窗口里所有文本框提供不注册拖放类型的 field editor，
/// 让落在「保存为」文件名框（编辑态）上的图片拖放穿透到窗口内容区的 .onDrop。
/// 否则 AppKit 让最深层已注册拖放类型的 field editor 截获，把文件路径当文字插进文件名、图片不插入。
@MainActor
final class RecordingWindowDelegate: NSObject, NSWindowDelegate {
    private lazy var fieldEditor: RecordingNoDropFieldEditor = {
        let editor = RecordingNoDropFieldEditor(frame: .zero)
        editor.isFieldEditor = true
        return editor
    }()

    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        fieldEditor
    }
}

/// 不注册任何拖放类型的 field editor。只能覆写 updateDragTypeRegistration：AppKit 每次把 field editor
/// 挂到文本框都会重调它重新注册（覆写 registerForDraggedTypes 挡不住，实测仍注册 19 种）。
/// 副作用 = 往文件名框里拖文本不再支持，可接受。
final class RecordingNoDropFieldEditor: NSTextView {
    override func updateDragTypeRegistration() {
        unregisterDraggedTypes()
    }
}
