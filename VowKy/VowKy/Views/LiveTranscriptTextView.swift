import AppKit
import SwiftUI

/// 录音窗口的正文：只读、能滚动、能选中复制，录音时自动跟到最新的字。
///
/// 不用 SwiftUI 的 TextEditor：它可编辑，会登记文件拖放、把拖进窗口的图片截走；为此禁用它，滚动也跟着没了，
/// 而且 macOS 27 上禁用后照样登记着拖放。这里直接包一层 NSTextView，从根上不登记拖放，拖放落回窗口的 .onDrop。
struct LiveTranscriptTextView: NSViewRepresentable {
    let text: String
    /// 新字来了要不要跟到底。用户自己往上翻开以后不跟，翻回底部又接着跟。
    let followsTail: Bool

    func makeNSView(context: Context) -> NSScrollView { Self.makeScrollView() }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        Self.update(scrollView, text: text, followsTail: followsTail)
    }

    /// 离底部不超过这么多就算贴着底：实时预览每次会整段替换末尾，高度会抖一两行。
    private static let tailTolerance: CGFloat = 60

    private static let attributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        return [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor(TranscriptionTheme.textPrimary),
            .paragraphStyle: paragraph,
        ]
    }()

    static func makeScrollView() -> NSScrollView {
        let textView = NoDropTextView(frame: .zero)
        _ = textView.layoutManager   // 用 TextKit 1：下面要靠它当场把版排完，才知道底在哪
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true

        let scrollView = TailKeepingScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        return scrollView
    }

    static func update(_ scrollView: NSScrollView, text: String, followsTail: Bool) {
        guard let textView = scrollView.documentView as? NSTextView, let storage = textView.textStorage else { return }
        let old = storage.string as NSString, new = text as NSString
        guard !old.isEqual(to: text) else { return }
        let wasAtTail = isAtTail(scrollView)
        // 只换变了的尾巴：前面的排版、滚动位置和用户选中的字都留着，录几个小时也不用每次整篇重排
        let keep = commonPrefixLength(old, new)
        storage.replaceCharacters(
            in: NSRange(location: keep, length: old.length - keep),
            with: NSAttributedString(string: new.substring(from: keep), attributes: attributes)
        )
        if followsTail, wasAtTail { scrollToTail(scrollView) }
    }

    static func isAtTail(_ scrollView: NSScrollView) -> Bool {
        guard let document = scrollView.documentView else { return true }
        return document.frame.height - scrollView.contentView.bounds.maxY <= tailTolerance
    }

    fileprivate static func scrollToTail(_ scrollView: NSScrollView) {
        guard let textView = scrollView.documentView as? NSTextView, let container = textView.textContainer else { return }
        textView.layoutManager?.ensureLayout(for: container)
        let y = max(0, textView.frame.height - scrollView.contentView.bounds.height)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// 两段字从头起一样的长度（UTF-16），不从一个字符中间切开。
    static func commonPrefixLength(_ a: NSString, _ b: NSString) -> Int {
        let limit = min(a.length, b.length)
        var n = 0
        while n < limit, a.character(at: n) == b.character(at: n) { n += 1 }
        guard n > 0, n < max(a.length, b.length) else { return n }
        // 退到完整字符的边界（表情、带声调的字母由好几个单元拼成）
        for s in [a, b] where n < s.length {
            n = min(n, s.rangeOfComposedCharacterSequence(at: n).location)
        }
        return n
    }

    /// 框变矮（插了图、亮了黄条、窗口拉小）时，原来贴着底的接着贴底；不然会当成用户自己往上翻了，从此不再跟。
    private final class TailKeepingScrollView: NSScrollView {
        override func setFrameSize(_ newSize: NSSize) {
            let wasAtTail = LiveTranscriptTextView.isAtTail(self)
            super.setFrameSize(newSize)
            if wasAtTail { LiveTranscriptTextView.scrollToTail(self) }
        }
    }

    /// 不登记任何拖放类型的文本框。
    private final class NoDropTextView: NSTextView {
        override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }
        override func updateDragTypeRegistration() { unregisterDraggedTypes() }
        override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) {}
    }
}
