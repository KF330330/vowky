import XCTest
import CoreGraphics
@testable import VowKy

/// 粘贴出字发的那组合成按键（`TextOutputService.makePasteEvents`）：发完系统里不能留下 ⌘。
/// 12-14 Studio：只发带 ⌘ 标记的 V 两下，系统把左 ⌘ 记成按下、再也等不到松开，没接输入设备的 Mac 一直卡着。
/// 只构造事件、不投递，不碰系统事件流。
final class PasteKeyEventsTests: XCTestCase {

    private let relevant = ModifierReleaseWaiter.relevant

    private func events() throws -> [CGEvent] {
        let built = TextOutputService.makePasteEvents(source: CGEventSource(stateID: .hidSystemState))
        XCTAssertFalse(built.contains { $0 == nil }, "每个事件都要建得出来")
        return built.compactMap { $0 }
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
