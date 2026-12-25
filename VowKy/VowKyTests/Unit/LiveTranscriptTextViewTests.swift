import AppKit
import XCTest
@testable import VowKy

/// 录音窗口的正文框：录音时能滚、跟到最新的字、不抢图片拖放。
@MainActor
final class LiveTranscriptTextViewTests: XCTestCase {

    private func makeView() -> NSScrollView {
        let view = LiveTranscriptTextView.makeScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 120)
        view.layoutSubtreeIfNeeded()
        return view
    }

    private func lines(_ n: Int) -> String { (1...n).map { "第 \($0) 句话，说了一些内容。" }.joined(separator: "\n") }
    private func text(_ view: NSScrollView) -> String { (view.documentView as? NSTextView)?.string ?? "" }
    private func offset(_ view: NSScrollView) -> CGFloat { view.contentView.bounds.minY }

    func testFollowsTailWhileRecording() {
        let view = makeView()
        LiveTranscriptTextView.update(view, text: lines(3), followsTail: true)
        LiveTranscriptTextView.update(view, text: lines(60), followsTail: true)
        XCTAssertGreaterThan(offset(view), 500, "正文远超过框高，应该滚下去了")
        XCTAssertTrue(LiveTranscriptTextView.isAtTail(view))
    }

    func testScrolledUp_staysPut_untilBackAtTail() {
        let view = makeView()
        LiveTranscriptTextView.update(view, text: lines(60), followsTail: true)
        view.contentView.scroll(to: NSPoint(x: 0, y: 100))
        LiveTranscriptTextView.update(view, text: lines(80), followsTail: true)
        XCTAssertEqual(offset(view), 100, accuracy: 1, "用户往上翻着看，新字来了不能把他拽下去")

        view.contentView.scroll(to: NSPoint(x: 0, y: (view.documentView?.frame.height ?? 0) - 120))
        LiveTranscriptTextView.update(view, text: lines(100), followsTail: true)
        XCTAssertTrue(LiveTranscriptTextView.isAtTail(view), "翻回底部又接着跟")
    }

    /// 插了图、亮了黄条，正文框会变矮：原来贴着底的接着跟；用户正往上翻着看的不动他。
    func testBoxGetsShorter_keepsFollowing() {
        let view = makeView()
        LiveTranscriptTextView.update(view, text: lines(60), followsTail: true)
        view.setFrameSize(NSSize(width: 400, height: 48))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(LiveTranscriptTextView.isAtTail(view))
        LiveTranscriptTextView.update(view, text: lines(80), followsTail: true)
        XCTAssertTrue(LiveTranscriptTextView.isAtTail(view), "变矮以后还要接着跟")

        view.contentView.scroll(to: NSPoint(x: 0, y: 100))
        view.setFrameSize(NSSize(width: 400, height: 120))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(offset(view), 100, accuracy: 1)
    }

    func testNotFollowing_whenNotRecording() {
        let view = makeView()
        LiveTranscriptTextView.update(view, text: lines(60), followsTail: false)
        XCTAssertEqual(offset(view), 0, accuracy: 1)
    }

    /// 实时预览每次改的是末尾：前面选中的字不能丢，换出来的必须和新文字一字不差（表情、组合字符不能切坏）。
    func testReplacesOnlyTail_keepsSelection_exactText() throws {
        let view = makeView()
        let textView = try XCTUnwrap(view.documentView as? NSTextView)
        LiveTranscriptTextView.update(view, text: "开头这句已经定了。后面这句还在", followsTail: true)
        textView.setSelectedRange(NSRange(location: 0, length: 4))
        LiveTranscriptTextView.update(view, text: "开头这句已经定了。后面改了说法", followsTail: true)
        XCTAssertEqual(text(view), "开头这句已经定了。后面改了说法")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 4))

        for next in ["一家👨‍👩‍👧去玩", "一家👨‍👩‍👦去玩", "一家👨", "e", "e\u{301}", "", "😀", "😁"] {
            LiveTranscriptTextView.update(view, text: next, followsTail: true)
            XCTAssertEqual(text(view), next)
            XCTAssertEqual(Array(text(view).utf16), Array(next.utf16))
        }
    }

    /// 图片拖到正文上要落回窗口：正文框一种拖放都不登记，改内容、进窗口以后也不登记。
    func testRegistersNoDragTypes() throws {
        let view = makeView()
        let textView = try XCTUnwrap(view.documentView as? NSTextView)
        LiveTranscriptTextView.update(view, text: lines(5), followsTail: true)
        textView.updateDragTypeRegistration()
        XCTAssertEqual(textView.registeredDraggedTypes, [])
        XCTAssertFalse(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
    }
}
