// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class PermissionNamingTests: XCTestCase {
    func testEarlierSystemsUseAccessibilityWithoutFootnoteOrMarker() {
        for version in [10, 11, 12, 13, 14, 15, 26] {
            let naming = AccessibilityPermission.Naming(macOSMajorVersion: version)
            XCTAssertEqual(naming.settingsPaneKey, "Accessibility")
            XCTAssertNil(naming.formerNameKey)
            XCTAssertNil(naming.systemWideChoiceKey)
        }
    }

    func testRenamedPaneIncludesFormerSystemNameStartingWithMacOS27() {
        for minor in [0, 1, 2] {
            let naming = AccessibilityPermission.Naming(macOSMajorVersion: 27, macOSMinorVersion: minor)
            XCTAssertEqual(naming.settingsPaneKey, "Device Control and Data Access")
            XCTAssertEqual(naming.formerNameKey, "Accessibility")
            XCTAssertNil(naming.systemWideChoiceKey)
            XCTAssertNil(naming.systemWideSwitchKey)
        }
    }

    func testProtectionOverridePaneAsksForSystemWideAccessStartingWithMacOS27_3() {
        for (major, minor) in [(27, 3), (27, 4), (28, 0)] {
            let naming = AccessibilityPermission.Naming(macOSMajorVersion: major, macOSMinorVersion: minor)
            XCTAssertEqual(naming.settingsPaneKey, "System & App Protection Override")
            XCTAssertEqual(naming.formerNameKey, "Accessibility")
            XCTAssertEqual(naming.systemWideChoiceKey, "Override System Protections")
            XCTAssertEqual(naming.systemWideSwitchKey, "Control Your Entire Mac and All Apps")
        }
    }

    func testSystemNamesFollowTheSystemLanguage() {
        let name = AccessibilityPermission.Naming.localizedSystemName(
            "Override System Protections",
            preferredLanguages: ["de-DE"]
        )
        XCTAssertEqual(name, "Schutzfunktionen des Systems umgehen")
    }
}
