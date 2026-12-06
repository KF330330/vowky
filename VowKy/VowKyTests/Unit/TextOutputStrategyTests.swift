import XCTest
@testable import VowKy

/// TextOutputService 按前台程序选出字方式；RemoteInsert 的设置解析、ssh 参数和远端脚本。
/// 不碰系统剪贴板和事件流，不连网；远端脚本只在本机用测试专用的通知名跑。
final class TextOutputStrategyTests: XCTestCase {

    // MARK: - 选出字方式

    func testScreenSharing_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.ScreenSharing", isElectron: false), .remote)
    }

    func testRemoteViewer_winsOverElectronFlag() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.ScreenSharing", isElectron: true), .remote)
    }

    func testElectron_usesClipboardPaste() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.muxvo.app", isElectron: true), .clipboardPaste)
    }

    func testNativeApp_usesTyping() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.TextEdit", isElectron: false), .typing)
    }

    func testUnknownFrontApp_usesTyping() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: nil, isElectron: false), .typing)
    }

    // MARK: - 设置

    private func suite() -> UserDefaults {
        let name = "TextOutputStrategyTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    func testHosts_emptyByDefault() {
        XCTAssertEqual(RemoteInsert.configuredHosts(suite()), [])
    }

    func testHosts_commaSeparatedTrimmed() {
        let d = suite()
        d.set(" studio, studio-ts ,, ", forKey: RemoteInsert.hostsKey)
        XCTAssertEqual(RemoteInsert.configuredHosts(d), ["studio", "studio-ts"])
    }

    func testReceive_offByDefault() {
        XCTAssertFalse(RemoteInsert.isReceiveEnabled(suite()))
    }

    // MARK: - ssh 参数

    func testSSHArguments_batchModeAndHostAfterDoubleDash() {
        let args = RemoteInsert.sshArguments(host: "studio")
        XCTAssertTrue(args.contains("BatchMode=yes"))
        let dash = args.firstIndex(of: "--")
        XCTAssertNotNil(dash)
        XCTAssertEqual(args[dash! + 1], "studio")
    }

    /// 远端命令整段单引号包住；脚本里不能有单引号，否则远端 shell 会拆开。
    func testSSHArguments_remoteCommandSingleQuotedWithoutInnerQuote() {
        let cmd = RemoteInsert.sshArguments(host: "studio").last!
        XCTAssertTrue(cmd.hasPrefix("/usr/bin/osascript -l JavaScript -e '"))
        XCTAssertTrue(cmd.hasSuffix("'"))
        XCTAssertFalse(RemoteInsert.remoteScript().contains("'"))
        XCTAssertTrue(RemoteInsert.remoteScript().contains(RemoteInsert.notificationName.rawValue))
    }

    // MARK: - 远端脚本（本机跑，测试专用通知名）

    /// 字从标准输入进、经分布式通知原样出来：中文、引号、$、反引号、换行都不变。
    func testRemoteScript_deliversStdinTextVerbatim() throws {
        let name = "com.vowky.test.remoteInsert.\(UUID().uuidString)"
        let text = "测试：引号' \" $HOME `x`\n第二行 🎤"
        let got = expectation(description: "notification")
        var received: String?
        let token = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(name), object: nil, queue: .main
        ) { note in
            received = note.userInfo?["text"] as? String
            got.fulfill()
        }
        defer { DistributedNotificationCenter.default().removeObserver(token) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", "JavaScript", "-e", RemoteInsert.remoteScript(notification: name)]
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        input.fileHandleForWriting.write(Data(text.utf8))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)

        wait(for: [got], timeout: 5)
        XCTAssertEqual(received, text)
    }
}
