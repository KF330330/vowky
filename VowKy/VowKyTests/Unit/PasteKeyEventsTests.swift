import XCTest
import AppKit
import CoreGraphics
@testable import VowKy

/// 粘贴出字发的那组合成按键（`TextOutputService.makePasteEvents`）：发完系统里不能留下 ⌘。
/// 12-14 Studio：只发带 ⌘ 标记的 V 两下，系统把左 ⌘ 记成按下、再也等不到松开，没接输入设备的 Mac 一直卡着。
/// 不碰系统事件流：真粘贴函数的事件经 `poster` 收进记录器，剪贴板是测试宿主的专用剪贴板。
final class PasteKeyEventsTests: XCTestCase {

    private let relevant = ModifierReleaseWaiter.relevant

    /// 走真的粘贴函数，返回它实际发出的事件。
    private func events() throws -> [CGEvent] {
        var posted: [CGEvent] = []
        TextOutputService(poster: { posted.append($0) }).insertViaClipboard("粘贴测试", keepInClipboard: true)
        XCTAssertFalse(posted.isEmpty, "粘贴一个事件都没发")
        return posted
    }

    private func keyCode(_ e: CGEvent) -> CGKeyCode { CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode)) }

    /// ⌘ 按下、V 按下、V 松开、⌘ 松开，和人手按 ⌘V 一样有始有终。
    func testSequence_isCommandDown_V_V_CommandUp() throws {
        let e = try events()
        XCTAssertEqual(e.map { keyCode($0) }, [0x37, 0x09, 0x09, 0x37])
        XCTAssertEqual(e.map(\.type), [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    }

    /// 仍是一次 ⌘V：⌘ 按下和 V 的两下都带 ⌘，且只带 ⌘（不混进别的修饰键变成别的快捷键）。
    func testVKey_carriesCommandOnly() throws {
        let e = try events()
        for event in e.prefix(3) {
            XCTAssertEqual(event.flags.intersection(relevant), .maskCommand, "事件 \(keyCode(event)) 的 flags")
        }
    }

    /// 最后一下是 ⌘ 松开，flags 里一个修饰键都不剩。
    func testLastEvent_releasesCommandAndClearsAllModifiers() throws {
        let last = try XCTUnwrap(try events().last)
        XCTAssertEqual(keyCode(last), TextOutputService.commandKeyCode)
        XCTAssertEqual(last.type, .flagsChanged)
        XCTAssertTrue(last.flags.intersection(relevant).isEmpty, "⌘ 松开后还留着 0x\(String(last.flags.rawValue, radix: 16))")
    }

    /// 构造这组事件的函数本身：四下都建得出来（建不出来时返回 nil、整组不发，见 makePasteEvents）。
    func testMakePasteEvents_buildsAllFour() throws {
        let built = try XCTUnwrap(TextOutputService.makePasteEvents(source: CGEventSource(stateID: .hidSystemState)))
        XCTAssertEqual(built.count, 4)
    }

    /// 四下都带着自己的记号，快捷键监听据此放过（否则听写快捷键设成单独一个 ⌘ 的人，每次粘贴都会误触）。
    func testEvents_carryOwnTag_userEventsDoNot() throws {
        XCTAssertTrue(try events().allSatisfy(TextOutputService.isOwnSyntheticEvent))
        let user = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: TextOutputService.commandKeyCode, keyDown: true))
        XCTAssertFalse(TextOutputService.isOwnSyntheticEvent(user))
    }

    /// 按键建不出来：一个事件都不发、剪贴板原样不动，并如实返回没粘贴。
    func testCannotBuildEvents_postsNothing_keepsClipboard_reportsNotPasted() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString("原来的内容", forType: .string)
        var posted = 0
        let service = TextOutputService(poster: { _ in posted += 1 }, pasteEventMaker: { _ in nil })

        XCTAssertFalse(service.insertViaClipboard("听写的字"))
        XCTAssertEqual(posted, 0)
        XCTAssertEqual(pb.string(forType: .string), "原来的内容")
    }

    /// 按系统记账的方式（每个投到 HID 的事件按自身 flags 同步修饰键状态，12-14 实测）把整组过一遍：
    /// 中途 ⌘ 是按着的（粘贴生效），发完一个修饰键都不剩。
    func testReplay_leavesNoModifierPressed() throws {
        var pressed: CGEventFlags = []
        var sawCommandDuringV = false
        for event in try events() {
            pressed = event.flags.intersection(relevant)
            if keyCode(event) == TextOutputService.vKeyCode, pressed.contains(.maskCommand) { sawCommandDuringV = true }
        }
        XCTAssertTrue(sawCommandDuringV, "V 键时 ⌘ 应是按着的")
        XCTAssertTrue(pressed.isEmpty, "发完还留着修饰键 0x\(String(pressed.rawValue, radix: 16))")
    }
}
