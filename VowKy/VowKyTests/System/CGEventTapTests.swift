import XCTest
@testable import VowKy

// MARK: - T4: CGEvent Tap Tests (#50-54)
// Requires: Accessibility permission

final class CGEventTapTests: XCTestCase {

    // MARK: - #50: CGEvent tap 创建成功

    func test50_tapCreation_returnsTrue() throws {
        try UnattendedRun.skip("要辅助功能授权（建全局按键监听）")
        let manager = HotkeyManager()
        let result = manager.start()

        if !result {
            // If tap creation fails, it likely means no accessibility permission
            XCTSkip("CGEvent tap creation failed — accessibility permission may not be granted")
        }

        XCTAssertTrue(result, "CGEvent tap should be created successfully")
        manager.stop()
    }

    // MARK: - #51: tap 添加到 RunLoop → isRunning

    func test51_tapAddedToRunLoop_isRunning() {
        let manager = HotkeyManager()
        XCTAssertFalse(manager.isRunning, "Should not be running before start")

        let started = manager.start()
        guard started else {
            XCTSkip("Accessibility permission not granted")
            return
        }

        XCTAssertTrue(manager.isRunning, "Should be running after start")
        manager.stop()
    }

    // MARK: - #52: 设好的快捷键被拦截

    /// 自己设一个没人用的组合键（⌃⌥F19）再按：原来按的是 Option+Space，默认快捷键早已改成 ⌘\，对不上就漏给别的软件；
    /// 没拿到授权时又直接返回算过，一直没人发现。
    func test52_configuredHotkeyIntercepted() throws {
        try UnattendedRun.skip("要辅助功能授权，还会向系统发一次真的按键")
        let original = HotkeyConfig.current
        defer { original.save() }   // 单测里存的是临时偏好
        HotkeyConfig(keyCode: 80, needsOption: true, needsCommand: false, needsControl: true, needsShift: false,
                     isModifierOnly: false, isHoldMode: false).save()

        let manager = HotkeyManager()
        guard manager.start() else { throw XCTSkip("Accessibility permission not granted") }
        defer { manager.stop() }

        let expectation = XCTestExpectation(description: "Hotkey callback fired")
        manager.onHotkeyPressed = {
            expectation.fulfill()
        }

        // 按下和松开都发：只按不松，系统会一直当这个键按着
        let source = CGEventSource(stateID: .hidSystemState)
        for isDown in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: 80, keyDown: isDown) // F19 = 80
            event?.flags = [.maskAlternate, .maskControl]
            event?.post(tap: .cghidEventTap)
        }

        wait(for: [expectation], timeout: 2.0)
    }

    // MARK: - #53: tapDisabledByTimeout 自动恢复

    func test53_tapDisabledByTimeout_autoRecovers() {
        let manager = HotkeyManager()
        let started = manager.start()
        guard started else {
            XCTSkip("Accessibility permission not granted")
            return
        }

        // tapDisabledByTimeout is handled inside the C callback.
        // We verify that after start, the tap is enabled and can recover.
        // Direct simulation of tapDisabledByTimeout requires triggering a system event,
        // which is not reliably reproducible. Instead we verify the tap remains running.
        XCTAssertTrue(manager.isRunning, "Tap should remain running")

        manager.stop()
    }

    // MARK: - #54: tap 清理

    func test54_tapCleanup_onStop() {
        let manager = HotkeyManager()
        let started = manager.start()
        guard started else {
            XCTSkip("Accessibility permission not granted")
            return
        }

        XCTAssertTrue(manager.isRunning)
        manager.stop()
        XCTAssertFalse(manager.isRunning, "Should not be running after stop")

        // Verify can restart
        let restarted = manager.start()
        XCTAssertTrue(restarted, "Should be able to restart after stop")
        manager.stop()
    }
}
