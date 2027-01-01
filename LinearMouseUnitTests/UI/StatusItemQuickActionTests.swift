// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AppKit
import Defaults
@testable import LinearMouse
import XCTest

final class StatusItemQuickActionTests: XCTestCase {
    private func click(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type,
            location: .zero,
            modifierFlags: flags,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        ))
    }

    func testDefaultsLeaveBothButtonsForTheMenu() throws {
        let action = Defaults.Keys.menuBarQuickAction.defaultValue
        let trigger = Defaults.Keys.menuBarQuickActionTrigger.defaultValue
        let target = Defaults.Keys.menuBarQuickActionTarget.defaultValue
        XCTAssertEqual(action, .none)
        XCTAssertEqual(trigger, .leftClick)
        XCTAssertEqual(target, .activeDevice)
        XCTAssertEqual(try action.resolved(for: click(.leftMouseUp), trigger: trigger), .none)
        XCTAssertEqual(try action.resolved(for: click(.rightMouseUp), trigger: trigger), .none)
    }

    func testOnlyConfiguredButtonRunsAction() throws {
        let left = try click(.leftMouseUp)
        let right = try click(.rightMouseUp)
        let action = MenuBarQuickAction.toggleVerticalScrollingDirection
        XCTAssertEqual(action.resolved(for: left, trigger: .leftClick), action)
        XCTAssertEqual(action.resolved(for: right, trigger: .leftClick), .none)
        XCTAssertEqual(action.resolved(for: left, trigger: .rightClick), .none)
        XCTAssertEqual(action.resolved(for: right, trigger: .rightClick), action)
    }

    func testControlClickActsAsSecondaryClick() throws {
        let controlClick = try click(.leftMouseUp, flags: .control)
        let action = MenuBarQuickAction.openSettings
        XCTAssertEqual(action.resolved(for: controlClick, trigger: .leftClick), .none)
        XCTAssertEqual(action.resolved(for: controlClick, trigger: .rightClick), action)
    }

    func testOtherActivationsOpenMenu() throws {
        let action = MenuBarQuickAction.reloadConfiguration
        XCTAssertEqual(action.resolved(for: nil, trigger: .leftClick), .none)
        XCTAssertEqual(try action.resolved(for: click(.otherMouseUp), trigger: .rightClick), .none)
    }

    private let mouse = DeviceMatcher(
        vendorID: 0x046D, productID: 0xB042, productName: "Mouse", serialNumber: "A", category: [.mouse]
    )
    private let receiver = DeviceMatcher(vendorID: 0x046D, productID: 0xC548, category: [.mouse])

    private func vertical(_ value: Bool, _ condition: Scheme.If) -> Scheme {
        Scheme(if: [condition], scrolling: .init(reverse: .init(vertical: value)))
    }

    func testAllMiceCanToggleWithoutAnActiveDevice() throws {
        let allMice = DeviceMatcher(category: .mouse)
        let first = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(in: .init(), for: [allMice]))
        XCTAssertEqual(first.schemes, [vertical(true, .init(device: allMice))])
        let second = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(in: first, for: [allMice]))
        XCTAssertEqual(second.schemes, [vertical(false, .init(device: allMice))])
        withSettings(for: allMice, schemes: second.schemes) { settings in
            settings.reverseScrolling = true
            XCTAssertTrue(settings.reverseScrolling)
            XCTAssertEqual(SchemeState.shared.schemes.count, 1)
        }
    }

    func testCategoryTargetPreservesAppDeviceAndTrackpadExceptions() throws {
        let allMice = DeviceMatcher(category: .mouse)
        let trackpad = DeviceMatcher(category: .trackpad)
        var otherMouse = mouse
        otherMouse.serialNumber = "B"
        let global = vertical(false, .init())
        let safari = vertical(false, .init(app: "com.apple.Safari"))
        let specific = vertical(true, .init(device: mouse.condition))
        let trackpadRule = vertical(true, .init(device: trackpad))
        let first = Configuration(schemes: [global, safari, specific, trackpadRule])
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(in: first, for: [allMice]))
        XCTAssertEqual(updated.schemes, [
            global, vertical(true, .init(device: allMice)), safari, specific, trackpadRule
        ])
        var context = Scheme.MatchContext(deviceMatcher: otherMouse)
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, true)
        context.app = "com.apple.Safari"
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, false)
        context = Scheme.MatchContext(deviceMatcher: trackpad)
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, true)
    }

    func testCategoryRulePrecedesDisconnectedDeviceException() throws {
        let allMice = DeviceMatcher(category: .mouse)
        var disconnected = mouse
        disconnected.category = nil
        let specific = vertical(true, .init(device: disconnected))
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(
            in: Configuration(schemes: [specific]), for: [allMice]
        ))
        XCTAssertEqual(updated.schemes, [vertical(true, .init(device: allMice)), specific])
    }

    func testAllTrackpadsTargetDoesNotChangeMouseDefaults() throws {
        let allTrackpads = DeviceMatcher(category: .trackpad)
        let mouseDefault = vertical(false, .init(device: DeviceMatcher(category: .mouse)))
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(
            in: Configuration(schemes: [mouseDefault]), for: [allTrackpads]
        ))
        XCTAssertEqual(updated.schemes, [mouseDefault, vertical(true, .init(device: allTrackpads))])
    }

    func testCategoryToggleDoesNotCrossLaterGlobalDefaults() {
        let app = vertical(false, .init(app: "com.apple.Safari"))
        let global = Scheme(scrolling: .init(reverse: .init(horizontal: true)))
        let configuration = Configuration(schemes: [app, global])
        XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(
            in: configuration, for: [DeviceMatcher(category: .mouse)]
        ))
        let verticalGlobal = Configuration(schemes: [app, vertical(true, .init())])
        XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(
            in: verticalGlobal, for: [DeviceMatcher(category: .mouse)]
        ))
    }

    func testCategoryToggleDoesNotOverrideEarlierDeviceException() {
        let allMice = DeviceMatcher(category: .mouse)
        let specific = vertical(true, .init(device: mouse.condition))
        let category = vertical(false, .init(device: allMice))
        let configuration = Configuration(schemes: [specific, category])
        XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(in: configuration, for: [allMice]))
    }

    func testNewDeviceDefaultCanBeToggledBackFromSettings() throws {
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(in: .init(), for: [mouse]))
        XCTAssertEqual(updated.schemes, [vertical(true, .init(device: mouse.condition))])
        withSettings(for: mouse, schemes: updated.schemes) { settings in
            XCTAssertTrue(settings.reverseScrolling)
            settings.reverseScrolling = false
            XCTAssertFalse(settings.reverseScrolling)
            XCTAssertEqual(SchemeState.shared.schemes.count, 1)
        }
    }

    func testRepeatedToggleReusesNamedRuleAndPreservesOtherSettings() throws {
        var original = vertical(false, .init(device: mouse))
        original.scrolling.reverse.horizontal = true
        original.logitech.highResolutionWheel = true
        let configuration = Configuration(schemes: [original])
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(in: configuration, for: [mouse]))
        var expected = original
        expected.scrolling.reverse.vertical = true
        XCTAssertEqual(updated.schemes, [expected])
        XCTAssertEqual(MenuBarQuickAction.togglingVerticalScrolling(in: updated, for: [mouse]), configuration)
    }

    func testReceiverDefaultsAndExceptionsStayIntactForBothMice() throws {
        var other = mouse
        other.serialNumber = "B"
        let inherited = vertical(true, .init(device: receiver))
        let safari = vertical(true, .init(device: receiver, app: "com.apple.Safari"))
        let external = vertical(true, .init(device: mouse, display: "External"))
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(
            in: Configuration(schemes: [inherited, safari, external]), for: [mouse, receiver]
        ))
        let deviceDefault = vertical(false, .init(device: mouse.condition))
        XCTAssertEqual(updated.schemes, [inherited, deviceDefault, safari, external])
        var context = Scheme.MatchContext()
        context.devices = [other, receiver]
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, true)
        context.devices = [mouse, receiver]
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, false)
        context.app = "com.apple.Safari"
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, true)
        context.app = nil
        context.display = "External"
        XCTAssertEqual(updated.matchScheme(in: context).scrolling.reverse.vertical, true)
    }

    func testNewDefaultPrecedesGlobalAppException() throws {
        let app = vertical(false, .init(app: "com.apple.Safari"))
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(
            in: Configuration(schemes: [app]), for: [mouse]
        ))
        XCTAssertEqual(updated.schemes, [vertical(true, .init(device: mouse.condition)), app])
    }

    func testNoWriteWhenMovingBeforeAnAppWouldBreakFutureHorizontalEdits() {
        let app = vertical(false, .init(app: "com.apple.Safari"))
        let horizontal = Scheme(scrolling: .init(reverse: .init(horizontal: true)))
        let configuration = Configuration(schemes: [app, horizontal])
        let updated = MenuBarQuickAction.togglingVerticalScrolling(in: configuration, for: [mouse])
        XCTAssertNil(updated)
        withSettings(for: mouse, schemes: (updated ?? configuration).schemes) { settings in
            settings.direction = .horizontal
            settings.reverseScrolling = false
            XCTAssertFalse(settings.reverseScrolling)
        }
    }

    func testUnrelatedMouseDoesNotSplitExistingDeviceSettings() throws {
        var other = mouse
        other.serialNumber = "B"
        let otherRule = vertical(true, .init(device: other.condition, app: "com.apple.Safari"))
        var existing = Scheme(if: [.init(device: mouse.condition)])
        existing.scrolling.reverse.horizontal = true
        let updated = try XCTUnwrap(MenuBarQuickAction.togglingVerticalScrolling(
            in: Configuration(schemes: [otherRule, existing]), for: [mouse]
        ))
        existing.scrolling.reverse.vertical = true
        XCTAssertEqual(updated.schemes, [otherRule, existing])
    }

    func testNoWriteForMissingOrAmbiguousDevice() {
        var serialOnly = mouse
        serialOnly.productID = nil
        for devices in [[], [receiver], [serialOnly, receiver]] {
            XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(in: .init(), for: devices))
        }
    }

    func testSharedModelRuleIsNeverEditedOrShadowed() {
        var model = mouse.condition
        model.serialNumber = nil
        let shared = vertical(true, .init(device: model))
        let configuration = Configuration(schemes: [shared])
        XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(in: configuration, for: [mouse]))
    }

    func testIndistinguishableConnectedMiceAreNotChangedTogether() {
        var anonymous = mouse
        anonymous.serialNumber = nil
        XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(
            in: .init(), for: [anonymous], otherDevices: [mouse]
        ))
        XCTAssertNotNil(MenuBarQuickAction.togglingVerticalScrolling(
            in: .init(), for: [mouse], otherDevices: [anonymous]
        ))
    }

    func testNoWriteWhenEditWouldMaskAnExceptionOrBeOverridden() {
        let app = vertical(false, .init(device: mouse.condition, app: "com.apple.Safari"))
        var hardware = Scheme(if: [.init(device: mouse.condition)])
        hardware.logitech.highResolutionWheel = true
        let category = vertical(true, .init(device: DeviceMatcher(category: .mouse)))
        for schemes in [[app, hardware], [hardware, category], [app, category]] {
            let configuration = Configuration(schemes: schemes)
            XCTAssertNil(MenuBarQuickAction.togglingVerticalScrolling(in: configuration, for: [mouse]))
        }
    }

    private func withSettings(for device: DeviceMatcher, schemes: [Scheme], _ check: (ScrollingSettingsState) -> Void) {
        let state = SchemeState.shared
        let settings = ScrollingSettingsState.shared
        let previous = (state.schemes, state.currentApp, state.currentDisplay, DeviceState.shared.currentDeviceMatcher)
        let direction = settings.direction
        defer {
            (state.schemes, state.currentApp, state.currentDisplay, DeviceState.shared.currentDeviceMatcher) = previous
            settings.direction = direction
        }
        state.schemes = schemes
        state.currentApp = nil
        state.currentDisplay = nil
        DeviceState.shared.currentDeviceMatcher = device
        settings.direction = .vertical
        check(settings)
    }

    func testExistingDeviceSettingsDoNotWriteThroughToSharedModelRule() {
        var specific = Scheme(if: [.init(device: mouse.condition)])
        specific.scrolling.reverse.vertical = true
        var model = mouse.condition
        model.serialNumber = nil
        var shared = Scheme(if: [.init(device: model)])
        shared.scrolling.reverse.horizontal = false
        withSettings(for: mouse, schemes: [specific, shared]) { settings in
            settings.scrollingSpeed = 1
            XCTAssertEqual(SchemeState.shared.schemes[1], shared)
            XCTAssertEqual(SchemeState.shared.schemes[0].scrolling.speed.vertical, 1)
        }
    }

    func testExistingSpeedOverrideKeepsPriorityWhenEditingDeviceDefaults() {
        var first = Scheme(if: [.init(device: mouse.condition)])
        first.scrolling.reverse.vertical = true
        var safari = Scheme(if: [.init(device: mouse.condition, app: "com.apple.Safari")])
        safari.scrolling.speed.vertical = 2
        var last = Scheme(if: [.init(device: mouse.condition)])
        last.scrolling.reverse.horizontal = true
        withSettings(for: mouse, schemes: [first, safari, last]) { settings in
            settings.scrollingSpeed = 1
            SchemeState.shared.currentApp = .bundle("com.apple.Safari")
            XCTAssertEqual(settings.scrollingSpeed, 2)
        }
    }

    func testSettingsCanStillDisableReverseForSerialOnlyMouse() {
        var device = mouse
        device.productID = nil
        var first = Scheme(if: [.init(device: device)])
        first.scrolling.reverse.vertical = false
        var category = Scheme(if: [.init(device: DeviceMatcher(category: .mouse))])
        category.scrolling.reverse.vertical = true
        withSettings(for: device, schemes: [first, category]) { settings in
            XCTAssertTrue(settings.reverseScrolling)
            settings.reverseScrolling = false
            XCTAssertFalse(settings.reverseScrolling)
        }
    }
}
