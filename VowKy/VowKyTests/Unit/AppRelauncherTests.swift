import XCTest
@testable import VowKy

// MARK: - 重启命令串（只测拼串，绝不调用 relaunch()）

final class AppRelauncherTests: XCTestCase {

    private let bundlePath = "/Users/test/Library/Developer/Xcode/DerivedData/VowKy-x/Build/Products/Debug/VowKy.app"

    func test01_waitsForOldProcessThenOpensNewInstance() {
        let command = AppRelauncher.relaunchShellCommand(pid: 4242, bundlePath: bundlePath)
        XCTAssertTrue(command.hasPrefix("while /bin/kill -0 4242 >/dev/null 2>&1; do sleep 0.1; done; "), command)
        XCTAssertTrue(command.hasSuffix("/usr/bin/open -n \"\(bundlePath)\""), "bundle 路径必须带引号: \(command)")
    }

    func test02_stripsDebugFaultEnvironmentBeforeOpen() {
        let command = AppRelauncher.relaunchShellCommand(pid: 1, bundlePath: bundlePath)
        XCTAssertTrue(
            command.contains("/usr/bin/env -u VOWKY_DEBUG_MIC_FAULT -u VOWKY_DEBUG_WEDGE /usr/bin/open -n \"\(bundlePath)\""),
            command
        )
    }

    func test03_bundlePathWithSpaces_staysQuoted() {
        let spaced = "/Applications/My Apps/VowKy.app"
        let command = AppRelauncher.relaunchShellCommand(pid: 7, bundlePath: spaced)
        XCTAssertTrue(command.hasSuffix("open -n \"/Applications/My Apps/VowKy.app\""), command)
    }
}
