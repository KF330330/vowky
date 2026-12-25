import XCTest
@testable import VowKy

/// macOS 27.3 起可以只给部分 App：老查法照样说「有授权」，快捷键却收不到按键，要分得出来。
final class AccessibilityPermissionTests: XCTestCase {

    func testOldSystem_followsPlainCheck() {
        XCTAssertEqual(AccessibilityPermission.status(trusted: true, trustedForAllApps: nil), .granted)
        XCTAssertEqual(AccessibilityPermission.status(trusted: false, trustedForAllApps: nil), .notGranted)
    }

    func testChosenAppsOnly_isNotTreatedAsGranted() {
        XCTAssertEqual(AccessibilityPermission.status(trusted: true, trustedForAllApps: false), .chosenAppsOnly)
        XCTAssertEqual(AccessibilityPermission.status(trusted: true, trustedForAllApps: true), .granted)
        XCTAssertEqual(AccessibilityPermission.status(trusted: false, trustedForAllApps: false), .notGranted)
    }
}
