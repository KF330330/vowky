import XCTest
@testable import VowKy

/// TextOutputService 按前台程序选出字方式；RemoteInsert 的设置解析、ssh 参数和远端脚本。
/// 不碰系统剪贴板和事件流，不连网；远端脚本只在本机用测试专用的通知名跑。
final class TextOutputStrategyTests: XCTestCase {

    // MARK: - 选出字方式

    func testScreenSharing_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.ScreenSharing", isElectron: false, remoteEnabled: true), .remote)
    }

    func testRemoteViewer_winsOverElectronFlag() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.ScreenSharing", isElectron: true, remoteEnabled: true), .remote)
    }

    func testElectron_usesClipboardPaste() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.muxvo.app", isElectron: true, remoteEnabled: true), .clipboardPaste)
    }

    func testNativeApp_usesTyping() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.TextEdit", isElectron: false, remoteEnabled: true), .typing)
    }

    func testUnknownFrontApp_usesTyping() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: nil, isElectron: false, remoteEnabled: true), .typing)
    }

    // MARK: - 没设置远端主机：整套远程出字不启用

    /// 没设置远端主机的电脑：查看器在前台也照旧本机出字（原生 App 合成按键、Electron 剪贴板粘贴），和没有这套功能时一样。
    func testRemoteDisabled_viewersOutputLocallyAsBefore() {
        let canvas = probe("AXWindow", size: window)
        for viewer in ["com.apple.ScreenSharing", uu, rustdesk] {
            XCTAssertEqual(TextOutputService.strategy(bundleId: viewer, isElectron: false, remoteEnabled: false), .typing, viewer)
            XCTAssertEqual(TextOutputService.strategy(bundleId: viewer, isElectron: false, remoteEnabled: false, focus: canvas), .typing, viewer)
            XCTAssertEqual(TextOutputService.strategy(bundleId: viewer, isElectron: true, remoteEnabled: false), .clipboardPaste, viewer)
        }
    }

    func testRemoteDisabled_otherAppsUnchanged() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.TextEdit", isElectron: false, remoteEnabled: false), .typing)
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.muxvo.app", isElectron: true, remoteEnabled: false), .clipboardPaste)
        XCTAssertEqual(TextOutputService.strategy(bundleId: nil, isElectron: false, remoteEnabled: false), .typing)
    }

    // MARK: - UU 远程：只有远控画面算远程

    private let uu = "com.netease.uuremote"
    private let window = CGSize(width: 1512, height: 1010)

    private func probe(_ role: String?, subrole: String? = nil, size: CGSize? = nil, axError: Int32? = nil) -> RemoteInsert.FocusProbe {
        RemoteInsert.FocusProbe(role: role, subrole: subrole, identifier: nil, size: size,
                                windowRole: "AXWindow", windowSubrole: "AXStandardWindow",
                                windowIdentifier: nil, windowSize: window, axError: axError)
    }

    func testUU_remoteCanvas_goesRemote() {
        let canvas = probe("AXGroup", size: CGSize(width: 1512, height: 982))
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: canvas), .remote)
    }

    func testUU_ownTabOrButton_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe("AXButton", size: CGSize(width: 90, height: 24))), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe("AXWindow", size: window)), .remote)
    }

    /// 远控视图为接输入法把自己报成文本区、但铺满窗口：仍是远控画面。
    func testUU_textAreaFillingWindow_goesRemote() {
        let canvas = probe("AXTextArea", size: CGSize(width: 1512, height: 982))
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: canvas), .remote)
    }

    func testUU_ownSearchField_typesLocally() {
        let search = probe("AXTextField", subrole: "AXSearchField", size: CGSize(width: 240, height: 28))
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: search), .typing)
    }

    func testUU_ownPasswordField_typesLocally() {
        let secure = probe("AXTextField", subrole: "AXSecureTextField", size: CGSize(width: 280, height: 32))
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: secure), .typing)
    }

    /// 尺寸读不到时只按角色：本机输入框照旧本机出字。
    func testUU_textFieldWithoutSize_typesLocally() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe("AXTextField")), .typing)
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe("AXComboBox")), .typing)
    }

    func testUU_ownTextField_respectsElectronFlag() {
        let field = probe("AXTextField", size: CGSize(width: 240, height: 28))
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: true, remoteEnabled: true, focus: field), .clipboardPaste)
    }

    /// 读不到焦点（没权限、对方没回应、没传探测结果）一律按远控画面。
    func testUU_focusUnreadable_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: nil), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe("AXTextField", axError: -25204)), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: uu, isElectron: false, remoteEnabled: true, focus: probe(nil)), .remote)
    }

    /// 苹果屏幕共享不看焦点，照旧整个走远端。
    func testScreenSharing_ignoresFocus() {
        let field = probe("AXTextField", subrole: "AXSearchField", size: CGSize(width: 240, height: 28))
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.ScreenSharing", isElectron: false, remoteEnabled: true, focus: field), .remote)
    }

    /// 别的程序不看焦点，焦点探测结果不改变它们的出字方式。
    func testOtherApps_ignoreFocus() {
        let canvas = probe("AXGroup", size: window)
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.apple.TextEdit", isElectron: false, remoteEnabled: true, focus: canvas), .typing)
        XCTAssertEqual(TextOutputService.strategy(bundleId: "com.muxvo.app", isElectron: true, remoteEnabled: true, focus: canvas), .clipboardPaste)
    }

    func testIsViewer() {
        XCTAssertTrue(RemoteInsert.isViewer("com.apple.ScreenSharing"))
        XCTAssertTrue(RemoteInsert.isViewer(uu))
        XCTAssertTrue(RemoteInsert.isViewer(rustdesk))
        XCTAssertFalse(RemoteInsert.isViewer("com.apple.TextEdit"))
        XCTAssertFalse(RemoteInsert.isViewer(nil))
    }

    // MARK: - RustDesk：和 UU 同一套判法

    private let rustdesk = "com.carriez.rustdesk"

    /// 远控画面（焦点报成窗口、普通视图，或铺满窗口的文本区）走远端。
    func testRustDesk_remoteCanvas_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXWindow", size: window)), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXGroup", size: CGSize(width: 1512, height: 982))), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXTextArea", size: CGSize(width: 1512, height: 982))), .remote)
    }

    /// 它自己的输入框（主窗口里填对方编号的框、聊天框）照旧本机出字。
    func testRustDesk_ownTextField_typesLocally() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXTextField", size: CGSize(width: 260, height: 36))), .typing)
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXTextArea", size: CGSize(width: 300, height: 80))), .typing)
    }

    func testRustDesk_focusUnreadable_goesRemote() {
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true), .remote)
        XCTAssertEqual(TextOutputService.strategy(bundleId: rustdesk, isElectron: false, remoteEnabled: true, focus: probe("AXTextField", axError: -25204)), .remote)
    }

    func testGateLog_rustDeskRecordsStructureAndDecision() {
        XCTAssertEqual(RemoteInsert.gateLogLine(bundleId: rustdesk, focus: probe("AXWindow", size: window), strategy: "remote"),
                       "[TextOutput] viewerGate: app=com.carriez.rustdesk rule=focus role=AXWindow subrole=- id=- size=1512x1010 win=AXWindow/AXStandardWindow winId=- winSize=1512x1010 axErr=- remoteView=true -> remote")
        XCTAssertEqual(RemoteInsert.gateLogLine(bundleId: rustdesk, focus: nil, strategy: "remote"),
                       "[TextOutput] viewerGate: app=com.carriez.rustdesk rule=focus focus=none -> remote")
    }

    // MARK: - 判定留证据的日志行

    func testGateLog_uuRecordsStructureAndDecision() {
        let p = RemoteInsert.FocusProbe(role: "AXTextField", subrole: "AXSearchField", identifier: "searchBox",
                                        size: CGSize(width: 240, height: 28), windowRole: "AXWindow",
                                        windowSubrole: "AXStandardWindow", windowIdentifier: nil,
                                        windowSize: window, axError: nil)
        let line = RemoteInsert.gateLogLine(bundleId: uu, focus: p, strategy: "typing")
        XCTAssertEqual(line, "[TextOutput] viewerGate: app=com.netease.uuremote rule=focus role=AXTextField subrole=AXSearchField id=searchBox size=240x28 win=AXWindow/AXStandardWindow winId=- winSize=1512x1010 axErr=- remoteView=false -> typing")
    }

    func testGateLog_uuUnreadableAndScreenSharing() {
        XCTAssertEqual(RemoteInsert.gateLogLine(bundleId: uu, focus: nil, strategy: "remote"),
                       "[TextOutput] viewerGate: app=com.netease.uuremote rule=focus focus=none -> remote")
        XCTAssertTrue(RemoteInsert.gateLogLine(bundleId: uu, focus: probe(nil, axError: -25204), strategy: "remote")
            .contains("axErr=-25204 remoteView=true -> remote"))
        XCTAssertEqual(RemoteInsert.gateLogLine(bundleId: "com.apple.ScreenSharing", focus: nil, strategy: "remote"),
                       "[TextOutput] viewerGate: app=com.apple.ScreenSharing rule=bundle -> remote")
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
        XCTAssertFalse(RemoteInsert.isReceiveEnabled(systemValue: { _ in nil }))
    }

    func testReceive_onOnlyWhenSystemPreferenceSaysSo() {
        XCTAssertTrue(RemoteInsert.isReceiveEnabled(systemValue: { $0 == RemoteInsert.receiveKey ? true : nil }))
        XCTAssertFalse(RemoteInsert.isReceiveEnabled(systemValue: { _ in "yes" }), "只认真正的布尔值")
    }

    // MARK: - ssh 参数（远端脚本和回执约定见 RemoteInsertAckTests）

    func testSSHArguments_batchModeAndHostAfterDoubleDash() {
        let args = RemoteInsert.sshArguments(host: "studio", script: "x")
        XCTAssertTrue(args.contains("BatchMode=yes"))
        let dash = args.firstIndex(of: "--")
        XCTAssertNotNil(dash)
        XCTAssertEqual(args[dash! + 1], "studio")
    }

    /// 远端命令整段单引号包住；生产脚本里没有单引号，万一有也转成 '\'' 不让远端 shell 拆开。
    func testSSHArguments_remoteCommandSingleQuoted() {
        let script = RemoteInsert.remoteScript(id: "abc", budget: 7.6, relaunchBudget: 4.6)
        let cmd = RemoteInsert.sshArguments(host: "studio", script: script).last!
        XCTAssertTrue(cmd.hasPrefix("/usr/bin/osascript -l JavaScript -e '"))
        XCTAssertTrue(cmd.hasSuffix("'"))
        XCTAssertFalse(script.contains("'"))
        XCTAssertEqual(RemoteInsert.sshArguments(host: "h", script: "a'b").last!,
                       #"/usr/bin/osascript -l JavaScript -e 'a'\''b'"#)
    }
}
