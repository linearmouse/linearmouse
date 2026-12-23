// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Combine
@testable import LinearMouse
import XCTest

final class EventTransformerManagerTests: XCTestCase {
    private var warpedPositions = [CGPoint]()
    private var postedEvents = [CGEvent]()
    private lazy var sharedManager = makeManager()

    private func makeManager() -> EventTransformerManager {
        EventTransformerManager(
            warpPointer: { [weak self] in self?.warpedPositions.append($0) },
            postEvent: { [weak self] event, _ in self?.postedEvents.append(event) }
        )
    }

    override func tearDown() {
        super.tearDown()
        ConfigurationState.shared.configuration = .init()
        SettingsState.shared.endButtonMappingRecording()
        SettingsState.shared.recordedButtonMappingEvent = nil
    }

    func testRightSwipeEnablesMotionOnlyForItsTriggerAndDisablesOnRelease() throws {
        for lockPointer in [false, true] {
            warpedPositions.removeAll()
            postedEvents.removeAll()
            var scheme = Scheme()
            scheme.buttons.swipe.lockPointer = lockPointer
            scheme.buttons.mappings = [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(left: .arg0(.none)))
                )
            ]
            ConfigurationState.shared.configuration = .init(schemes: [scheme])
            let manager = makeManager()
            var changes: [PointerMotionRequirements] = []
            manager.onPointerMotionRequirementsChanged = { changes.append($0) }
            func send(_ type: CGEventType, button: CGMouseButton, deltaX: Double = 0) throws {
                let event = try mouseEvent(type: type, button: button)
                event.setDoubleValueField(.mouseEventDeltaX, value: deltaX)
                _ = manager.resolve(
                    withCGEvent: event,
                    withSourcePid: nil,
                    withTargetPid: nil,
                    withMouseLocationPid: nil,
                    withDisplay: nil
                )
                .transform(event) { _ in }
            }
            XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
            try send(.leftMouseDown, button: .left)
            XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
            try send(.leftMouseUp, button: .left)
            XCTAssertTrue(changes.isEmpty)
            for _ in 0 ..< 3 {
                try send(.rightMouseDown, button: .right)
                XCTAssertEqual(manager.pointerMotionRequirements, .all)
                try send(.rightMouseDragged, button: .right, deltaX: -60)
                try send(.rightMouseUp, button: .right)
                XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
            }
            XCTAssertEqual(changes, [.all, [], .all, [], .all, []])
            XCTAssertEqual(warpedPositions.isEmpty, !lockPointer)
            XCTAssertTrue(postedEvents.isEmpty)
        }
    }

    func testPointerScrollRoutesUseInjectedCursorAndScrollOutputs() throws {
        for heldTrigger in [false, true] {
            var scheme = Scheme()
            scheme.pointer.redirectsToScroll = true
            scheme.pointer.redirectsToScrollTrigger = heldTrigger ? .init(input: .button(.mouse(4))) : nil
            ConfigurationState.shared.configuration = .init(schemes: [scheme])
            let manager = makeManager()
            let route = manager.get(withDevice: nil, withPid: nil, withDisplay: nil)
            let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
            if heldTrigger {
                XCTAssertNil(try route.transform(
                    mouseEvent(type: .otherMouseDown, button: button),
                    in: .init(device: nil)
                ))
                // Move past the click tolerance so the trigger is held to scroll.
                let start = try mouseEvent(type: .otherMouseDragged, button: button)
                start.setDoubleValueField(.mouseEventDeltaY, value: 20)
                XCTAssertNil(route.transform(start, in: .init(device: nil)))
            }
            let movement = try mouseEvent(type: .mouseMoved, button: button)
            movement.location = CGPoint(x: 123, y: 456)
            movement.setDoubleValueField(.mouseEventDeltaX, value: 3)
            movement.setDoubleValueField(.mouseEventDeltaY, value: -5)
            warpedPositions.removeAll()
            postedEvents.removeAll()
            XCTAssertNil(route.transform(movement, in: .init(device: nil)))
            XCTAssertEqual(warpedPositions, [movement.location])
            XCTAssertEqual(postedEvents.count, 1)
            let scroll = try XCTUnwrap(postedEvents.first)
            XCTAssertEqual(scroll.type, .scrollWheel)
            XCTAssertEqual(scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis1), 5)
            XCTAssertEqual(scroll.getIntegerValueField(.scrollWheelEventPointDeltaAxis2), -3)
        }
    }

    func testMotionTapDemandFollowsHeldTriggerAndDrainsRemovedTrigger() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(4)))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        var changes: [PointerMotionRequirements] = []
        manager.onPointerMotionRequirementsChanged = { changes.append($0) }
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ type: CGEventType) throws -> CGEvent? {
            let event = try mouseEvent(type: type, button: button)
            return manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }
        XCTAssertNil(try send(.otherMouseDown))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        ConfigurationState.shared.configuration = .init()
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        XCTAssertNil(try send(.otherMouseUp))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        XCTAssertEqual(changes, [.all, []])

        scheme.pointer.redirectsToScrollTrigger = nil
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        scheme.pointer.redirectsToScroll = false
        scheme.buttons.switchPrimaryButtonAndSecondaryButtons = true
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertEqual(manager.pointerMotionRequirements, .dragged)
    }

    func testHeldMotionDemandResetsOnRestart() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(4)))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        var changes: [PointerMotionRequirements] = []
        manager.onPointerMotionRequirementsChanged = { changes.append($0) }
        for _ in 0 ..< 2 {
            let event = try mouseEvent(type: .otherMouseDown, button: XCTUnwrap(CGMouseButton(rawValue: 4)))
            _ = manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
            manager.resetForRestart()
        }
        XCTAssertEqual(changes, [.all, [], .all, []])
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testLogitechMotionDemandStartsOnPressAndEndsOnCancellation() {
        let identity = LogitechControlIdentity(controlID: 0x00C4)
        var scheme = Scheme()
        scheme.buttons.autoScroll.enabled = true
        scheme.buttons.autoScroll.modes = [.hold]
        scheme.buttons.autoScroll.trigger = .init(button: .logitechControl(identity))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        var changes: [PointerMotionRequirements] = []
        manager.onPointerMotionRequirementsChanged = { changes.append($0) }
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        _ = manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A"))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        XCTAssertTrue(manager.cancelLogitechControlInteraction(logitech(
            identity,
            pressed: false,
            display: "Display A"
        )))
        XCTAssertEqual(changes, [.all, []])
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testDeferredDebouncedGestureReceivesTheFirstDragDelta() throws {
        var scheme = Scheme()
        scheme.buttons.clickDebouncing.mode = .libinput
        scheme.buttons.clickDebouncing.timeout = 25
        scheme.buttons.gesture.enabled = true
        scheme.buttons.gesture.trigger = .init(button: .mouse(0))
        scheme.buttons.gesture.threshold = 10
        scheme.buttons.gesture.actions = .init(right: .some(.none))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        var now: UInt64 = 0
        var timerCallbacks: [() -> Void] = []
        let debouncer = LibinputClickDebouncingTransformer(
            for: .left,
            scheduleTimer: { _, callback in
                timerCallbacks.append(callback)
                return .init {}
            },
            monotonicClock: { now }
        ) { _ in
            XCTFail("Deferred events must continue through the gesture transformer")
        }
        let route = try XCTUnwrap(manager.get(withDevice: nil, withPid: nil, withDisplay: nil) as? [EventTransformer])
        let gesture = try XCTUnwrap(route.compactMap { $0 as? GestureButtonTransformer }.first)
        // Replace only the timer/clock dependency; retain the actual gesture
        // instance and manager post-processing used by the production route.
        let pipeline: [EventTransformer] = [debouncer, gesture]
        var deliveredEvents: [CGEvent] = []
        func send(_ type: CGEventType, deltaX: Double = 0) throws -> CGEvent {
            let event = try mouseEvent(type: type, button: .left)
            event.setDoubleValueField(.mouseEventDeltaX, value: deltaX)
            var resolution = manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            resolution.transformer = pipeline
            _ = resolution.transform(event) { deliveredEvents.append($0) }
            return event
        }

        _ = try send(.leftMouseDown)
        now = 30_000_000
        _ = try send(.leftMouseUp)
        XCTAssertFalse(gesture.hasActiveInteraction)
        now = 31_000_000
        _ = try send(.leftMouseDown)
        XCTAssertFalse(gesture.hasActiveInteraction) // Waiting in the debouncer.
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        now = 44_000_000
        try XCTUnwrap(timerCallbacks.last)()
        XCTAssertTrue(gesture.hasActiveInteraction)
        // The deferred down must establish ownership before the next movement,
        // even if a configuration reload removes the feature in between.
        ConfigurationState.shared.configuration = .init()
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        _ = try send(.leftMouseDragged, deltaX: 4)
        _ = try send(.leftMouseDragged, deltaX: 6)
        now = 75_000_000
        _ = try send(.leftMouseUp)
        now = 90_000_000
        try XCTUnwrap(timerCallbacks.last)()
        XCTAssertTrue(
            try XCTUnwrap(deliveredEvents.last).isGestureCleanupRelease,
            "Both drag deltas must contribute to the gesture threshold"
        )
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testDeferredCompletionDoesNotLoseOtherPinnedButtons() throws {
        var scheme = Scheme()
        scheme.buttons.mappings = [
            .init(trigger: .init(input: .button(.mouse(4))), outcomes: .init(shortPress: .arg0(.none)))
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        func send(_ type: CGEventType, button: CGMouseButton) throws -> EventTransformerResolution {
            let event = try mouseEvent(type: type, button: button)
            let resolution = manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            _ = resolution.transform(event) { _ in }
            return resolution
        }
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        let first = try send(.otherMouseDown, button: button)
        _ = try send(.leftMouseDown, button: .left)
        // A buffered event resumes after another physical button has joined.
        first.didTransform?()
        _ = try send(.otherMouseUp, button: button)
        scheme.buttons.mappings = []
        scheme.buttons.switchPrimaryButtonAndSecondaryButtons = true
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let up = try mouseEvent(type: .leftMouseUp, button: .left)
        let resolution = manager.resolve(
            withCGEvent: up,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let result = try XCTUnwrap(resolution.transform(up) { _ in })
        XCTAssertEqual(result.type, .leftMouseUp, "The release must match its original unswapped press")
    }

    func testCacheKeyIsConfigurationScoped() {
        let matcher = DeviceMatcher(category: .mouse)
        let firstKey = EventTransformerManager.CacheKey(
            deviceMatcher: matcher,
            process: nil,
            screen: nil
        )
        let secondKey = EventTransformerManager.CacheKey(
            deviceMatcher: matcher,
            process: nil,
            screen: nil
        )

        XCTAssertEqual(firstKey, secondKey)
    }

    func testCacheKeySeparatesRuntimeDevicesWithTheSameMatcher() {
        let matcher = DeviceMatcher(category: .mouse)
        let firstKey = EventTransformerManager.CacheKey(
            deviceID: 1,
            deviceMatcher: matcher,
            process: nil,
            screen: nil
        )
        let secondKey = EventTransformerManager.CacheKey(
            deviceID: 2,
            deviceMatcher: matcher,
            process: nil,
            screen: nil
        )

        XCTAssertNotEqual(firstKey, secondKey)
    }

    func testPointerAndHardwareEditsPreserveExistingEventTransformers() throws {
        var scheme = Scheme()
        scheme.buttons.clickDebouncing.timeout = 50
        scheme.buttons.clickDebouncing.buttons = [.left]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        func debouncer() throws -> ClickDebouncingTransformer {
            let transformers = try XCTUnwrap(manager.get(
                withDevice: nil, withPid: nil, withDisplay: nil
            ) as? [EventTransformer])
            return try XCTUnwrap(transformers.compactMap { $0 as? ClickDebouncingTransformer }.first)
        }
        let original = try debouncer()
        scheme.pointer.speed = .value(0.5)
        scheme.pointer.acceleration = .value(2)
        scheme.pointer.hardwareDPI = 1200
        scheme.logitech.highResolutionWheel = true
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertTrue(try debouncer() === original)

        scheme.pointer.focusFollowsMouse = true
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertTrue(try debouncer() === original)

        var hardwareOnly = Scheme()
        hardwareOnly.if = [.init(display: "External")]
        hardwareOnly.pointer.hardwareDPI = 800
        ConfigurationState.shared.configuration = .init(schemes: [hardwareOnly, scheme])
        XCTAssertTrue(try debouncer() === original)
        ConfigurationState.shared.configuration = .init(schemes: [scheme, hardwareOnly])
        XCTAssertTrue(try debouncer() === original)
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertTrue(try debouncer() === original)

        scheme.buttons.clickDebouncing.timeout = 100
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertFalse(try debouncer() === original)
    }

    func testClickDebouncingWithoutModeUsesLegacyTransformer() throws {
        var scheme = Scheme()
        scheme.buttons.clickDebouncing.timeout = 50
        scheme.buttons.clickDebouncing.buttons = [.left]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(sharedManager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])

        XCTAssertEqual(transformers.compactMap { $0 as? ClickDebouncingTransformer }.count, 1)
        XCTAssertTrue(transformers.compactMap { $0 as? LibinputClickDebouncingTransformer }.isEmpty)
    }

    func testLibinputClickDebouncingModeUsesBetaTransformer() throws {
        var scheme = Scheme()
        scheme.buttons.clickDebouncing.mode = .libinput
        scheme.buttons.clickDebouncing.timeout = 25
        scheme.buttons.clickDebouncing.buttons = [.left]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(sharedManager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])

        XCTAssertTrue(transformers.compactMap { $0 as? ClickDebouncingTransformer }.isEmpty)
        XCTAssertEqual(
            transformers.compactMap { $0 as? LibinputClickDebouncingTransformer }.count,
            Scheme.Buttons.ClickDebouncing.standardButtons.count
        )
    }

    func testAutoScrollKeepsPriorityWhenButtonMappingsArePresent() throws {
        var scheme = Scheme()
        scheme.buttons.autoScroll.enabled = true
        scheme.buttons.autoScroll.modes = [.hold]
        var autoScrollTrigger = Scheme.Buttons.Mapping()
        autoScrollTrigger.button = .mouse(2)
        scheme.buttons.autoScroll.trigger = autoScrollTrigger

        var gesture = Scheme.Buttons.Gesture()
        gesture.enabled = true
        gesture.trigger = .init(button: .mouse(2))
        gesture.actions = .init(right: .some(.none))
        scheme.buttons.gesture = gesture
        scheme.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(makeManager().get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])
        let autoScrollIndex = try XCTUnwrap(transformers.firstIndex { $0 is AutoScrollTransformer })
        let buttonMappingIndex = try XCTUnwrap(transformers.firstIndex { $0 is ButtonMappingTransformer })

        XCTAssertLessThan(autoScrollIndex, buttonMappingIndex)
    }

    func testAutoScrollPrecedesGestureWithoutButtonMappings() throws {
        var scheme = Scheme()
        scheme.buttons.autoScroll.enabled = true
        var autoScrollTrigger = Scheme.Buttons.Mapping()
        autoScrollTrigger.button = .mouse(2)
        scheme.buttons.autoScroll.trigger = autoScrollTrigger

        var gesture = Scheme.Buttons.Gesture()
        gesture.enabled = true
        gesture.trigger = .init(button: .mouse(2))
        gesture.actions = .init(right: .some(.none))
        scheme.buttons.gesture = gesture
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(makeManager().get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])
        let autoScrollIndex = try XCTUnwrap(transformers.firstIndex { $0 is AutoScrollTransformer })
        let gestureIndex = try XCTUnwrap(transformers.firstIndex { $0 is GestureButtonTransformer })

        XCTAssertLessThan(autoScrollIndex, gestureIndex)
    }

    func testRedirectsToScrollWithoutTriggerAlwaysRedirects() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(makeManager().get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])

        XCTAssertTrue(transformers.last is PointerRedirectsToScrollTransformer)
        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTriggerTransformer })
    }

    func testRedirectsToScrollTriggerPrecedesButtonMappings() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(3))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformers = try XCTUnwrap(makeManager().get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])
        let triggerIndex = try XCTUnwrap(transformers.firstIndex { $0 is PointerRedirectsToScrollTriggerTransformer })
        let buttonMappingIndex = try XCTUnwrap(transformers.firstIndex { $0 is ButtonMappingTransformer })

        XCTAssertLessThan(triggerIndex, buttonMappingIndex)
        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTransformer })
    }

    func testRedirectsToScrollTriggerRequiresRedirectsToScroll() {
        var scheme = Scheme()
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformer = makeManager().get(withDevice: nil, withPid: nil, withDisplay: nil)
        let transformers = transformer as? [EventTransformer] ?? [transformer]

        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTriggerTransformer })
        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTransformer })
    }

    func testInvalidRedirectsToScrollTriggerDisablesRedirecting() {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(0)))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let transformer = makeManager().get(withDevice: nil, withPid: nil, withDisplay: nil)
        let transformers = transformer as? [EventTransformer] ?? [transformer]

        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTriggerTransformer })
        XCTAssertFalse(transformers.contains { $0 is PointerRedirectsToScrollTransformer })
    }

    func testToggleRedirectsToScrollManagesMotionRequirementsAndResetsOnConfigChange() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .toggle
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 3))
        func send(_ event: CGEvent) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        // Toggle on: motion requirements stay active after trigger release.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: button)))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: button)))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        let move = try mouseEvent(type: .mouseMoved, button: .left)
        move.setDoubleValueField(.mouseEventDeltaY, value: -12)
        XCTAssertNil(send(move))
        XCTAssertEqual(postedEvents.count, 1)

        // Turning the feature off in configuration ends the toggled session immediately.
        scheme.pointer.redirectsToScroll = false
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        let afterReset = try mouseEvent(type: .mouseMoved, button: .left)
        afterReset.setDoubleValueField(.mouseEventDeltaY, value: -12)
        XCTAssertNotNil(send(afterReset))
        XCTAssertEqual(postedEvents.count, 1)
    }

    func testDisablingRedirectsToScrollWhileTriggerIsHeldDoesNotReenterToggled() throws {
        for mode in [
            Scheme.Pointer.RedirectsToScrollTriggerMode.toggle,
            Scheme.Pointer.RedirectsToScrollTriggerMode.sticky
        ] {
            var scheme = Scheme()
            scheme.pointer.redirectsToScroll = true
            scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
            scheme.pointer.redirectsToScrollTriggerMode = mode
            ConfigurationState.shared.configuration = .init(schemes: [scheme])

            let manager = makeManager()
            let button = try XCTUnwrap(CGMouseButton(rawValue: 3))
            func send(_ event: CGEvent) -> CGEvent? {
                manager.resolve(
                    withCGEvent: event,
                    withSourcePid: nil,
                    withTargetPid: nil,
                    withMouseLocationPid: nil,
                    withDisplay: nil
                )
                .transform(event) { _ in }
            }

            if mode == .sticky {
                // First toggle on, then hold the sticky trigger to temporarily move the pointer.
                XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: button)))
                XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: button)))
                XCTAssertEqual(manager.pointerMotionRequirements, .all)

                XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: button)))
                let drag = try mouseEvent(type: .otherMouseDragged, button: button)
                drag.setDoubleValueField(.mouseEventDeltaX, value: 25)
                XCTAssertEqual(send(drag)?.type, .mouseMoved)
            } else {
                // Press the toggle trigger without releasing yet (`.togglingOn`).
                XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: button)))
                XCTAssertEqual(manager.pointerMotionRequirements, .all)
            }

            // Disable redirects-to-scroll in configuration while the trigger is still down.
            scheme.pointer.redirectsToScroll = false
            ConfigurationState.shared.configuration = .init(schemes: [scheme])

            // Release must still be consumed, but must NOT enter `.toggled`.
            XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: button)))
            XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

            let move = try mouseEvent(type: .mouseMoved, button: .left)
            move.setDoubleValueField(.mouseEventDeltaY, value: -12)
            XCTAssertNotNil(send(move))
        }
    }

    func testToggledRedirectsToScrollUsesCurrentSchemeForNewButtonStreams() throws {
        var displayA = Scheme()
        displayA.if = [.init(display: "Display A")]
        displayA.pointer.redirectsToScroll = true
        displayA.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        displayA.pointer.redirectsToScrollTriggerMode = .toggle

        var displayB = Scheme()
        displayB.if = [.init(display: "Display B")]
        displayB.pointer.redirectsToScroll = true
        displayB.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        displayB.pointer.redirectsToScrollTriggerMode = .toggle
        displayB.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]

        ConfigurationState.shared.configuration = .init(schemes: [displayA, displayB])

        let manager = makeManager()
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ event: CGEvent, display: String) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: display
            )
            .transform(event) { _ in }
        }

        // Toggle on in Display A.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), display: "Display A"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), display: "Display A"))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        // Move to Display B: scrolling stays active AND Display B's button 4 mapping (`.none`) runs.
        let moveInB = try mouseEvent(type: .mouseMoved, button: .left)
        moveInB.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNil(send(moveInB, display: "Display B"))
        XCTAssertEqual(postedEvents.count, 1)

        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: mappedButton), display: "Display B"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: mappedButton), display: "Display B"))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        // Toggling off in Display B cleanly ends the toggled session.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), display: "Display B"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), display: "Display B"))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        let afterOff = try mouseEvent(type: .mouseMoved, button: .left)
        afterOff.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNotNil(send(afterOff, display: "Display B"))
        XCTAssertEqual(postedEvents.count, 1)
    }

    func testRecordingCancellationDropsToggledMotionRequirements() throws {
        defer { SettingsState.shared.endButtonMappingRecording() }

        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .sticky
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let manager = makeManager()
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        func send(_ event: CGEvent) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton)))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton)))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())
        XCTAssertNotNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton)))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testStickyTriggerPressedDuringMappingInteractionStaysRoutedUntilRelease() throws {
        var displayA = Scheme()
        displayA.if = [.init(display: "Display A")]
        displayA.pointer.redirectsToScroll = true
        displayA.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        displayA.pointer.redirectsToScrollTriggerMode = .sticky

        var displayB = Scheme()
        displayB.if = [.init(display: "Display B")]
        displayB.pointer.redirectsToScroll = true
        displayB.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        displayB.pointer.redirectsToScrollTriggerMode = .sticky
        displayB.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]

        ConfigurationState.shared.configuration = .init(schemes: [displayA, displayB])

        let manager = makeManager()
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ event: CGEvent, display: String) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: display
            )
            .transform(event) { _ in }
        }

        // Toggle sticky scrolling on in Display A.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), display: "Display A"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), display: "Display A"))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        // In Display B, hold mapped button 4, then hold & drag sticky trigger 3, then release both.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: mappedButton), display: "Display B"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), display: "Display B"))
        let drag = try mouseEvent(type: .otherMouseDragged, button: triggerButton)
        drag.setDoubleValueField(.mouseEventDeltaX, value: 25)
        XCTAssertEqual(send(drag, display: "Display B")?.type, .mouseMoved)

        // Release sticky trigger 3 while button 4 is still held: must consume up and restore scrolling.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), display: "Display B"))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: mappedButton), display: "Display B"))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        let move = try mouseEvent(type: .mouseMoved, button: .left)
        move.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNil(send(move, display: "Display B"))
        XCTAssertEqual(postedEvents.count, 1)
    }

    func testPendingHoldTriggerDoesNotLeakWhenManagerIsDiscarded() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        weak var weakTrigger: PointerRedirectsToScrollTriggerTransformer?
        try autoreleasepool {
            let manager = makeManager()
            let button = try XCTUnwrap(CGMouseButton(rawValue: 3))
            let down = try mouseEvent(type: .otherMouseDown, button: button)
            let resolution = manager.resolve(
                withCGEvent: down,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            let transformers = resolution.transformer as? [EventTransformer] ?? [resolution.transformer]
            weakTrigger = transformers.first { $0 is PointerRedirectsToScrollTriggerTransformer }
                as? PointerRedirectsToScrollTriggerTransformer
            XCTAssertNotNil(weakTrigger)
            XCTAssertNil(resolution.transform(down) { _ in })
        }

        XCTAssertNil(weakTrigger)
    }

    func testToggleStartedDuringActiveButtonMappingRegistersAndPersistsAfterMappingRelease() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .toggle
        scheme.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let manager = makeManager()
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ event: CGEvent) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        // Hold mapped button 4 so ButtonMappingTransformer owns the active interaction lease.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: mappedButton)))

        // Press and release Toggle button 3 while button 4 is held.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton)))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton)))

        // Release mapped button 4: the newly toggled scroll trigger must stay registered.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: mappedButton)))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        let move = try mouseEvent(type: .mouseMoved, button: .left)
        move.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNil(send(move))
        XCTAssertEqual(postedEvents.count, 1)

        // Toggling off clears motion requirements.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton)))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton)))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testRetiredToggleTriggerCannotStartNewToggleWhileRouteIsPinned() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .toggle
        scheme.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        let manager = makeManager()
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ event: CGEvent) -> CGEvent? {
            manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        // Hold mapped button 4 so the route stays pinned.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: mappedButton)))

        // Disable redirects-to-scroll while button 4 is still held.
        var disabled = Scheme()
        disabled.buttons.mappings = scheme.buttons.mappings
        ConfigurationState.shared.configuration = .init(schemes: [disabled])

        // Pressing Toggle button 3 on the pinned route must pass through and never toggle on.
        XCTAssertNotNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton)))
        XCTAssertNotNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton)))

        // Release mapped button 4: motion requirements drop and movement does not scroll.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: mappedButton)))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        let move = try mouseEvent(type: .mouseMoved, button: .left)
        move.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNotNil(send(move))
        XCTAssertTrue(postedEvents.isEmpty)
    }

    func testClearingDisconnectedDeviceToggleDropsMotionRequirementsAndPreservesOtherDevices() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .toggle
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        var activeDeviceID: Int32 = 1
        let manager = EventTransformerManager(
            warpPointer: { _ in },
            postEvent: { [weak self] event, _ in self?.postedEvents.append(event) },
            deviceIDForEvent: { _ in activeDeviceID }
        )
        var publishedRequirements = [PointerMotionRequirements]()
        manager.onPointerMotionRequirementsChanged = { publishedRequirements.append($0) }

        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        func send(_ event: CGEvent, deviceID: Int32) -> CGEvent? {
            activeDeviceID = deviceID
            return manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        // Toggle scrolling on for both device 1 and device 2.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: 1))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), deviceID: 1))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: 2))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), deviceID: 2))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        // Disconnecting device 1 clears only device 1 while preserving device 2.
        manager.clearToggledPointerRedirect(forDeviceID: 1)
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        let moveDevice1 = try mouseEvent(type: .mouseMoved, button: .left)
        moveDevice1.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNotNil(send(moveDevice1, deviceID: 1))
        XCTAssertTrue(postedEvents.isEmpty)

        let moveDevice2 = try mouseEvent(type: .mouseMoved, button: .left)
        moveDevice2.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNil(send(moveDevice2, deviceID: 2))
        XCTAssertEqual(postedEvents.count, 1)

        // Disconnecting device 2 drops motion requirements and republishes.
        manager.clearToggledPointerRedirect(forDeviceID: 2)
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        XCTAssertEqual(publishedRequirements.last, [])
    }

    func testClearingDisconnectedDeviceCancelsHeldTriggerLeaseAndUnidentifiedToggle() throws {
        var scheme = Scheme()
        scheme.pointer.redirectsToScroll = true
        scheme.pointer.redirectsToScrollTrigger = .init(input: .button(.mouse(3)))
        scheme.pointer.redirectsToScrollTriggerMode = .toggle
        scheme.buttons.mappings = [
            .init(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(shortPress: .arg0(.none))
            )
        ]
        ConfigurationState.shared.configuration = .init(schemes: [scheme])

        var activeDeviceID: Int32? = 1
        let manager = EventTransformerManager(
            warpPointer: { _ in },
            postEvent: { [weak self] event, _ in self?.postedEvents.append(event) },
            deviceIDForEvent: { _ in activeDeviceID }
        )
        let triggerButton = try XCTUnwrap(CGMouseButton(rawValue: 3))
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        func send(_ event: CGEvent, deviceID: Int32?) -> CGEvent? {
            activeDeviceID = deviceID
            return manager.resolve(
                withCGEvent: event,
                withSourcePid: nil,
                withTargetPid: nil,
                withMouseLocationPid: nil,
                withDisplay: nil
            )
            .transform(event) { _ in }
        }

        // Device 1 presses toggle trigger and disconnects before button-up.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: 1))
        // Device 2 toggles scrolling on and stays connected.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: 2))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), deviceID: 2))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        manager.clearToggledPointerRedirect(forDeviceID: 1)
        // Device 1's held lease is cleared; device 2's toggle remains active.
        let moveDevice1 = try mouseEvent(type: .mouseMoved, button: .left)
        moveDevice1.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNotNil(send(moveDevice1, deviceID: 1))
        XCTAssertTrue(postedEvents.isEmpty)

        let moveDevice2 = try mouseEvent(type: .mouseMoved, button: .left)
        moveDevice2.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNil(send(moveDevice2, deviceID: 2))
        XCTAssertEqual(postedEvents.count, 1)

        // Toggle device 2 off, then create an unidentified toggle and verify disconnect clears it.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: 2))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), deviceID: 2))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)

        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: nil))
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: triggerButton), deviceID: nil))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)

        manager.clearToggledPointerRedirect(forDeviceID: 99)
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        let unidentifiedMove = try mouseEvent(type: .mouseMoved, button: .left)
        unidentifiedMove.setDoubleValueField(.mouseEventDeltaY, value: -10)
        XCTAssertNotNil(send(unidentifiedMove, deviceID: nil))
        XCTAssertEqual(postedEvents.count, 1)

        // An unidentified held redirect lease (down without up) is also cleared on disconnect.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: triggerButton), deviceID: nil))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        manager.clearToggledPointerRedirect(forDeviceID: 99)
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
        XCTAssertNotNil(send(unidentifiedMove, deviceID: nil))
        XCTAssertEqual(postedEvents.count, 1)

        // An unidentified non-redirect mapping owner is left intact on disconnect.
        XCTAssertNil(try send(mouseEvent(type: .otherMouseDown, button: mappedButton), deviceID: nil))
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        manager.clearToggledPointerRedirect(forDeviceID: 99)
        XCTAssertEqual(manager.pointerMotionRequirements, .all)
        XCTAssertNil(try send(mouseEvent(type: .otherMouseUp, button: mappedButton), deviceID: nil))
        XCTAssertTrue(manager.pointerMotionRequirements.isEmpty)
    }

    func testStandaloneGestureDoesNotInterceptButtonMappingRecording() throws {
        var gesture = Scheme.Buttons.Gesture()
        gesture.enabled = true
        gesture.trigger = .init(button: .mouse(4))
        gesture.threshold = 10
        gesture.actions = .init(right: .some(.none))
        var scheme = Scheme()
        scheme.buttons.gesture = gesture
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())

        let transformer = makeManager().get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        )
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let dragged = try mouseEvent(type: .otherMouseDragged, button: button)
        dragged.setDoubleValueField(.mouseEventDeltaX, value: 10)

        XCTAssertNotNil(transformer.transform(down, in: .init(device: nil)))
        XCTAssertNotNil(transformer.transform(dragged, in: .init(device: nil)))
    }

    func testTransformerCacheDoesNotReuseValueForNewProcess() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(scrolling: .init(reverse: .init(vertical: true)))
        ])
        let firstProcess = ProcessIdentity(pid: 42, startTimeSeconds: 100, startTimeMicroseconds: 1)
        let secondProcess = ProcessIdentity(pid: 42, startTimeSeconds: 200, startTimeMicroseconds: 2)
        let firstTransformer = sharedManager.get(
            withDevice: nil,
            withProcess: firstProcess,
            withDisplay: nil
        )
        let cachedFirstTransformer = sharedManager.get(
            withDevice: nil,
            withProcess: firstProcess,
            withDisplay: nil
        )
        let secondTransformer = sharedManager.get(
            withDevice: nil,
            withProcess: secondProcess,
            withDisplay: nil
        )
        let firstReverseTransformer = try XCTUnwrap(
            (firstTransformer as? [EventTransformer])?
                .compactMap { $0 as? ReverseScrollingTransformer }
                .first
        )
        let cachedFirstReverseTransformer = try XCTUnwrap(
            (cachedFirstTransformer as? [EventTransformer])?
                .compactMap { $0 as? ReverseScrollingTransformer }
                .first
        )
        let secondReverseTransformer = try XCTUnwrap(
            (secondTransformer as? [EventTransformer])?
                .compactMap { $0 as? ReverseScrollingTransformer }
                .first
        )

        XCTAssertIdentical(firstReverseTransformer, cachedFirstReverseTransformer)
        XCTAssertNotIdentical(firstReverseTransformer, secondReverseTransformer)
    }

    func testButtonMappingTransformerRemainsUntilEveryMouseButtonIsReleased() throws {
        let orderedMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(1)), whileHeld: [.mouse(0)]),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [orderedMapping]))
        ])
        let manager = makeManager()

        let initialResolution = try manager.resolve(
            withCGEvent: mouseEvent(type: .leftMouseDown, button: .left),
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        let initialDown = try mouseEvent(type: .leftMouseDown, button: .left)
        _ = initialResolution.transform(initialDown) { _ in }

        let secondDown = try mouseEvent(type: .rightMouseDown, button: .right)
        let secondButtonResolution = manager.resolve(
            withCGEvent: secondDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        _ = secondButtonResolution.transform(secondDown) { _ in }
        let initialTransformer = try buttonMappingTransformer(in: initialResolution)
        XCTAssertTrue(initialTransformer.hasActiveInteraction)
        let wheelEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let wheelResolution = manager.resolve(
            withCGEvent: wheelEvent,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        _ = wheelResolution.transform(wheelEvent) { _ in }

        let firstRelease = try mouseEvent(type: .leftMouseUp, button: .left)
        let firstReleaseResolution = manager.resolve(
            withCGEvent: firstRelease,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        _ = firstReleaseResolution.transform(firstRelease) { _ in }
        XCTAssertTrue(initialTransformer.hasActiveInteraction)

        let finalRelease = try mouseEvent(type: .rightMouseUp, button: .right)
        let finalReleaseResolution = manager.resolve(
            withCGEvent: finalRelease,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        _ = finalReleaseResolution.transform(finalRelease) { _ in }

        XCTAssertIdentical(try buttonMappingTransformer(in: secondButtonResolution), initialTransformer)
        XCTAssertIdentical(try buttonMappingTransformer(in: wheelResolution), initialTransformer)
        XCTAssertIdentical(try buttonMappingTransformer(in: firstReleaseResolution), initialTransformer)
        XCTAssertIdentical(try buttonMappingTransformer(in: finalReleaseResolution), initialTransformer)

        let nextStreamResolution = try manager.resolve(
            withCGEvent: mouseEvent(type: .leftMouseDown, button: .left),
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNotIdentical(try buttonMappingTransformer(in: nextStreamResolution), initialTransformer)
    }

    func testOnlyActiveButtonTransformerDrainsAcrossSchemeBoundary() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                if: [.init(display: "Display A")],
                scrolling: .init(reverse: .init(vertical: true)),
                buttons: .init(mappings: [mapping])
            ),
            Scheme(
                if: [.init(display: "Display B")],
                scrolling: .init(reverse: .init(vertical: false))
            )
        ])
        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))

        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })
        let owner = try buttonMappingTransformer(in: downResolution)
        XCTAssertTrue(owner.hasActiveInteraction)

        let wheel = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let wheelResolution = manager.resolve(
            withCGEvent: wheel,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: wheelResolution), owner)
        let transformedWheel = try XCTUnwrap(wheelResolution.transform(wheel) { _ in })
        XCTAssertEqual(ScrollWheelEventView(transformedWheel).deltaY, 1)
        XCTAssertTrue(owner.hasActiveInteraction)

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), owner)
        XCTAssertNil(releaseResolution.transform(release) { _ in })
        XCTAssertFalse(owner.hasActiveInteraction)

        let nextWheel = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let nextResolution = manager.resolve(
            withCGEvent: nextWheel,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        let nextTransformers = try XCTUnwrap(nextResolution.transformer as? [EventTransformer])
        XCTAssertTrue(nextTransformers.compactMap { $0 as? ButtonMappingTransformer }.isEmpty)
    }

    func testOwnedReleaseUsesOriginalButtonSwapAcrossSchemeBoundary() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(1))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                if: [.init(display: "Display A")],
                buttons: .init(
                    mappings: [mapping],
                    switchPrimaryButtonAndSecondaryButtons: true
                )
            ),
            Scheme(
                if: [.init(display: "Display B")],
                buttons: .init(switchPrimaryButtonAndSecondaryButtons: false)
            )
        ])
        let manager = makeManager()

        let down = try mouseEvent(type: .leftMouseDown, button: .left)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })
        let owner = try buttonMappingTransformer(in: downResolution)
        XCTAssertTrue(owner.hasActiveInteraction)

        let release = try mouseEvent(type: .leftMouseUp, button: .left)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )

        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), owner)
        XCTAssertNil(releaseResolution.transform(release) { _ in })
        XCTAssertFalse(owner.hasActiveInteraction)
    }

    func testPassThroughButtonPairStaysOnOriginalRouteWhileOwnerDrains() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                if: [.init(display: "Display A")],
                buttons: .init(
                    mappings: [mapping],
                    switchPrimaryButtonAndSecondaryButtons: true
                )
            ),
            Scheme(
                if: [.init(display: "Display B")],
                buttons: .init(switchPrimaryButtonAndSecondaryButtons: false)
            )
        ])
        let manager = makeManager()
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))

        let mappedDown = try mouseEvent(type: .otherMouseDown, button: mappedButton)
        let initialResolution = manager.resolve(
            withCGEvent: mappedDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(initialResolution.transform(mappedDown) { _ in })
        let owner = try buttonMappingTransformer(in: initialResolution)

        let passThroughDown = try mouseEvent(type: .leftMouseDown, button: .left)
        let passThroughDownResolution = manager.resolve(
            withCGEvent: passThroughDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        let transformedDown = try XCTUnwrap(passThroughDownResolution.transform(passThroughDown) { _ in })
        XCTAssertEqual(transformedDown.type, .rightMouseDown)
        XCTAssertEqual(MouseEventView(transformedDown).mouseButton, .right)

        let mappedUp = try mouseEvent(type: .otherMouseUp, button: mappedButton)
        let mappedUpResolution = manager.resolve(
            withCGEvent: mappedUp,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNil(mappedUpResolution.transform(mappedUp) { _ in })
        XCTAssertFalse(owner.hasActiveInteraction)

        let passThroughUp = try mouseEvent(type: .leftMouseUp, button: .left)
        let passThroughUpResolution = manager.resolve(
            withCGEvent: passThroughUp,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: passThroughUpResolution), owner)
        let transformedUp = try XCTUnwrap(passThroughUpResolution.transform(passThroughUp) { _ in })
        XCTAssertEqual(transformedUp.type, .rightMouseUp)
        XCTAssertEqual(MouseEventView(transformedUp).mouseButton, .right)

        let nextDown = try mouseEvent(type: .leftMouseDown, button: .left)
        let nextResolution = manager.resolve(
            withCGEvent: nextDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        let transformedNextDown = try XCTUnwrap(nextResolution.transform(nextDown) { _ in })
        XCTAssertEqual(transformedNextDown.type, .leftMouseDown)
        XCTAssertEqual(MouseEventView(transformedNextDown).mouseButton, .left)
    }

    func testPassThroughRoutePinDoesNotRestoreIdleMappingForWheelInput() throws {
        let buttonMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let oldWheelMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .wheel(.up)),
            action: .arg0(.none)
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                if: [.init(display: "Display A")],
                buttons: .init(
                    mappings: [buttonMapping, oldWheelMapping],
                    switchPrimaryButtonAndSecondaryButtons: true
                )
            ),
            Scheme(
                if: [.init(display: "Display B")],
                scrolling: .init(reverse: .init(vertical: true)),
                buttons: .init(switchPrimaryButtonAndSecondaryButtons: false)
            )
        ])
        let manager = makeManager()
        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))

        let mappedDown = try mouseEvent(type: .otherMouseDown, button: mappedButton)
        let initialResolution = manager.resolve(
            withCGEvent: mappedDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(initialResolution.transform(mappedDown) { _ in })
        let owner = try buttonMappingTransformer(in: initialResolution)

        let passThroughDown = try mouseEvent(type: .leftMouseDown, button: .left)
        let passThroughDownResolution = manager.resolve(
            withCGEvent: passThroughDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNotNil(passThroughDownResolution.transform(passThroughDown) { _ in })

        let mappedUp = try mouseEvent(type: .otherMouseUp, button: mappedButton)
        let mappedUpResolution = manager.resolve(
            withCGEvent: mappedUp,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNil(mappedUpResolution.transform(mappedUp) { _ in })
        XCTAssertFalse(owner.hasActiveInteraction)

        let wheel = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let wheelResolution = manager.resolve(
            withCGEvent: wheel,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        let transformedWheel = try XCTUnwrap(wheelResolution.transform(wheel) { _ in })
        XCTAssertEqual(ScrollWheelEventView(transformedWheel).deltaY, -1)

        let passThroughUp = try mouseEvent(type: .leftMouseUp, button: .left)
        let passThroughUpResolution = manager.resolve(
            withCGEvent: passThroughUp,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNotNil(passThroughUpResolution.transform(passThroughUp) { _ in })
    }

    func testGestureAndButtonMappingShareRouteUntilRelease() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        var gesture = Scheme.Buttons.Gesture()
        gesture.enabled = true
        gesture.trigger = .init(button: .mouse(4))
        gesture.threshold = 1000
        gesture.actions = .init(right: .some(.none))
        var buttons = Scheme.Buttons()
        buttons.mappings = [mapping]
        buttons.gesture = gesture
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: buttons)
        ])
        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        XCTAssertFalse(SettingsState.shared.recording)

        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })
        let initialTransformer = try buttonMappingTransformer(in: downResolution)
        XCTAssertEqual(initialTransformer.mappings, [mapping])
        XCTAssertTrue(initialTransformer.hasActiveInteraction)

        let drag = try mouseEvent(type: .otherMouseDragged, button: button)
        drag.setDoubleValueField(.mouseEventDeltaX, value: 10)
        let dragResolution = manager.resolve(
            withCGEvent: drag,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: dragResolution), initialTransformer)
        XCTAssertNil(dragResolution.transform(drag) { _ in })

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), initialTransformer)
        XCTAssertNil(releaseResolution.transform(release) { _ in })
        XCTAssertFalse(initialTransformer.hasActiveInteraction)
    }

    func testDraggedStreamWithoutObservedDownDoesNotCreateInteractionLease() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
            outcomes: .init(shortPress: .arg0(.showDesktop))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()

        let dragResolution = try manager.resolve(
            withCGEvent: mouseEvent(type: .leftMouseDragged, button: .left),
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        let releaseResolution = try manager.resolve(
            withCGEvent: mouseEvent(type: .leftMouseUp, button: .left),
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )

        XCTAssertNotIdentical(
            try buttonMappingTransformer(in: releaseResolution),
            try buttonMappingTransformer(in: dragResolution)
        )
    }

    func testChordFallbackReleaseKeepsDeferredDeliveryAcrossSchemeBoundary() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
            outcomes: .init(shortPress: .arg0(.showDesktop))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()
        var deliveredEventTypes = [CGEventType]()
        let context = EventTransformerContext(device: nil) { deliveredEvent in
            deliveredEventTypes.append(deliveredEvent.type)
        }

        let down = try mouseEvent(type: .leftMouseDown, button: .left)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(try downResolution.transform(down, deferredEventSink: XCTUnwrap(context.deferredEventSink)))

        let drag = try mouseEvent(type: .leftMouseDragged, button: .left)
        drag.setDoubleValueField(.mouseEventDeltaX, value: 20)
        let dragResolution = manager.resolve(
            withCGEvent: drag,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNil(try dragResolution.transform(drag, deferredEventSink: XCTUnwrap(context.deferredEventSink)))

        let release = try mouseEvent(type: .leftMouseUp, button: .left)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNil(try releaseResolution.transform(release, deferredEventSink: XCTUnwrap(context.deferredEventSink)))
        XCTAssertEqual(deliveredEventTypes, [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
    }

    func testShottrSourceApplicationIsBypassed() {
        XCTAssertTrue(EventTransformerManager.shouldBypassSourceApplication("cc.ffitch.shottr"))
    }

    func testHomerowSourceApplicationIsBypassed() {
        XCTAssertTrue(EventTransformerManager.shouldBypassSourceApplication("com.superultra.Homerow"))
    }

    func testUnknownSourceApplicationIsNotBypassed() {
        XCTAssertFalse(EventTransformerManager.shouldBypassSourceApplication("com.example.Unknown"))
    }

    func testEmptySourceApplicationIsNotBypassed() {
        XCTAssertFalse(EventTransformerManager.shouldBypassSourceApplication(""))
    }

    func testOwnedReleaseTakesPriorityOverSourceBypass() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()
        let previousBypassSetting = manager.bypassEventsFromOtherApplications
        manager.bypassEventsFromOtherApplications = true
        defer {
            manager.bypassEventsFromOtherApplications = previousBypassSetting
        }

        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: getpid(),
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )

        XCTAssertIdentical(
            try buttonMappingTransformer(in: releaseResolution),
            try buttonMappingTransformer(in: downResolution)
        )
        XCTAssertNil(releaseResolution.transform(release) { _ in })
    }

    func testSourceBypassIgnoresUnrelatedButtonPairWhileInteractionIsActive() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(
                mappings: [mapping],
                switchPrimaryButtonAndSecondaryButtons: true
            ))
        ])
        let manager = makeManager()
        let previousBypassSetting = manager.bypassEventsFromOtherApplications
        manager.bypassEventsFromOtherApplications = true
        defer {
            manager.bypassEventsFromOtherApplications = previousBypassSetting
        }

        let mappedButton = try XCTUnwrap(CGMouseButton(rawValue: 4))
        let mappedDown = try mouseEvent(type: .otherMouseDown, button: mappedButton)
        let mappedDownResolution = manager.resolve(
            withCGEvent: mappedDown,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        XCTAssertNil(mappedDownResolution.transform(mappedDown) { _ in })
        let owner = try buttonMappingTransformer(in: mappedDownResolution)
        XCTAssertTrue(owner.hasActiveInteraction)

        let unrelatedDown = try mouseEvent(type: .leftMouseDown, button: .left)
        let unrelatedDownResolution = manager.resolve(
            withCGEvent: unrelatedDown,
            withSourcePid: getpid(),
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformedDown = try XCTUnwrap(unrelatedDownResolution.transform(unrelatedDown) { _ in })
        XCTAssertEqual(transformedDown.type, .leftMouseDown)
        XCTAssertEqual(MouseEventView(transformedDown).mouseButton, .left)

        let unrelatedUp = try mouseEvent(type: .leftMouseUp, button: .left)
        let unrelatedUpResolution = manager.resolve(
            withCGEvent: unrelatedUp,
            withSourcePid: getpid(),
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformedUp = try XCTUnwrap(unrelatedUpResolution.transform(unrelatedUp) { _ in })
        XCTAssertEqual(transformedUp.type, .leftMouseUp)
        XCTAssertEqual(MouseEventView(transformedUp).mouseButton, .left)
        XCTAssertTrue(owner.hasActiveInteraction)

        let mappedUp = try mouseEvent(type: .otherMouseUp, button: mappedButton)
        let mappedUpResolution = manager.resolve(
            withCGEvent: mappedUp,
            withSourcePid: getpid(),
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        XCTAssertNil(mappedUpResolution.transform(mappedUp) { _ in })
        XCTAssertFalse(owner.hasActiveInteraction)
    }

    func testLogitechReleaseUsesRouteThatHandledPressAcrossDisplayBoundary() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C3)
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()
        let initialTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ))

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertTrue(initialTransformer.hasActiveInteraction)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: false, display: "Display B")),
            .handled
        )
        XCTAssertFalse(initialTransformer.hasActiveInteraction)

        let latestTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display B"
        ))
        XCTAssertNotIdentical(latestTransformer, initialTransformer)
    }

    func testLogitechAutoScrollKeepsPriorityWhileAnotherMappingIsActive() throws {
        let autoScrollIdentity = LogitechControlIdentity(controlID: 0x00C4)
        let mappingIdentity = LogitechControlIdentity(controlID: 0x00C5)
        var scheme = Scheme(buttons: .init(mappings: [
            .init(
                trigger: .init(input: .button(.logitechControl(mappingIdentity))),
                outcomes: .init(longPress: .arg0(.none))
            )
        ]))
        scheme.buttons.autoScroll.enabled = true
        scheme.buttons.autoScroll.modes = [.hold]
        scheme.buttons.autoScroll.trigger = .init(button: .logitechControl(autoScrollIdentity))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        let route = try XCTUnwrap(manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ) as? [EventTransformer])
        let autoScroll = try XCTUnwrap(route.compactMap { $0 as? AutoScrollTransformer }.first)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(mappingIdentity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(autoScrollIdentity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertFalse(autoScroll.isAutoscrollActive)

        let move = try mouseEvent(
            type: .mouseMoved,
            button: .center,
            location: CGPoint(x: 11, y: 0)
        )
        XCTAssertNotNil(route.transform(move, in: .init(device: nil)))
        XCTAssertTrue(autoScroll.isAutoscrollActive)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(autoScrollIdentity, pressed: false, display: "Display A")),
            .handled
        )
        XCTAssertFalse(autoScroll.isAutoscrollActive)

        XCTAssertTrue(manager.cancelLogitechControlInteraction(
            logitech(mappingIdentity, pressed: false, display: "Display A")
        ))
    }

    func testCachedRoutesFollowTheSharedAutoScrollTransformer() throws {
        func scheme(display: String, reverse: Bool) -> Scheme {
            var scheme = Scheme(if: [.init(display: display)])
            scheme.buttons.autoScroll.enabled = true
            scheme.buttons.autoScroll.modes = [.hold]
            scheme.buttons.autoScroll.trigger = .init(button: .mouse(2))
            scheme.buttons.autoScroll.reverse = reverse
            return scheme
        }
        ConfigurationState.shared.configuration = .init(schemes: [
            scheme(display: "Display A", reverse: true),
            scheme(display: "Display B", reverse: false)
        ])
        let manager = makeManager()
        func route(_ display: String) throws -> [EventTransformer] {
            try XCTUnwrap(manager.get(withDevice: nil, withPid: nil, withDisplay: display) as? [EventTransformer])
        }
        func autoScroll(_ display: String) throws -> AutoScrollTransformer {
            try XCTUnwrap(route(display).compactMap { $0 as? AutoScrollTransformer }.first)
        }

        // Display B replaces the shared transformer, so Display A's cached one is stale.
        let staleA = try autoScroll("Display A")
        XCTAssertNotIdentical(try autoScroll("Display B"), staleA)
        let currentA = try autoScroll("Display A")
        XCTAssertNotIdentical(currentA, staleA)
        XCTAssertIdentical(try autoScroll("Display A"), currentA)

        let routeA = try route("Display A")
        XCTAssertNil(try routeA.transform(
            mouseEvent(type: .otherMouseDown, button: .center),
            in: .init(device: nil)
        ))
        _ = try routeA.transform(
            mouseEvent(type: .otherMouseDragged, button: .center, location: CGPoint(x: 40, y: 0)),
            in: .init(device: nil)
        )
        XCTAssertTrue(currentA.isAutoscrollActive)

        // The session keeps receiving events after the pointer enters Display B.
        XCTAssertIdentical(try autoScroll("Display B"), currentA)

        _ = try route("Display B").transform(
            mouseEvent(type: .otherMouseUp, button: .center, location: CGPoint(x: 40, y: 0)),
            in: .init(device: nil)
        )
        XCTAssertFalse(currentA.isAutoscrollActive)

        // Once the session ends, Display B gets its own configuration back.
        XCTAssertNotIdentical(try autoScroll("Display B"), currentA)
    }

    func testCancelingLostLogitechControlStopsAutoScrollWithoutMappingOwner() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C4)
        var scheme = Scheme()
        scheme.buttons.autoScroll.enabled = true
        scheme.buttons.autoScroll.modes = [.hold]
        scheme.buttons.autoScroll.trigger = .init(button: .logitechControl(identity))
        ConfigurationState.shared.configuration = .init(schemes: [scheme])
        let manager = makeManager()
        let route = try XCTUnwrap(manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ) as? [EventTransformer])
        let autoScroll = try XCTUnwrap(route.compactMap { $0 as? AutoScrollTransformer }.first)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertFalse(autoScroll.isAutoscrollActive)

        let move = try mouseEvent(
            type: .mouseMoved,
            button: .center,
            location: CGPoint(x: 11, y: 0)
        )
        XCTAssertNotNil(route.transform(move, in: .init(device: nil)))
        XCTAssertTrue(autoScroll.isAutoscrollActive)

        XCTAssertTrue(manager.cancelLogitechControlInteraction(
            logitech(identity, pressed: false, display: "Display A")
        ))
        XCTAssertFalse(autoScroll.isAutoscrollActive)
    }

    func testLogitechHeldPrefixAndMouseTriggerShareInteractionRoute() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C3)
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(
                input: .button(.mouse(4)),
                whileHeld: [.logitechControl(identity)]
            ),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        let initialTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ))

        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: downResolution), initialTransformer)
        XCTAssertNil(downResolution.transform(down) { _ in })

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), initialTransformer)
        XCTAssertNil(releaseResolution.transform(release) { _ in })
        XCTAssertTrue(initialTransformer.hasActiveInteraction)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: false, display: "Display B")),
            .handled
        )
        XCTAssertFalse(initialTransformer.hasActiveInteraction)
    }

    func testMouseHeldPrefixAndLogitechTriggerShareInteractionRoute() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C3)
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(
                input: .button(.logitechControl(identity)),
                whileHeld: [.mouse(4)]
            ),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))

        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })
        let initialTransformer = try buttonMappingTransformer(in: downResolution)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display B")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertTrue(initialTransformer.hasActiveInteraction)
        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: false, display: "Display B")),
            .handled
        )
        XCTAssertTrue(initialTransformer.hasActiveInteraction)

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), initialTransformer)
        XCTAssertNil(releaseResolution.transform(release) { _ in })
        XCTAssertFalse(initialTransformer.hasActiveInteraction)
    }

    func testConfigurationReloadLetsMouseInteractionDrainBeforeUsingNewMapping() throws {
        let originalMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [originalMapping]))
        ])
        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))
        var replayedEvents = [CGEventType]()

        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { replayedEvents.append($0.type) })
        let originalTransformer = try buttonMappingTransformer(in: downResolution)
        XCTAssertTrue(originalTransformer.hasActiveInteraction)

        let intermediateMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(5))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [intermediateMapping]))
        ])
        let latestMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(6))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [latestMapping]))
        ])
        XCTAssertTrue(originalTransformer.hasActiveInteraction)
        XCTAssertTrue(replayedEvents.isEmpty)

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertIdentical(try buttonMappingTransformer(in: releaseResolution), originalTransformer)
        XCTAssertNil(releaseResolution.transform(release) { replayedEvents.append($0.type) })
        XCTAssertFalse(originalTransformer.hasActiveInteraction)
        XCTAssertTrue(replayedEvents.isEmpty)

        let updatedTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display B"
        ))
        XCTAssertNotIdentical(updatedTransformer, originalTransformer)
        XCTAssertEqual(updatedTransformer.mappings, [latestMapping])
    }

    func testConfigurationReloadLetsLogitechInteractionDrain() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C3)
        let originalMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [originalMapping]))
        ])
        let manager = makeManager()
        let originalTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ))

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        XCTAssertTrue(originalTransformer.hasActiveInteraction)

        let updatedMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(5))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [updatedMapping]))
        ])
        XCTAssertTrue(originalTransformer.hasActiveInteraction)

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: false, display: "Display B")),
            .handled
        )
        XCTAssertFalse(originalTransformer.hasActiveInteraction)

        let updatedTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display B"
        ))
        XCTAssertNotIdentical(updatedTransformer, originalTransformer)
        XCTAssertEqual(updatedTransformer.mappings, [updatedMapping])
    }

    func testCancelingLostLogitechControlDrainsRetiredTransformerWithoutShortPress() throws {
        let identity = LogitechControlIdentity(controlID: 0x00C3)
        let originalMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [originalMapping]))
        ])
        let manager = makeManager()

        XCTAssertEqual(
            manager.handleLogitechControlEvent(logitech(identity, pressed: true, display: "Display A")),
            .handledDeferringSyntheticFallback
        )
        let originalTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display A"
        ))
        XCTAssertTrue(originalTransformer.hasActiveInteraction)

        let updatedMapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(5))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [updatedMapping]))
        ])

        XCTAssertTrue(manager.cancelLogitechControlInteraction(
            logitech(identity, pressed: false, display: "Display B")
        ))
        XCTAssertFalse(originalTransformer.hasActiveInteraction)

        let updatedTransformer = try buttonMappingTransformer(in: manager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: "Display B"
        ))
        XCTAssertNotIdentical(updatedTransformer, originalTransformer)
        XCTAssertEqual(updatedTransformer.mappings, [updatedMapping])
    }

    func testRestartForcesActiveInteractionToReset() throws {
        let mapping = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [mapping]))
        ])
        let manager = makeManager()
        let button = try XCTUnwrap(CGMouseButton(rawValue: 4))

        let down = try mouseEvent(type: .otherMouseDown, button: button)
        let downResolution = manager.resolve(
            withCGEvent: down,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display A"
        )
        XCTAssertNil(downResolution.transform(down) { _ in })
        let originalTransformer = try buttonMappingTransformer(in: downResolution)
        XCTAssertTrue(originalTransformer.hasActiveInteraction)

        manager.resetForRestart()
        XCTAssertFalse(originalTransformer.hasActiveInteraction)

        let release = try mouseEvent(type: .otherMouseUp, button: button)
        let releaseResolution = manager.resolve(
            withCGEvent: release,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: "Display B"
        )
        XCTAssertNotIdentical(try buttonMappingTransformer(in: releaseResolution), originalTransformer)
        XCTAssertNotNil(releaseResolution.transform(release) { _ in })
    }

    func testSyntheticSmoothedEventStillGetsModifierActions() throws {
        let modifiers = Scheme.Scrolling.Modifiers(option: .changeSpeed(scale: 2))
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(
                    reverse: .init(vertical: true),
                    acceleration: .init(vertical: 2),
                    smoothed: .init(vertical: .init(enabled: true, preset: .smooth)),
                    modifiers: .init(vertical: modifiers)
                )
            )
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.continuous = true
        view.deltaYPt = 12
        view.deltaYFixedPt = 12
        event.flags = [.maskAlternate]
        event.isLinearMouseSyntheticEvent = true

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformedEvent = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        let transformedView = ScrollWheelEventView(transformedEvent)

        XCTAssertEqual(transformedView.deltaYPt, 24, accuracy: 0.001)
        XCTAssertEqual(transformedView.deltaYFixedPt, 24, accuracy: 0.001)
        XCTAssertEqual(transformedEvent.flags, [])
    }

    func testDisabledSmoothedConfigurationFallsBackToLegacyScrolling() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(scrolling: .init(
                smoothed: .init(vertical: .init(enabled: true, preset: .smooth))
            )),
            Scheme(scrolling: .init(
                distance: .init(vertical: .line(3)),
                smoothed: .init(vertical: .init(enabled: false))
            ))
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformedEvent = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        let view = ScrollWheelEventView(transformedEvent)

        XCTAssertEqual(view.deltaY, 3)
        XCTAssertNil(view.scrollPhase)
        XCTAssertEqual(view.momentumPhase, .none)
    }

    func testContinuousTrackpadEventStillGetsReverseScrollingWhenSmoothedExists() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(
                    reverse: .init(vertical: true),
                    smoothed: .init(vertical: .init(enabled: true, preset: .easeInOut))
                )
            )
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.continuous = true
        view.deltaYPt = 12
        view.deltaYFixedPt = 12
        view.scrollPhase = .began

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformedEvent = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        let transformedView = ScrollWheelEventView(transformedEvent)

        XCTAssertEqual(transformedView.deltaYPt, 0, accuracy: 0.001)
        XCTAssertLessThan(transformedView.deltaYFixedPt, 0)
        XCTAssertGreaterThan(transformedView.deltaYFixedPt, -12)
        XCTAssertEqual(transformedView.scrollPhase, .began)
    }

    func testUnifiedButtonMappingTransformerReceivesUniversalBackForwardSetting() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(
                mappings: [.init(scroll: .left, action: .arg0(.mouseButtonBack))],
                universalBackForward: .both
            ))
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 1,
            wheel3: 0
        ))

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let buttonMappingTransformer = try XCTUnwrap(
            (transformer as? [EventTransformer])?
                .compactMap { $0 as? ButtonMappingTransformer }
                .first
        )

        XCTAssertEqual(buttonMappingTransformer.universalBackForward, .both)
    }

    func testSmoothedScrollingRoutesScrollButtonMappingsBeforeSmoothing() throws {
        let scrollMapping = Scheme.Buttons.Mapping(scroll: .up, control: true, action: .arg0(.none))
        let buttonMapping = Scheme.Buttons.Mapping(button: .mouse(4), action: .arg0(.none))
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(smoothed: .init(vertical: .init(enabled: true, preset: .smooth))),
                buttons: .init(mappings: [scrollMapping, buttonMapping], universalBackForward: .both)
            )
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = [.maskControl]

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let transformers = try XCTUnwrap(transformer as? [EventTransformer])
        let smoothedIndex = try XCTUnwrap(transformers.firstIndex { $0 is SmoothedScrollingTransformer })
        let indexedButtonMappingTransformers = transformers.enumerated().compactMap { index, transformer in
            (transformer as? ButtonMappingTransformer).map { (index, $0) }
        }
        let (mappingIndex, mappingTransformer) = try XCTUnwrap(indexedButtonMappingTransformers.first)

        XCTAssertEqual(indexedButtonMappingTransformers.count, 1)
        XCTAssertLessThan(mappingIndex, smoothedIndex)
        XCTAssertEqual(mappingTransformer.mappings.count, 2)
        XCTAssertTrue(mappingTransformer.mappings.allSatisfy(\.isStructured))
        XCTAssertEqual(mappingTransformer.universalBackForward, .both)
    }

    func testLegacyAndStructuredMappingsUseOneUnifiedTransformer() throws {
        let structured = Scheme.Buttons.Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let legacyButton = Scheme.Buttons.Mapping(button: .mouse(5), action: .arg0(.none))
        let legacyWheel = Scheme.Buttons.Mapping(scroll: .up, action: .arg0(.none))
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(buttons: .init(mappings: [structured, legacyButton, legacyWheel]))
        ])

        let transformers = try XCTUnwrap(sharedManager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])

        let mappingTransformers = transformers.compactMap { $0 as? ButtonMappingTransformer }
        let mappingTransformer = try XCTUnwrap(mappingTransformers.first)
        XCTAssertEqual(mappingTransformers.count, 1)
        XCTAssertEqual(mappingTransformer.mappings.count, 3)
        XCTAssertTrue(mappingTransformer.mappings.allSatisfy(\.isStructured))
    }

    func testStructuredWheelRecognizerRunsBeforeSmoothedScrolling() throws {
        let structuredWheel = Scheme.Buttons.Mapping(
            trigger: .init(input: .wheel(.up)),
            action: .arg0(.none)
        )
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(smoothed: .init(vertical: .init(enabled: true, preset: .smooth))),
                buttons: .init(mappings: [structuredWheel])
            )
        ])

        let transformers = try XCTUnwrap(sharedManager.get(
            withDevice: nil,
            withPid: nil,
            withDisplay: nil
        ) as? [EventTransformer])
        let mappingIndex = try XCTUnwrap(transformers.firstIndex { $0 is ButtonMappingTransformer })
        let smoothingIndex = try XCTUnwrap(transformers.firstIndex { $0 is SmoothedScrollingTransformer })

        XCTAssertLessThan(mappingIndex, smoothingIndex)
    }

    func testAllButtonMappingsUseUnifiedPipelineWithoutSmoothing() throws {
        let scrollMapping = Scheme.Buttons.Mapping(scroll: .up, control: true, action: .arg0(.none))
        let buttonMapping = Scheme.Buttons.Mapping(button: .mouse(4), action: .arg0(.none))
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                buttons: .init(mappings: [scrollMapping, buttonMapping], universalBackForward: .both)
            )
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = [.maskControl]

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )
        let buttonMappingTransformers = try XCTUnwrap(transformer as? [EventTransformer])
            .compactMap { $0 as? ButtonMappingTransformer }
        let buttonMappingTransformer = try XCTUnwrap(buttonMappingTransformers.first)

        XCTAssertEqual(buttonMappingTransformers.count, 1)
        XCTAssertEqual(buttonMappingTransformer.mappings.count, 2)
        XCTAssertTrue(buttonMappingTransformer.mappings.allSatisfy(\.isStructured))
        XCTAssertEqual(buttonMappingTransformer.universalBackForward, .both)
    }

    func testSmoothedScrollingDoesNotApplyScrollButtonMappingsToSyntheticEvents() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(smoothed: .init(vertical: .init(enabled: true, preset: .smooth))),
                buttons: .init(mappings: [
                    .init(scroll: .up, control: true, action: .arg0(.none))
                ])
            )
        ])

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 12
        view.deltaYFixedPt = 12
        event.flags = [.maskControl]
        event.isLinearMouseSyntheticEvent = true

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )

        XCTAssertNotNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
    }

    func testScrollButtonRecordingUsesReversedDirectionBeforeSmoothing() throws {
        ConfigurationState.shared.configuration = .init(schemes: [
            Scheme(
                scrolling: .init(
                    reverse: .init(vertical: true),
                    smoothed: .init(vertical: .init(enabled: true, preset: .smooth)),
                    modifiers: .init(vertical: .init(command: .preventDefault))
                )
            )
        ])
        let recordingSessionID = UUID()
        SettingsState.shared.beginButtonMappingRecording(sessionID: recordingSessionID)

        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = [.maskCommand]

        let transformer = sharedManager.get(
            withCGEvent: event,
            withSourcePid: nil,
            withTargetPid: nil,
            withMouseLocationPid: nil,
            withDisplay: nil
        )

        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))

        let recordedExpectation = expectation(description: "Recorded transformed scroll mapping")
        DispatchQueue.main.async {
            let recordedEvent = SettingsState.shared.recordedButtonMappingEvent
            XCTAssertEqual(recordedEvent?.recordingSessionID, recordingSessionID)
            XCTAssertNil(recordedEvent?.button)
            XCTAssertEqual(recordedEvent?.scroll, .down)
            XCTAssertEqual(recordedEvent?.modifierFlags, [.maskCommand])
            recordedExpectation.fulfill()
        }
        wait(for: [recordedExpectation], timeout: 1)
    }

    func testEndingStaleButtonMappingRecordingSessionDoesNotStopCurrentSession() {
        let staleSessionID = UUID()
        let currentSessionID = UUID()

        SettingsState.shared.beginButtonMappingRecording(sessionID: staleSessionID)
        SettingsState.shared.beginButtonMappingRecording(sessionID: currentSessionID)
        SettingsState.shared.endButtonMappingRecording(sessionID: staleSessionID)

        XCTAssertTrue(SettingsState.shared.recording)
        XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSessionID, currentSessionID)

        SettingsState.shared.endButtonMappingRecording(sessionID: currentSessionID)

        XCTAssertFalse(SettingsState.shared.recording)
        XCTAssertNil(SettingsState.shared.buttonMappingRecordingSessionID)
    }

    func testVirtualButtonPreparationIsPartOfButtonMappingRecordingSession() {
        let recordingSessionID = UUID()
        let deviceID: Int32 = 42

        SettingsState.shared.beginButtonMappingRecording(
            sessionID: recordingSessionID,
            pendingVirtualButtonDeviceIDs: [deviceID]
        )

        XCTAssertTrue(SettingsState.shared.recording)
        XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSessionID, recordingSessionID)
        XCTAssertTrue(SettingsState.shared.isPreparingVirtualButtonRecording)

        SettingsState.shared.finishVirtualButtonRecordingPreparation(
            for: deviceID,
            sessionID: recordingSessionID
        )

        XCTAssertTrue(SettingsState.shared.recording)
        XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSessionID, recordingSessionID)
        XCTAssertFalse(SettingsState.shared.isPreparingVirtualButtonRecording)
    }

    func testFinishingCompletedVirtualButtonPreparationDoesNotRepublishSession() {
        let recordingSessionID = UUID()
        let deviceID: Int32 = 42
        var publishedSessions = [SettingsState.ButtonMappingRecordingSession?]()

        SettingsState.shared.beginButtonMappingRecording(
            sessionID: recordingSessionID,
            pendingVirtualButtonDeviceIDs: [deviceID]
        )

        let cancellable = SettingsState.shared
            .$buttonMappingRecordingSession
            .dropFirst()
            .sink { session in
                publishedSessions.append(session)
            }

        SettingsState.shared.finishVirtualButtonRecordingPreparation(
            for: deviceID,
            sessionID: recordingSessionID
        )
        SettingsState.shared.finishVirtualButtonRecordingPreparation(
            for: deviceID,
            sessionID: recordingSessionID
        )

        XCTAssertEqual(publishedSessions.count, 1)
        XCTAssertEqual(publishedSessions.first??.pendingVirtualButtonDeviceIDs, [])

        cancellable.cancel()
    }

    func testEndingPreviousRecordingSessionDuringNewSessionPublishDoesNotClearNewSession() {
        let previousSessionID = UUID()
        let currentSessionID = UUID()
        var publishedSessionIDs = [UUID?]()

        SettingsState.shared.beginButtonMappingRecording(sessionID: previousSessionID)

        let cancellable = SettingsState.shared
            .$buttonMappingRecordingSession
            .dropFirst()
            .sink { session in
                publishedSessionIDs.append(session?.id)

                guard session?.id == currentSessionID else {
                    return
                }

                SettingsState.shared.endButtonMappingRecording(sessionID: previousSessionID)
            }

        SettingsState.shared.beginButtonMappingRecording(sessionID: currentSessionID)

        XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSessionID, currentSessionID)
        XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSession?.id, currentSessionID)
        XCTAssertEqual(publishedSessionIDs, [currentSessionID])

        cancellable.cancel()
    }

    func testHighResolutionScrollRecordingRequiresHalfDetent() throws {
        try checkHighResolutionScrollRecording()
    }

    func testHighResolutionScrollRecordingDiscardsMovementOnReversal() throws {
        try checkHighResolutionScrollRecording(change: { event in
            let view = ScrollWheelEventView(event)
            view.deltaY = -1
            view.deltaYFixedPt = -0.125
            view.deltaYPt = -1.25
        }, expected: .down)
    }

    func testHighResolutionScrollRecordingDiscardsMovementOnNewSession() throws {
        try checkHighResolutionScrollRecording { _ in
            SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())
        }
    }

    func testHighResolutionScrollRecordingDiscardsMovementOnModifierChange() throws {
        try checkHighResolutionScrollRecording { $0.flags = .maskShift }
    }

    func testHighResolutionScrollRecordingDiscardsMovementAfterPause() throws {
        try checkHighResolutionScrollRecording(pause: true)
    }

    private func checkHighResolutionScrollRecording(
        change: ((CGEvent) -> Void)? = nil,
        expected: Scheme.Buttons.Mapping.ScrollDirection = .up,
        pause: Bool = false
    ) throws {
        var time: UInt64 = 0
        let transformer = ButtonMappingScrollRecordingTransformer(
            highResolutionWheelMultiplier: { _ in 8 },
            now: { time }
        )
        SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.deltaYFixedPt = 0.125
        view.deltaYPt = 1.25
        let context = EventTransformerContext(device: nil)

        func assertRecorded(_ direction: Scheme.Buttons.Mapping.ScrollDirection?) {
            let drained = expectation(description: "Recording events delivered")
            DispatchQueue.main.async {
                XCTAssertEqual(SettingsState.shared.recordedButtonMappingEvent?.scroll, direction)
                drained.fulfill()
            }
            wait(for: [drained], timeout: 1)
        }

        if change != nil || pause {
            for _ in 0 ..< 3 {
                XCTAssertNil(transformer.transform(event, in: context))
            }
            assertRecorded(nil)
            change?(event)
            if pause {
                time = 1_000_000_001
            }
        }
        for _ in 0 ..< 3 {
            XCTAssertNil(transformer.transform(event, in: context))
        }
        assertRecorded(nil)
        XCTAssertNil(transformer.transform(event, in: context))
        assertRecorded(expected)
        SettingsState.shared.recordedButtonMappingEvent = nil
        for _ in 0 ..< 7 {
            XCTAssertNil(transformer.transform(event, in: context))
        }
        assertRecorded(nil)
        XCTAssertNil(transformer.transform(event, in: context))
        assertRecorded(expected)
    }

    func testScrollButtonRecordingIgnoresStaleAsyncEventAfterSessionChanges() throws {
        let staleSessionID = UUID()
        let currentSessionID = UUID()
        let transformer = ButtonMappingScrollRecordingTransformer()
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))

        SettingsState.shared.beginButtonMappingRecording(sessionID: staleSessionID)
        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
        SettingsState.shared.endButtonMappingRecording(sessionID: staleSessionID)
        SettingsState.shared.beginButtonMappingRecording(sessionID: currentSessionID)

        let staleEventExpectation = expectation(description: "Stale scroll recording is ignored")
        DispatchQueue.main.async {
            XCTAssertNil(SettingsState.shared.recordedButtonMappingEvent)
            XCTAssertEqual(SettingsState.shared.buttonMappingRecordingSessionID, currentSessionID)
            staleEventExpectation.fulfill()
        }
        wait(for: [staleEventExpectation], timeout: 1)
    }

    private func buttonMappingTransformer(
        in resolution: EventTransformerResolution
    ) throws -> ButtonMappingTransformer {
        try buttonMappingTransformer(in: resolution.transformer)
    }

    private func buttonMappingTransformer(
        in transformer: EventTransformer
    ) throws -> ButtonMappingTransformer {
        try XCTUnwrap(
            (transformer as? [EventTransformer])?
                .compactMap { $0 as? ButtonMappingTransformer }
                .first
        )
    }

    private func logitech(
        _ identity: LogitechControlIdentity,
        pressed: Bool,
        display: String
    ) -> LogitechEventContext {
        .init(
            device: nil,
            pid: nil,
            display: display,
            mouseLocation: .zero,
            controlIdentity: identity,
            isPressed: pressed,
            modifierFlags: []
        )
    }

    private func mouseEvent(
        type: CGEventType,
        button: CGMouseButton,
        location: CGPoint = .zero
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: location,
            mouseButton: button
        ))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        return event
    }
}
