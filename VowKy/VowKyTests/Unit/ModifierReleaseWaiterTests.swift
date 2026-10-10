import XCTest
import CoreGraphics
@testable import VowKy

// MARK: - 插入前等待修饰键松开（字母 a 问题）

final class ModifierReleaseWaiterTests: XCTestCase {

    /// 按脚本依次返回 flags（用完后一直返回最后一个），并记录每次 sleep 的纳秒数。
    private final class FakeKeyboard {
        private var script: [CGEventFlags]
        private(set) var reads = 0
        private(set) var sleeps: [UInt64] = []

        init(_ script: [CGEventFlags]) { self.script = script }

        func read() -> CGEventFlags {
            reads += 1
            return script.count > 1 ? script.removeFirst() : script[0]
        }

        func sleep(_ nanos: UInt64) async { sleeps.append(nanos) }
    }

    private func run(_ kb: FakeKeyboard) async -> ModifierReleaseWaiter.Result {
        await ModifierReleaseWaiter.wait(currentFlags: { kb.read() }, sleep: { await kb.sleep($0) })
    }

    func test01_noModifiers_returnsImmediatelyWithoutSleep() async {
        let kb = FakeKeyboard([[]])
        let result = await run(kb)
        XCTAssertEqual(result, .init(released: true, waitedMs: 0, initialFlags: 0, finalFlags: 0))
        XCTAssertEqual(kb.sleeps.count, 0, "首次轮询无修饰键必须零延迟")
        XCTAssertEqual(kb.reads, 1)
    }

    func test02_commandHeldForThreePolls_releasedAfterThreeSleeps() async {
        let kb = FakeKeyboard([.maskCommand, .maskCommand, .maskCommand, []])
        let result = await run(kb)
        XCTAssertTrue(result.released)
        XCTAssertEqual(kb.sleeps, [10_000_000, 10_000_000, 10_000_000], "每次轮询间隔 10 ms")
        XCTAssertEqual(result.waitedMs, 30)
        XCTAssertEqual(result.initialFlags, CGEventFlags.maskCommand.rawValue)
        XCTAssertEqual(result.finalFlags, 0)
    }

    func test03_commandHeldForever_givesUpAfter50Polls() async {
        let kb = FakeKeyboard([.maskCommand])
        let result = await run(kb)
        XCTAssertFalse(result.released)
        XCTAssertEqual(kb.sleeps.count, 50, "0.5 s / 10 ms = 最多 50 次")
        XCTAssertEqual(result.waitedMs, 500)
        XCTAssertEqual(result.initialFlags, CGEventFlags.maskCommand.rawValue)
        XCTAssertEqual(result.finalFlags, CGEventFlags.maskCommand.rawValue)
    }

    func test04_onlyCapsLockAndFn_treatedAsReleased() async {
        let flags: CGEventFlags = [.maskAlphaShift, .maskSecondaryFn]
        let kb = FakeKeyboard([flags])
        let result = await run(kb)
        XCTAssertTrue(result.released, "CapsLock / fn 不在等待范围")
        XCTAssertEqual(kb.sleeps.count, 0)
        XCTAssertEqual(result.waitedMs, 0)
        XCTAssertEqual(result.initialFlags, flags.rawValue, "日志要如实记录原始 flags")
    }

    func test05_eachRelevantModifier_isWaitedFor() async {
        for modifier in [CGEventFlags.maskCommand, .maskAlternate, .maskControl, .maskShift] {
            let kb = FakeKeyboard([[modifier, .maskAlphaShift], [.maskAlphaShift]])
            let result = await run(kb)
            XCTAssertTrue(result.released, "modifier=0x\(String(modifier.rawValue, radix: 16))")
            XCTAssertEqual(kb.sleeps.count, 1, "modifier=0x\(String(modifier.rawValue, radix: 16))")
        }
    }

    func test06_relevantSet_excludesCapsLockAndFn() {
        XCTAssertEqual(ModifierReleaseWaiter.relevant, [.maskCommand, .maskAlternate, .maskControl, .maskShift])
        XCTAssertFalse(ModifierReleaseWaiter.relevant.contains(.maskAlphaShift))
        XCTAssertFalse(ModifierReleaseWaiter.relevant.contains(.maskSecondaryFn))
    }

    // MARK: - 合成按键不带修饰键

    func test07_makeUnicodeKeyEvents_flagsEmpty() throws {
        let source = CGEventSource(stateID: .hidSystemState)
        let chunk = Array("你好 a".utf16)
        let (down, up) = TextOutputService.makeUnicodeKeyEvents(chunk, source: source)
        let keyDown = try XCTUnwrap(down)
        let keyUp = try XCTUnwrap(up)

        XCTAssertEqual(keyDown.flags.rawValue, 0, "keyDown 不得继承仍按着的修饰键")
        XCTAssertEqual(keyUp.flags.rawValue, 0, "keyUp 不得继承仍按着的修饰键")
        XCTAssertEqual(keyDown.type, .keyDown)
        XCTAssertEqual(keyUp.type, .keyUp)

        var buffer = [UniChar](repeating: 0, count: 32)
        var length = 0
        keyDown.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &length, unicodeString: &buffer)
        XCTAssertEqual(Array(buffer.prefix(length)), chunk, "keyDown 携带完整文本")
    }

    func test08_makeUnicodeKeyEvents_nilSource_flagsEmpty() throws {
        let (down, up) = TextOutputService.makeUnicodeKeyEvents(Array("x".utf16), source: nil)
        XCTAssertEqual(try XCTUnwrap(down).flags.rawValue, 0)
        XCTAssertEqual(try XCTUnwrap(up).flags.rawValue, 0)
    }
}
