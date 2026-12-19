// MIT License
// Copyright (c) 2021-2026 LinearMouse

import IOKit.hidsystem
@testable import LinearMouse
import XCTest

final class PermissionAuthorizationProgressTests: XCTestCase {
    private func snapshot(ax: Bool, hid: IOHIDAccessType = kIOHIDAccessTypeDenied) -> AccessibilityPermission.Snapshot {
        .init(accessibility: ax, postEvent: false, hidPostEvent: hid)
    }

    func testNewAXGrantRestartsOnceEvenWhileEventAccessStillReportsDenied() {
        var progress = AccessibilityPermission.AuthorizationProgress(accessibilityInitiallyTrusted: false)
        XCTAssertFalse(progress.shouldRestart(after: snapshot(ax: false), isDragging: false))
        XCTAssertTrue(progress.shouldRestart(after: snapshot(ax: true), isDragging: false))
        XCTAssertFalse(progress.shouldRestart(after: snapshot(ax: true), isDragging: false))
        // The onboarding exception must not weaken runtime permission validation.
        XCTAssertFalse(snapshot(ax: true).enabled)
    }

    func testWaitsForDragToEndWithoutLosingGrantTransition() {
        var progress = AccessibilityPermission.AuthorizationProgress(accessibilityInitiallyTrusted: false)
        XCTAssertFalse(progress.shouldRestart(after: snapshot(ax: true), isDragging: true))
        XCTAssertTrue(progress.shouldRestart(after: snapshot(ax: true), isDragging: false))
    }

    func testExistingAXGrantDoesNotCauseRestartLoopWithDeniedEventAccess() {
        var progress = AccessibilityPermission.AuthorizationProgress(accessibilityInitiallyTrusted: true)
        for _ in 0 ..< 5 {
            XCTAssertFalse(progress.shouldRestart(after: snapshot(ax: true), isDragging: false))
        }
        XCTAssertTrue(progress.shouldRestart(
            after: snapshot(ax: true, hid: kIOHIDAccessTypeGranted),
            isDragging: false
        ))
    }

    func testReauthorizationAfterObservedRevocationCanContinue() {
        var progress = AccessibilityPermission.AuthorizationProgress(accessibilityInitiallyTrusted: true)
        XCTAssertFalse(progress.shouldRestart(after: snapshot(ax: false), isDragging: false))
        XCTAssertTrue(progress.shouldRestart(after: snapshot(ax: true), isDragging: false))
    }

    func testReopeningSettingsAfterOverridePreservesTheOriginalGrantTransition() {
        var session = AccessibilityPermissionWindow.AuthorizationSession()
        session.begin(accessibilityTrusted: false)
        session.endGuide(keepPolling: true)
        XCTAssertFalse(session.followingSettings)
        XCTAssertTrue(session.isPolling)
        session.begin(accessibilityTrusted: true)
        let stale = snapshot(ax: true, hid: kIOHIDAccessTypeUnknown)
        XCTAssertTrue(session.shouldRestart(after: stale, isDragging: false))
        XCTAssertFalse(session.shouldRestart(after: stale, isDragging: false))
    }

    func testAuthorizationCanFinishWhileSettingsIsHiddenButNotAfterCancellation() {
        var session = AccessibilityPermissionWindow.AuthorizationSession()
        session.begin(accessibilityTrusted: false)
        session.endGuide(keepPolling: true)
        XCTAssertTrue(session.shouldRestart(after: snapshot(ax: true), isDragging: false))
        session.endGuide(keepPolling: false)
        session.begin(accessibilityTrusted: false)
        session.endGuide(keepPolling: false)
        XCTAssertFalse(session.isPolling)
        XCTAssertFalse(session.shouldRestart(after: snapshot(ax: true), isDragging: false))
    }

    func testClosingManualGuideKeepsCheckingUntilOverrideIsGranted() {
        var session = AccessibilityPermissionWindow.AuthorizationSession()
        session.begin(accessibilityTrusted: false)
        session.endGuide(keepPolling: true)
        XCTAssertFalse(session.followingSettings)
        XCTAssertTrue(session.isPolling)
        XCTAssertFalse(session.shouldRestart(after: snapshot(ax: false), isDragging: false))
        XCTAssertTrue(session.shouldRestart(after: snapshot(ax: true), isDragging: false))
        XCTAssertFalse(session.shouldRestart(after: snapshot(ax: true), isDragging: false))
    }

    @MainActor
    func testManualGuideReturnsToPermissionWindowWhilePolling() throws {
        guard #available(macOS 27.3, *) else {
            throw XCTSkip("Manual permission setup requires macOS 27.3")
        }
        let window = AccessibilityPermissionWindow()
        window.alphaValue = 0
        defer { window.dismiss() }

        window.beginGuidance()
        XCTAssertFalse(window.isVisible)
        window.dragPanel.onClose()
        XCTAssertTrue(window.isVisible)
        XCTAssertFalse(window.session.followingSettings)
        XCTAssertTrue(window.session.isPolling)
    }

    func testQuitAfterClosingGuideIgnoresLatePermissionGrant() {
        var session = AccessibilityPermissionWindow.AuthorizationSession()
        session.begin(accessibilityTrusted: false)
        session.endGuide(keepPolling: true)
        XCTAssertTrue(session.isPolling)

        // Quit dismisses the session even when the instructions are already hidden.
        session.endGuide(keepPolling: false)
        let granted = snapshot(ax: true, hid: kIOHIDAccessTypeGranted)
        XCTAssertFalse(session.isPolling)
        XCTAssertFalse(session.shouldRestart(after: granted, isDragging: false))
    }

    func testAllApplicationsOptionsAreAvailableOnMacOS27_3() {
        if #available(macOS 27.3, *) {
            let options = AccessibilityPermission.allApplicationsOptions as? [String: String]
            XCTAssertEqual(options?["AXTrustedCheckOptionTargetBundleIdentifier"], "*")
        } else {
            XCTAssertNil(AccessibilityPermission.allApplicationsOptions)
        }
    }
}
