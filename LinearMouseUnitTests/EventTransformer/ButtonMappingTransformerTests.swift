// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import KeyKit
@testable import LinearMouse
import XCTest

private final class ButtonMappingTestTimerScheduler {
    private final class ScheduledTimer {
        var deadline: UInt64
        var handler: () -> Void
        var active = true

        init(deadline: UInt64, handler: @escaping () -> Void) {
            self.deadline = deadline
            self.handler = handler
        }
    }

    private var timers = [ScheduledTimer]()
    private(set) var now: UInt64 = 0

    func schedule(
        interval: TimeInterval,
        handler: @escaping () -> Void
    ) -> ButtonMappingTransformer.TimerToken {
        let timer = ScheduledTimer(
            deadline: now + UInt64(interval * 1_000_000_000),
            handler: handler
        )
        timers.append(timer)
        return .init {
            timer.active = false
        }
    }

    func advance(to timestamp: UInt64) {
        while let timer = timers
            .filter(\.active)
            .filter({ $0.deadline <= timestamp })
            .min(by: { $0.deadline < $1.deadline }) {
            now = timer.deadline
            timer.active = false
            timer.handler()
        }
        now = timestamp
    }
}

private final class ButtonMappingTestKeySimulator: KeySimulating {
    enum Event: Equatable {
        case down([Key])
        case up([Key])
        case press([Key])
        case reset
    }

    private(set) var events = [Event]()
    var heldModifierFlags = CGEventFlags()

    func down(keys: [Key], tap _: CGEventTapLocation?) throws {
        events.append(.down(keys))
    }

    func up(keys: [Key], tap _: CGEventTapLocation?) throws {
        events.append(.up(keys))
    }

    func press(keys: [Key], tap _: CGEventTapLocation?) throws {
        events.append(.press(keys))
    }

    func press(keys: [Key], modifierFlags _: CGEventFlags, tap _: CGEventTapLocation?) throws {
        events.append(.press(keys))
    }

    func press(
        keys: [Key],
        modifierFlags _: CGEventFlags,
        restoringModifierFlags _: CGEventFlags,
        tap _: CGEventTapLocation?
    ) throws {
        events.append(.press(keys))
    }

    func reset() {
        events.append(.reset)
    }

    func press(
        keyCode _: CGKeyCode,
        modifierFlags _: CGEventFlags,
        restoringModifierFlags _: CGEventFlags,
        tap _: CGEventTapLocation?
    ) throws {
        XCTFail("Button mappings should send configured keys, not resolved zoom shortcuts")
    }

    func modifiedCGEventFlags(of event: CGEvent) -> CGEventFlags? {
        heldModifierFlags.isEmpty ? nil : event.flags.union(heldModifierFlags)
    }
}

final class ButtonMappingTransformerTests: XCTestCase {
    private typealias Mapping = Scheme.Buttons.Mapping

    override func setUp() {
        super.setUp()
        SettingsState.shared.endButtonMappingRecording()
    }

    override func tearDown() {
        SettingsState.shared.endButtonMappingRecording()
        super.tearDown()
    }

    func testHIDSideButtonReportsExecuteMappingsWithAndWithoutOption() throws {
        for button in 3 ... 4 {
            for flags: CGEventFlags in [[], .maskAlternate] {
                let scheduler = ButtonMappingTestTimerScheduler()
                let simulator = ButtonMappingTestKeySimulator()
                let transformer = makeTransformer(
                    mappings: [
                        Mapping(
                            trigger: .init(
                                input: .button(.mouse(button)),
                                modifiers: flags.isEmpty ? nil : [.option]
                            ),
                            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                        )
                    ],
                    scheduler: scheduler,
                    keySimulator: simulator
                )
                var events = [CGEvent]()
                let handler = GenericSideButtonHandler { button, down in
                    if let event = SyntheticMouseButtonEventEmitter.makeEvent(
                        button: button, down: down, location: .zero, flags: flags, isHIDButton: true
                    ) {
                        events.append(event)
                    }
                }
                let pressedState = UInt8(1 << button)
                handler.handleReport(.init(report: Data([1, pressedState]), lastButtonStates: 0)) { _ in }
                handler.handleReport(.init(report: Data([1, 0]), lastButtonStates: pressedState)) { _ in }
                XCTAssertEqual(events.count, 2)
                for event in events {
                    XCTAssertTrue(event.isLinearMouseSyntheticEvent)
                    XCTAssertTrue(event.isLinearMouseHIDButtonEvent)
                    XCTAssertEqual(event.flags, flags)
                    XCTAssertNil(try transformer.transform(event, in: .init(device: nil)))
                    scheduler.advance(to: scheduler.now + 100_000_000)
                }
                assertScrollKeyEvents(simulator, equal: [.press([.a])])
                XCTAssertFalse(transformer.hasActiveInteraction)
            }
        }
    }

    func testHIDButtonFallbackIsReplayedWithoutRemapping() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [buttonMapping(long: .arg0(.none))],
            scheduler: scheduler
        ) { replayed.append($0) }

        for down in [true, false] {
            let event = try XCTUnwrap(SyntheticMouseButtonEventEmitter.makeEvent(
                button: 4, down: down, location: .zero, flags: [], isHIDButton: true
            ))
            XCTAssertNil(try transformer.transform(event, in: .init(device: nil)))
            scheduler.advance(to: scheduler.now + 100_000_000)
        }
        XCTAssertEqual(replayed.map(\.type), [.otherMouseDown, .otherMouseUp])
        for event in replayed {
            XCTAssertTrue(event.isLinearMouseSyntheticEvent)
            XCTAssertFalse(event.isLinearMouseHIDButtonEvent)
            XCTAssertNotNil(try transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testSyntheticFallbackButtonsStillBypassMappings() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [buttonMapping(short: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: simulator
        )
        for down in [true, false] {
            let event = try XCTUnwrap(SyntheticMouseButtonEventEmitter.makeEvent(
                button: 4, down: down, location: .zero, flags: [], isHIDButton: false
            ))
            XCTAssertTrue(event.isLinearMouseSyntheticEvent)
            XCTAssertFalse(event.isLinearMouseHIDButtonEvent)
            XCTAssertNotNil(try transformer.transform(event, in: .init(device: nil)))
            scheduler.advance(to: scheduler.now + 100_000_000)
        }
        XCTAssertTrue(simulator.events.isEmpty)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testHeldModifierFlagsReachMouseEventsAndScrollMappings() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        simulator.heldModifierFlags = .maskShift
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .wheel(.up), modifiers: [.shift]),
                    action: .arg1(.keyPress([.a]))
                )
            ],
            scheduler: scheduler,
            keySimulator: simulator
        )

        let click = try buttonEvent(button: 4, pressed: true)
        click.flags = .maskCommand
        XCTAssertNotNil(try transformer.transform(click, in: .init(device: nil)))
        XCTAssertTrue(click.flags.contains([.maskCommand, .maskShift]))

        let scroll = try scrollEvent(vertical: 1)
        XCTAssertNil(try transformer.transform(scroll, in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testModifierChangesClearPartialWheelMovementBeforeModifiersReturn() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = ButtonMappingTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.up)), action: .arg1(.keyPress([.a])))],
            scheduleTimer: scheduler.schedule,
            monotonicClock: { scheduler.now },
            keySimulator: simulator,
            highResolutionWheelMultiplier: { _ in 8 },
            warpPointer: { _ in },
            eventSink: { _ in },
            syntheticClickEventSink: { _ in }
        )
        let context = EventTransformerContext(device: nil)
        let partial = try scrollEvent(vertical: 1)
        ScrollWheelEventView(partial).deltaYFixedPt = 0.375
        XCTAssertNil(transformer.transform(partial, in: context))
        assertScrollKeyEvents(simulator, equal: [])

        let modifiers = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true))
        modifiers.type = .flagsChanged
        modifiers.flags = .maskShift
        XCTAssertNotNil(transformer.transform(modifiers, in: context))
        modifiers.flags = []
        XCTAssertNotNil(transformer.transform(modifiers, in: context))

        let next = try scrollEvent(vertical: 1)
        ScrollWheelEventView(next).deltaYFixedPt = 0.125
        XCTAssertNil(transformer.transform(next, in: context))
        assertScrollKeyEvents(simulator, equal: [])
    }

    func testDelayedDeadlineReleasesAnchorBeforeForwardingMovement() throws {
        let mappings: [Mapping] = [
            .init(
                trigger: .init(input: .button(.mouse(1)), simultaneous: [.mouse(4)]),
                outcomes: .init(swipe: .init(right: .arg0(.none)))
            ),
            .init(
                trigger: .init(input: .button(.mouse(1))),
                outcomes: .init(longPress: .arg0(.none), swipe: .init(right: .arg0(.none)))
            )
        ]
        for mapping in mappings {
            var now: UInt64 = 0
            var warped = [CGPoint]()
            let transformer = ButtonMappingTransformer(
                mappings: [mapping],
                // Retain the deadline without firing its timer callback.
                policy: .configured(by: .init(lockPointer: true)),
                scheduleTimer: { _, _ in .init {} },
                monotonicClock: { now },
                warpPointer: { warped.append($0) },
                eventSink: { _ in },
                syntheticClickEventSink: { _ in }
            )
            let down = try buttonEvent(button: 1, pressed: true)
            down.location = CGPoint(x: 100, y: 100)
            XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
            now = ms(600)
            let movement = try mouseMovedEvent(deltaX: 5)
            let location = CGPoint(x: 300, y: 200)
            movement.location = location
            XCTAssertNotNil(transformer.transform(movement, in: .init(device: nil)))
            XCTAssertEqual(movement.location, location)
            XCTAssertEqual(movement.getDoubleValueField(.mouseEventDeltaX), 5)
            XCTAssertTrue(warped.isEmpty)
        }
    }

    func testNewSwipeAfterExpiredChordUsesNewButtonLocation() throws {
        var now: UInt64 = 0
        var warped = [CGPoint]()
        let transformer = ButtonMappingTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1)), simultaneous: [.mouse(4)]),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                ),
                .init(
                    trigger: .init(input: .button(.mouse(5))),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                )
            ],
            policy: .configured(by: .init(lockPointer: true)),
            scheduleTimer: { _, _ in .init {} },
            monotonicClock: { now },
            warpPointer: { warped.append($0) },
            eventSink: { _ in },
            syntheticClickEventSink: { _ in }
        )
        let first = try buttonEvent(button: 1, pressed: true)
        first.location = CGPoint(x: 100, y: 100)
        _ = transformer.transform(first, in: .init(device: nil))
        now = ms(100)
        let next = try buttonEvent(button: 5, pressed: true)
        let location = CGPoint(x: 300, y: 200)
        next.location = location
        XCTAssertNil(transformer.transform(next, in: .init(device: nil)))
        XCTAssertEqual(next.location, location)
        XCTAssertNil(try transformer.transform(draggedEvent(button: 5, deltaX: 5), in: .init(device: nil)))
        XCTAssertEqual(warped, [location])
    }

    func testLockedAndUnlockedSwipesRecognizeIdenticalDeltasAtTheSameEvent() throws {
        for lockPointer in [false, true] {
            for usesMouseMoved in [false, true] {
                let scheduler = ButtonMappingTestTimerScheduler()
                let simulator = ButtonMappingTestKeySimulator()
                var warped = [CGPoint]()
                let transformer = makeTransformer(
                    mappings: [
                        .init(
                            trigger: .init(input: .button(.mouse(1))),
                            outcomes: .init(swipe: .init(right: .arg1(.keyPress([.a]))))
                        )
                    ],
                    policy: .configured(by: .init(threshold: 20, lockPointer: lockPointer)),
                    scheduler: scheduler,
                    keySimulator: simulator,
                    warpPointer: { warped.append($0) }
                ) { _ in }
                let down = try buttonEvent(button: 1, pressed: true)
                down.location = .init(x: 300, y: 200)
                _ = transformer.transform(down, in: .init(device: nil))
                // Screen coordinates deliberately disagree with the movement deltas,
                // as they can at display edges or when the pointer is locked.
                for (index, delta) in [12.0, -5.0, 12.0, 1.0].enumerated() {
                    let event = try usesMouseMoved
                        ? mouseMovedEvent(deltaX: delta)
                        : draggedEvent(button: 1, deltaX: delta)
                    let location = CGPoint(x: 100, y: 100)
                    event.location = location
                    _ = transformer.transform(event, in: .init(device: nil))
                    XCTAssertEqual(event.getDoubleValueField(.mouseEventDeltaX), delta)
                    XCTAssertEqual(event.location, lockPointer ? down.location : location)
                    assertScrollKeyEvents(simulator, equal: index == 3 ? [.press([.a])] : [])
                }
                XCTAssertEqual(warped.count, lockPointer ? 4 : 0)
                XCTAssertNil(try transformer.transform(buttonEvent(button: 1, pressed: false), in: .init(device: nil)))
            }
        }
    }

    func testUnlockedSwipePreservesPointerLocationAndSuppressesClickFallback() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        var warped = [CGPoint]()
        var replayed = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(right: .arg1(.keyPress([.a]))))
                )
            ],
            scheduler: scheduler,
            keySimulator: simulator,
            warpPointer: { warped.append($0) },
            eventSink: { replayed.append($0) }
        )
        let down = try buttonEvent(button: 1, pressed: true)
        down.location = .init(x: 100, y: 100)
        XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
        for index in 1 ... 3 {
            let drag = try draggedEvent(button: 1, deltaX: 30)
            let location = CGPoint(x: 100 + 30 * index, y: 100)
            drag.location = location
            XCTAssertNil(transformer.transform(drag, in: .init(device: nil)))
            XCTAssertEqual(drag.location, location)
        }
        XCTAssertNil(try transformer.transform(buttonEvent(button: 1, pressed: false), in: .init(device: nil)))
        XCTAssertTrue(warped.isEmpty)
        XCTAssertTrue(replayed.isEmpty)
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testUnlockedSwipeBelowThresholdReplaysOriginalClickAndMovement() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                )
            ],
            scheduler: scheduler
        ) { replayed.append($0) }
        let down = try buttonEvent(button: 1, pressed: true)
        down.location = .init(x: 100, y: 100)
        let drag = try draggedEvent(button: 1, deltaX: 10)
        drag.location = .init(x: 110, y: 100)
        let up = try buttonEvent(button: 1, pressed: false)
        up.location = drag.location
        for event in [down, drag, up] {
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertEqual(replayed.map(\.type), [.rightMouseDown, .rightMouseDragged, .rightMouseUp])
        XCTAssertEqual(replayed.map(\.location), [down.location, drag.location, up.location])
    }

    func testSwipeAnchorsPointerWithoutChangingDirectionDeltas() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        var warped = [CGPoint]()
        let transformer = makeTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(right: .arg1(.keyPress([.a]))))
                )
            ],
            policy: .configured(by: .init(lockPointer: true)),
            scheduler: scheduler,
            keySimulator: simulator,
            warpPointer: { warped.append($0) }
        ) { _ in }
        let anchor = CGPoint(x: 300, y: 200)
        let down = try buttonEvent(button: 1, pressed: true)
        down.location = anchor
        XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
        for _ in 0 ..< 3 {
            let drag = try draggedEvent(button: 1, deltaX: 30)
            // Absolute coordinates deliberately contradict the rightward delta.
            drag.location = CGPoint(x: 100, y: 100)
            XCTAssertNil(transformer.transform(drag, in: .init(device: nil)))
            XCTAssertEqual(drag.location, anchor)
            XCTAssertEqual(drag.getDoubleValueField(.mouseEventDeltaX), 30)
        }
        XCTAssertEqual(warped, [anchor, anchor, anchor])
        XCTAssertNil(try transformer.transform(buttonEvent(button: 1, pressed: false), in: .init(device: nil)))
        XCTAssertNotNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(warped.count, 3)
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testConcurrentSwipeLocksKeepOriginalAnchorUntilBothButtonsRelease() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var warped = [CGPoint]()
        let transformer = makeTransformer(
            mappings: [1, 4].map {
                .init(
                    trigger: .init(input: .button(.mouse($0))),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                )
            },
            policy: .configured(by: .init(lockPointer: true)),
            scheduler: scheduler,
            warpPointer: { warped.append($0) }
        ) { _ in }
        let anchor = CGPoint(x: 400, y: 250)
        let down = try buttonEvent(button: 1, pressed: true)
        down.location = anchor
        _ = transformer.transform(down, in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 4, pressed: true), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 1, pressed: false), in: .init(device: nil))
        XCTAssertNil(try transformer.transform(draggedEvent(button: 4, deltaX: 60), in: .init(device: nil)))
        XCTAssertEqual(warped, [anchor])
        _ = try transformer.transform(buttonEvent(button: 4, pressed: false), in: .init(device: nil))
        XCTAssertNotNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(warped, [anchor])
    }

    func testUnmatchedSwipeReplaysClickAtAnchorAndUnlocks() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEvent]()
        var warped = [CGPoint]()
        let transformer = makeTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                )
            ],
            policy: .configured(by: .init(lockPointer: true)),
            scheduler: scheduler,
            warpPointer: { warped.append($0) },
            eventSink: { replayed.append($0) }
        )
        let anchor = CGPoint(x: 100, y: 200)
        let down = try buttonEvent(button: 1, pressed: true)
        down.location = anchor
        _ = transformer.transform(down, in: .init(device: nil))
        _ = try transformer.transform(draggedEvent(button: 1, deltaX: -100), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 1, pressed: false), in: .init(device: nil))
        XCTAssertEqual(replayed.map(\.type), [.rightMouseDown, .rightMouseUp])
        XCTAssertEqual(replayed.map(\.location), [anchor, anchor])
        XCTAssertNotNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(warped, [anchor])
    }

    func testPointerLockEndsOnDeactivation() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var warped = [CGPoint]()
        let transformer = makeTransformer(
            mappings: [
                .init(
                    trigger: .init(input: .button(.mouse(1))),
                    outcomes: .init(swipe: .init(right: .arg0(.none)))
                )
            ],
            policy: .configured(by: .init(lockPointer: true)),
            scheduler: scheduler,
            warpPointer: { warped.append($0) }
        ) { _ in }
        _ = try transformer.transform(buttonEvent(button: 1, pressed: true), in: .init(device: nil))
        XCTAssertNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(warped.count, 1)
        transformer.deactivate()
        XCTAssertNotNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(warped.count, 1)
    }

    func testShortPressConsumesOriginalButtonEvents() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [buttonMapping(short: .arg0(.none))],
            scheduler: scheduler
        ) { replayed.append($0.type) }

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        scheduler.advance(to: ms(100))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))
        XCTAssertEqual(replayed, [])
    }

    func testPendingSideButtonDoesNotDelayUnrelatedPrimaryDrag() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [buttonMapping(button: 4, long: .arg0(.none))],
            scheduler: scheduler
        ) { replayed.append($0.type) }

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNotNil(try transformer.transform(
            buttonEvent(button: 0, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNotNil(try transformer.transform(
            draggedEvent(button: 0, deltaX: 3),
            in: .init(device: nil)
        ))
        XCTAssertNotNil(try transformer.transform(
            buttonEvent(button: 0, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))

        XCTAssertEqual(replayed, [.otherMouseDown, .otherMouseUp])
    }

    func testInteractionStartedBeforeRecordingDrainsWithoutClaimingNewButtons() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let transformer = makeTransformer(
            mappings: [buttonMapping(button: 4, short: .arg0(.none))],
            scheduler: scheduler
        )

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())

        XCTAssertNotNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testLogitechInteractionStartedBeforeRecordingDrainsOnRelease() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        SettingsState.shared.beginButtonMappingRecording(sessionID: UUID())

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: false)),
            .handled
        )
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testGestureButtonWinsOverShortPressMappingAfterDrag() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let gestureTransformer = makeGestureTransformer(button: .mouse(4))
        let transformer = makeTransformer(
            mappings: [buttonMapping(short: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: keySimulator,
            gestureTransformer: gestureTransformer
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(
            draggedEvent(button: 4, deltaX: 10),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))

        XCTAssertEqual(keySimulator.events, [])
    }

    func testImmediatePressMappingCancelsCompetingGestureTracking() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let gestureTransformer = makeGestureTransformer(button: .mouse(4))
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg0(.none), behavior: .perform))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            gestureTransformer: gestureTransformer
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))

        XCTAssertFalse(gestureTransformer.hasActiveInteraction)
        XCTAssertTrue(transformer.hasActiveInteraction)
    }

    func testLongPressMappingCancelsCompetingGestureTrackingAtDeadline() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let gestureTransformer = makeGestureTransformer(button: .mouse(4))
        let transformer = makeTransformer(
            mappings: [buttonMapping(long: .arg0(.none))],
            scheduler: scheduler,
            gestureTransformer: gestureTransformer
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertTrue(gestureTransformer.hasActiveInteraction)

        scheduler.advance(to: ms(500))

        XCTAssertFalse(gestureTransformer.hasActiveInteraction)
        XCTAssertTrue(transformer.hasActiveInteraction)
    }

    func testImmediateRemapCancelsCompetingGestureAndOwnsCompleteStream() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let gestureTransformer = makeGestureTransformer(button: .mouse(4))
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg0(.mouseButtonLeft), behavior: .remap))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            gestureTransformer: gestureTransformer
        )

        let down = try XCTUnwrap(transformer.transform(
            buttonEvent(pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertEqual(down.type, .leftMouseDown)
        XCTAssertEqual(MouseEventView(down).mouseButton, .left)
        XCTAssertFalse(gestureTransformer.hasActiveInteraction)

        let dragged = try XCTUnwrap(transformer.transform(
            draggedEvent(button: 4, deltaX: 10),
            in: .init(device: nil)
        ))
        XCTAssertEqual(dragged.type, .leftMouseDragged)
        XCTAssertEqual(MouseEventView(dragged).mouseButton, .left)

        let up = try XCTUnwrap(transformer.transform(
            buttonEvent(pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertEqual(up.type, .leftMouseUp)
        XCTAssertEqual(MouseEventView(up).mouseButton, .left)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testGestureCleanupDoesNotDiscardIndependentFallbackStream() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var deliveredEvents = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, long: .arg0(.none)),
                buttonMapping(button: 5, long: .arg0(.none))
            ],
            scheduler: scheduler,
            gestureTransformer: makeGestureTransformer(button: .mouse(4))
        ) { deliveredEvents.append($0) }

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        scheduler.advance(to: ms(500))

        scheduler.advance(to: ms(600))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            draggedEvent(button: 4, deltaX: 10),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))

        scheduler.advance(to: ms(700))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))

        XCTAssertEqual(deliveredEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(
            deliveredEvents.map { MouseEventView($0).mouseButton },
            [CGMouseButton(rawValue: 5), CGMouseButton(rawValue: 5)]
        )
    }

    func testShortPressMappingRemainsGestureButtonClickFallback() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [buttonMapping(short: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: keySimulator,
            gestureTransformer: makeGestureTransformer(button: .mouse(4))
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))

        let actionPerformed = expectation(description: "short press action performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
    }

    func testUndefinedShortPressReplaysBalancedClick() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [buttonMapping(long: .arg0(.none))],
            scheduler: scheduler
        ) { replayed.append($0.type) }

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        scheduler.advance(to: ms(100))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))

        XCTAssertEqual(replayed, [.otherMouseDown, .otherMouseUp])
    }

    func testHeldWheelFallbackPreservesPointerMovement() throws {
        for distance in [3.0, 100.0] {
            for returnsToStart in [false, true] {
                let scheduler = ButtonMappingTestTimerScheduler()
                var replayed = [CGEvent]()
                var syntheticClicks = [CGEvent]()
                let transformer = ButtonMappingTransformer(
                    mappings: [
                        Mapping(
                            trigger: .init(input: .wheel(.up), whileHeld: [.mouse(2)]),
                            action: .arg0(.none)
                        )
                    ],
                    scheduleTimer: scheduler.schedule,
                    monotonicClock: { scheduler.now },
                    eventSink: { replayed.append($0) },
                    syntheticClickScheduler: { $0() },
                    syntheticClickReleaseScheduler: { _, handler in handler() },
                    syntheticClickEventSink: { syntheticClicks.append($0) }
                )
                let start = CGPoint(x: 120, y: 80)
                let destination = CGPoint(x: start.x + distance, y: start.y)
                let down = try buttonEvent(button: 2, pressed: true)
                down.location = start
                let drag = try draggedEvent(button: 2, deltaX: distance)
                drag.location = destination
                let up = try buttonEvent(button: 2, pressed: false)
                up.location = returnsToStart ? start : destination
                var events = [down, drag]
                if returnsToStart {
                    let returnDrag = try draggedEvent(button: 2, deltaX: -distance)
                    returnDrag.location = start
                    events.append(returnDrag)
                }
                events.append(up)

                for event in events {
                    XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
                }

                XCTAssertTrue(syntheticClicks.isEmpty)
                XCTAssertEqual(replayed.map(\.type), events.map(\.type))
                XCTAssertEqual(replayed.map(\.location), events.map(\.location))
                XCTAssertEqual(
                    replayed.map { $0.getDoubleValueField(.mouseEventDeltaX) },
                    events.map { $0.getDoubleValueField(.mouseEventDeltaX) }
                )
                XCTAssertFalse(transformer.hasActiveInteraction)
            }
        }
    }

    func testUnmatchedSwipeRebuildsFreshClickAfterCallbackAndDropsAnchoredDrag() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var scheduledReplay: (() -> Void)?
        var scheduledRelease: (() -> Void)?
        var scheduledReleaseDelay: TimeInterval?
        var replayed = [CGEvent]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(1)), modifiers: [.shift]),
            outcomes: .init(swipe: .init(right: .arg0(.none)))
        )
        let transformer = ButtonMappingTransformer(
            mappings: [mapping],
            policy: .configured(by: .init(lockPointer: true)),
            scheduleTimer: scheduler.schedule,
            monotonicClock: { scheduler.now },
            warpPointer: { _ in },
            eventSink: { _ in },
            syntheticClickScheduler: { scheduledReplay = $0 },
            syntheticClickReleaseScheduler: { delay, handler in
                scheduledReleaseDelay = delay
                scheduledRelease = handler
            },
            syntheticClickEventSink: { replayed.append($0) }
        )

        let down = try buttonEvent(button: 1, pressed: true)
        down.location = .init(x: 120, y: 80)
        down.flags = [.maskShift]
        down.setIntegerValueField(.mouseEventClickState, value: 2)
        let drag = try draggedEvent(button: 1, deltaX: 3)
        let up = try buttonEvent(button: 1, pressed: false)

        XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
        XCTAssertNil(transformer.transform(drag, in: .init(device: nil)))
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertTrue(replayed.isEmpty)

        try XCTUnwrap(scheduledReplay)()

        XCTAssertEqual(replayed.map(\.type), [.rightMouseDown])
        XCTAssertEqual(try XCTUnwrap(scheduledReleaseDelay), 0.015, accuracy: 0.000001)

        try XCTUnwrap(scheduledRelease)()

        XCTAssertEqual(replayed.map(\.type), [.rightMouseDown, .rightMouseUp])
        XCTAssertNotIdentical(replayed[0], down)
        XCTAssertNotIdentical(replayed[1], up)
        XCTAssertEqual(replayed.map { MouseEventView($0).mouseButton }, [.right, .right])
        XCTAssertEqual(replayed.map(\.location), [down.location, down.location])
        XCTAssertEqual(replayed.map(\.flags), [down.flags, down.flags])
        XCTAssertEqual(
            replayed.map { $0.getIntegerValueField(.mouseEventClickState) },
            [2, 2]
        )
        XCTAssertTrue(replayed.allSatisfy(\.isLinearMouseSyntheticEvent))
    }

    func testCommittedLongPressDoesNotLeakIntoIndependentFallbackStream() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var deliveredEvents = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, long: .arg0(.none)),
                buttonMapping(button: 5, long: .arg0(.none))
            ],
            scheduler: scheduler
        ) { deliveredEvents.append($0) }

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        scheduler.advance(to: ms(500))
        XCTAssertNil(try transformer.transform(
            draggedEvent(button: 4, deltaX: 10),
            in: .init(device: nil)
        ))

        scheduler.advance(to: ms(600))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        scheduler.advance(to: ms(700))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))

        XCTAssertEqual(deliveredEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(
            deliveredEvents.map { MouseEventView($0).mouseButton },
            [CGMouseButton(rawValue: 5), CGMouseButton(rawValue: 5)]
        )

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertEqual(deliveredEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
    }

    func testIndependentDeferredShortPressesCanOverlap() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, short: .arg1(.keyPress([.a]))),
                buttonMapping(button: 5, short: .arg1(.keyPress([.b])))
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))

        let actionsPerformed = expectation(description: "both short press actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .press([.b]),
                .reset,
                .press([.a]),
                .reset
            ])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testIndependentFallbackBufferSurvivesAnotherShortPressCommit() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var deliveredEvents = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, long: .arg0(.none)),
                buttonMapping(button: 5, short: .arg0(.none))
            ],
            scheduler: scheduler
        ) { deliveredEvents.append($0) }

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))

        XCTAssertEqual(deliveredEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(
            deliveredEvents.map { MouseEventView($0).mouseButton },
            [CGMouseButton(rawValue: 4), CGMouseButton(rawValue: 4)]
        )
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testIndependentLongPressDeadlinesFireWhileBothButtonsRemainHeld() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, long: .arg1(.keyPress([.a]))),
                buttonMapping(button: 5, long: .arg1(.keyPress([.b])))
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        scheduler.advance(to: ms(10))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))

        scheduler.advance(to: ms(500))
        scheduler.advance(to: ms(510))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))

        let actionsPerformed = expectation(description: "both long press actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .press([.a]),
                .reset,
                .press([.b]),
                .reset
            ])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testHeldWheelMappingWinsAcrossIndependentRecognitionLanes() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var deliveredEvents = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                buttonMapping(button: 4, long: .arg0(.none)),
                buttonMapping(button: 5, long: .arg0(.none)),
                Mapping(trigger: .init(input: .wheel(.up)), action: .arg1(.keyPress([.a]))),
                Mapping(
                    trigger: .init(input: .wheel(.up), whileHeld: [.mouse(5)]),
                    action: .arg1(.keyPress([.b]))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { deliveredEvents.append($0) }

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 5, pressed: false),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 4, pressed: false),
            in: .init(device: nil)
        ))

        let actionPerformed = expectation(description: "held wheel action performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.b]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertEqual(deliveredEvents.map(\.type), [.otherMouseDown, .otherMouseUp])
        XCTAssertEqual(
            deliveredEvents.map { MouseEventView($0).mouseButton },
            [CGMouseButton(rawValue: 4), CGMouseButton(rawValue: 4)]
        )
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testRepeatedOrderedShortPressWinsOverImmediateStandaloneMapping() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5))),
                    outcomes: .init(press: .init(action: .arg1(.keyPress([.b])), behavior: .hold))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        for timestamp: UInt64 in [100, 300] {
            scheduler.advance(to: ms(timestamp))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
            XCTAssertFalse(keySimulator.events.contains(.down([.b])))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        }
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionsPerformed = expectation(description: "ordered mappings win over the standalone hold")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset, .press([.a]), .reset])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testUnmatchedLongerPrefixDoesNotRaiseStandaloneMappingPriority() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5))),
                    outcomes: .init(press: .init(action: .arg1(.keyPress([.b])), behavior: .hold))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(9)), whileHeld: [.mouse(5), .mouse(6), .mouse(7)]),
                    outcomes: .init(shortPress: .arg0(.none))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        for _ in 0 ..< 2 {
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        }
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionsPerformed = expectation(description: "only the completed ordered mapping performs its action")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset, .press([.a]), .reset])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testDuplicateButtonDownDoesNotStartASecondHoldInAnotherLane() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler, keySimulator: keySimulator)
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: context))
        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testPendingOrderedChordDefersStandalonePressUntilItsWindowExpires() throws {
        for completesChord in [false, true] {
            let scheduler = ButtonMappingTestTimerScheduler()
            let keySimulator = ButtonMappingTestKeySimulator()
            let transformer = makeTransformer(
                mappings: [
                    Mapping(
                        trigger: .init(input: .button(.mouse(5))),
                        outcomes: .init(press: .init(action: .arg1(.keyPress([.b])), behavior: .hold))
                    ),
                    Mapping(
                        trigger: .init(
                            input: .button(.mouse(5)),
                            simultaneous: [.mouse(6)],
                            whileHeld: [.mouse(4)]
                        ),
                        outcomes: .init(shortPress: .arg0(.none))
                    )
                ],
                scheduler: scheduler,
                keySimulator: keySimulator
            )
            let context = EventTransformerContext(device: nil)

            XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
            XCTAssertTrue(keySimulator.events.isEmpty)
            if completesChord {
                scheduler.advance(to: ms(20))
                XCTAssertNil(try transformer.transform(buttonEvent(button: 6, pressed: true), in: context))
                XCTAssertNil(try transformer.transform(buttonEvent(button: 6, pressed: false), in: context))
            } else {
                scheduler.advance(to: ms(79))
                XCTAssertTrue(keySimulator.events.isEmpty)
                scheduler.advance(to: ms(80))
                XCTAssertEqual(keySimulator.events, [.down([.b])])
            }
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))
            XCTAssertEqual(keySimulator.events, completesChord ? [] : [.down([.b]), .up([.b]), .reset])
            XCTAssertFalse(transformer.hasActiveInteraction)
        }
    }

    func testCompletedChordWinsOverAnUnrelatedIncompleteLongerChord() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), simultaneous: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), simultaneous: [.mouse(6), .mouse(7)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.b])))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)

        for event in [(4, true), (6, true), (5, true), (5, false), (4, false), (6, false)] {
            XCTAssertNil(try transformer.transform(buttonEvent(button: event.0, pressed: event.1), in: context))
        }
        let actionPerformed = expectation(description: "the completed two-button chord wins")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertEqual(replayed, [.otherMouseDown, .otherMouseUp])
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testChordFallbackSurvivesUnrelatedCandidatesInEveryConfigurationOrder() throws {
        let mappings = [
            Mapping(
                trigger: .init(input: .button(.mouse(5)), simultaneous: [.mouse(4)]),
                outcomes: .init(shortPress: .arg1(.keyPress([.a])))
            ),
            Mapping(
                trigger: .init(input: .button(.mouse(5)), simultaneous: [.mouse(4), .mouse(6)]),
                outcomes: .init(shortPress: .arg1(.keyPress([.b])))
            ),
            Mapping(
                trigger: .init(input: .button(.mouse(5)), simultaneous: [.mouse(7), .mouse(8), .mouse(9)]),
                outcomes: .init(shortPress: .arg1(.keyPress([.c])))
            )
        ]
        for order in [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]] {
            for prefixOrder in [[4, 7], [7, 4]] {
                for completesLongerChord in [false, true] {
                    let scheduler = ButtonMappingTestTimerScheduler()
                    let keySimulator = ButtonMappingTestKeySimulator()
                    var replayedButtons = [UInt32?]()
                    let transformer = makeTransformer(
                        mappings: order.map { mappings[$0] },
                        scheduler: scheduler,
                        keySimulator: keySimulator
                    ) { replayedButtons.append(MouseEventView($0).mouseButton?.rawValue) }
                    let context = EventTransformerContext(device: nil)

                    for button in prefixOrder {
                        _ = try transformer.transform(buttonEvent(button: button, pressed: true), in: context)
                    }
                    scheduler.advance(to: ms(10))
                    _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: context)
                    if completesLongerChord {
                        scheduler.advance(to: ms(20))
                        _ = try transformer.transform(buttonEvent(button: 6, pressed: true), in: context)
                    } else {
                        scheduler.advance(to: ms(100))
                    }
                    _ = try transformer.transform(buttonEvent(button: 5, pressed: false), in: context)
                    _ = try transformer.transform(buttonEvent(button: 4, pressed: false), in: context)
                    if completesLongerChord {
                        _ = try transformer.transform(buttonEvent(button: 6, pressed: false), in: context)
                    }
                    _ = try transformer.transform(buttonEvent(button: 7, pressed: false), in: context)

                    let expectedKey: Key = completesLongerChord ? .b : .a
                    let actionPerformed = expectation(description: "only an extension can defer a completed chord")
                    DispatchQueue.main.async {
                        XCTAssertEqual(keySimulator.events, [.press([expectedKey]), .reset])
                        actionPerformed.fulfill()
                    }
                    wait(for: [actionPerformed], timeout: 1)
                    XCTAssertEqual(replayedButtons, [7, 7])
                    XCTAssertFalse(transformer.hasActiveInteraction)
                }
            }
        }
    }

    func testDuplicateLogitechPressDoesNotPerformItsActionTwice() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .perform))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler, keySimulator: keySimulator)

        for _ in 0 ..< 2 {
            XCTAssertEqual(
                transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
                .handledDeferringSyntheticFallback
            )
        }
        XCTAssertEqual(transformer.handleLogitechControlEvent(logitech(identity, pressed: false)), .handled)
        let actionPerformed = expectation(description: "duplicate HID report does not repeat the action")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testRetainedPrefixDoesNotOverrideMoreSpecificWheelInAFallbackLane() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEvent]()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg0(.none))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(7)), whileHeld: [.mouse(6)]),
                    outcomes: .init(longPress: .arg0(.none))
                ),
                Mapping(trigger: .init(input: .wheel(.up)), action: .arg1(.keyPress([.a]))),
                Mapping(
                    trigger: .init(input: .wheel(.up), whileHeld: [.mouse(6)]),
                    action: .arg1(.keyPress([.b]))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { replayed.append($0) }
        let context = EventTransformerContext(device: nil)

        for event in [(4, true), (5, true), (5, false), (6, true), (7, true), (7, false)] {
            XCTAssertNil(try transformer.transform(buttonEvent(button: event.0, pressed: event.1), in: context))
        }
        XCTAssertEqual(replayed.map(\.type), [.otherMouseDown, .otherMouseDown, .otherMouseUp])
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 6, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionPerformed = expectation(description: "held wheel mapping wins over the plain wheel mapping")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.b]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertEqual(replayed.map { MouseEventView($0).mouseButton?.rawValue }, [6, 7, 7, 6])
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testFailedChordReplaysPrefixAtChordDeadline() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4)), simultaneous: [.mouse(5)]),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler
        ) { replayed.append($0.type) }

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: .init(device: nil)))
        scheduler.advance(to: ms(80))
        XCTAssertEqual(replayed, [.otherMouseDown])
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: .init(device: nil)))
        XCTAssertEqual(replayed, [.otherMouseDown, .otherMouseUp])
    }

    func testExpiredChordDoesNotRescheduleItsTimerWhenButtonIsAlsoAWheelPrefix() throws {
        var now: UInt64 = 0
        var handlers = [() -> Void]()
        var intervals = [TimeInterval]()
        var replayed = [CGEventType]()
        let transformer = ButtonMappingTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(4)), simultaneous: [.mouse(5)]),
                    outcomes: .init(shortPress: .arg0(.none))
                ),
                Mapping(trigger: .init(input: .wheel(.up), whileHeld: [.mouse(4)]), action: .arg0(.none))
            ],
            scheduleTimer: { interval, handler in
                intervals.append(interval)
                handlers.append(handler)
                return .init {}
            },
            monotonicClock: { now },
            warpPointer: { _ in },
            eventSink: { replayed.append($0.type) },
            syntheticClickScheduler: { $0() },
            syntheticClickReleaseScheduler: { _, handler in handler() },
            syntheticClickEventSink: { replayed.append($0.type) }
        )
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        XCTAssertEqual(handlers.count, 1)
        let handler = try XCTUnwrap(handlers.first)
        now = ms(80)
        handler()
        XCTAssertEqual(intervals, [0.08])
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))
        XCTAssertTrue(replayed.isEmpty)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testFailedPrimarySecondaryChordForwardsBalancedIndividualClicks() throws {
        for button in [0, 1] {
            let scheduler = ButtonMappingTestTimerScheduler()
            var delivered = [CGEventType]()
            let mapping = Mapping(
                trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
                outcomes: .init(shortPress: .arg0(.none))
            )
            let transformer = makeTransformer(
                mappings: [mapping],
                scheduler: scheduler
            ) { delivered.append($0.type) }

            if let event = try transformer.transform(
                buttonEvent(button: button, pressed: true),
                in: .init(device: nil)
            ) {
                delivered.append(event.type)
            }
            scheduler.advance(to: ms(80))
            XCTAssertNil(try transformer.transform(
                buttonEvent(button: button, pressed: false),
                in: .init(device: nil)
            ))

            let mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
            XCTAssertEqual(delivered, [
                mouseButton.fixedCGEventType(of: .otherMouseDown),
                mouseButton.fixedCGEventType(of: .otherMouseUp)
            ])
        }
    }

    func testQuickPrimarySecondaryChordFallbackReplaysBalancedIndividualClicks() throws {
        for button in [0, 1] {
            let scheduler = ButtonMappingTestTimerScheduler()
            var delivered = [CGEventType]()
            let mapping = Mapping(
                trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
                outcomes: .init(shortPress: .arg0(.none))
            )
            let transformer = makeTransformer(
                mappings: [mapping],
                scheduler: scheduler
            ) { delivered.append($0.type) }

            XCTAssertNil(try transformer.transform(
                buttonEvent(button: button, pressed: true),
                in: .init(device: nil)
            ))
            scheduler.advance(to: ms(40))
            XCTAssertNil(try transformer.transform(
                buttonEvent(button: button, pressed: false),
                in: .init(device: nil)
            ))

            let mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .left
            XCTAssertEqual(delivered, [
                mouseButton.fixedCGEventType(of: .otherMouseDown),
                mouseButton.fixedCGEventType(of: .otherMouseUp)
            ])
        }
    }

    func testLiveDragAfterAbandonedChordStillMovesTheCursor() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
            outcomes: .init(shortPress: .arg0(.none))
        )
        var targets: [CGPoint] = []
        let pipeline: [EventTransformer] = [
            makeTransformer(mappings: [mapping], scheduler: scheduler),
            PointerSpeedModifierTransformer(
                modifier: .init(key: .option, scale: 0.25),
                warpPointer: { targets.append($0) }
            ) { point, _ in point }
        ]
        var delivered: [CGEventType] = []
        let context = EventTransformerContext(device: nil) { delivered.append($0.type) }
        XCTAssertNil(try pipeline.transform(buttonEvent(button: 0, pressed: true), in: context))
        scheduler.advance(to: ms(80))
        let drag = try draggedEvent(button: 0, deltaX: 8)
        drag.location = CGPoint(x: 100, y: 100)
        drag.flags = .maskAlternate
        XCTAssertNil(pipeline.transform(drag, in: context))
        XCTAssertEqual(delivered, [.leftMouseDown, .leftMouseDragged])
        XCTAssertEqual(targets.map(\.x), [102])
    }

    func testFailedPrimarySecondaryChordForwardsDragAndReleaseThroughDeferredSink() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var fallbackEvents = [CGEventType]()
        var deferredEvents = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), simultaneous: [.mouse(1)]),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler
        ) { fallbackEvents.append($0.type) }
        let context = EventTransformerContext(device: nil) {
            deferredEvents.append($0.type)
        }

        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        scheduler.advance(to: ms(80))
        XCTAssertEqual(deferredEvents, [.leftMouseDown])

        XCTAssertNil(try transformer.transform(draggedEvent(button: 0, deltaX: 3), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))

        XCTAssertEqual(deferredEvents, [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(fallbackEvents, [])
    }

    func testCompletedChordDoesNotReplayEitherButton() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4)), simultaneous: [.mouse(5)]),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler
        ) { replayed.append($0.type) }

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: .init(device: nil)))
        scheduler.advance(to: ms(30))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: .init(device: nil)))
        scheduler.advance(to: ms(50))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: .init(device: nil)))
        XCTAssertEqual(replayed, [])
    }

    func testWheelMappingConsumesOwnedMomentumButPassesSyntheticAndUnownedMomentum() throws {
        let ownership = ScrollGestureOwnership()
        let scheduler = ButtonMappingTestTimerScheduler()
        let mapping = Mapping(trigger: .init(input: .wheel(.up)), action: .arg0(.none))
        let transformer = makeTransformer(
            mappings: [mapping], scheduler: scheduler, scrollRecognizer: .init(gesture: ownership)
        )
        let pipeline: [EventTransformer] = [ScrollGestureTransformer(ownership: ownership), transformer]

        let momentum = try scrollEvent(vertical: 1)
        ScrollWheelEventView(momentum).momentumPhase = .begin
        XCTAssertNotNil(pipeline.transform(momentum, in: .init(device: nil)))

        let synthetic = try scrollEvent(vertical: 1)
        synthetic.isLinearMouseSyntheticEvent = true
        XCTAssertNotNil(pipeline.transform(synthetic, in: .init(device: nil)))
        XCTAssertNotNil(pipeline.transform(momentum, in: .init(device: nil)))

        XCTAssertNil(try pipeline.transform(scrollEvent(vertical: 1), in: .init(device: nil)))
        XCTAssertNil(pipeline.transform(momentum, in: .init(device: nil)))
        ScrollWheelEventView(momentum).momentumPhase = .end
        XCTAssertNil(pipeline.transform(momentum, in: .init(device: nil)))
        XCTAssertNotNil(pipeline.transform(momentum, in: .init(device: nil)))
    }

    func testOrderedShortPressRepeatsWithoutReplayingHeldPrefixes() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), whileHeld: [.mouse(4), .mouse(5)]),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        scheduler.advance(to: ms(100))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
        for timestamp: UInt64 in [200, 1000, 2000] {
            scheduler.advance(to: ms(timestamp))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
            scheduler.advance(to: ms(timestamp + 50))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
            XCTAssertTrue(transformer.hasActiveInteraction)
        }
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))

        let actionsPerformed = expectation(description: "all three chord actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .press([.a]), .reset,
                .press([.a]), .reset,
                .press([.a]), .reset
            ])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertEqual(replayed, [])
        XCTAssertFalse(transformer.hasActiveInteraction)
        XCTAssertNotNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        XCTAssertNotNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
    }

    func testPrefixRepressedBeforeTriggerReleaseStaysInTheSameRecognitionLane() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), whileHeld: [.mouse(4), .mouse(5)]),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)
        let events = [
            (4, true), (5, true), (0, true), (4, false), (4, true),
            (0, false), (0, true), (0, false), (5, false), (4, false)
        ]
        for (index, event) in events.enumerated() {
            scheduler.advance(to: ms(UInt64(index) * 100))
            XCTAssertNil(try transformer.transform(buttonEvent(button: event.0, pressed: event.1), in: context))
        }

        let actionsPerformed = expectation(description: "both presses use the held prefixes")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset, .press([.a]), .reset])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertTrue(replayed.isEmpty)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testFailedRepeatedOrderedLongPressReplaysBalancedTriggerClickOnly() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayed = [CGEvent]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), whileHeld: [.mouse(4)]),
            outcomes: .init(longPress: .arg0(.none))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler
        ) { replayed.append($0) }
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        scheduler.advance(to: ms(100))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        scheduler.advance(to: ms(600))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
        scheduler.advance(to: ms(1000))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        scheduler.advance(to: ms(1050))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))

        XCTAssertEqual(replayed.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertTrue(replayed.allSatisfy { MouseEventView($0).mouseButton == .left })
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testRepeatedOrderedTriggerDoesNotTakeOverUnrelatedPendingClick() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), whileHeld: [.mouse(4)]),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping, buttonMapping(button: 5, short: .arg1(.keyPress([.b])))],
            scheduler: scheduler,
            keySimulator: keySimulator
        )
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
        scheduler.advance(to: ms(1000))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionsPerformed = expectation(description: "chord and independent click actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .press([.a]), .reset,
                .press([.a]), .reset,
                .press([.b]), .reset
            ])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testSharedHeldPrefixesAllowAlternatingButtonAndWheelMappings() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(7)), whileHeld: [.mouse(4), .mouse(6)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.b])))
                ),
                Mapping(
                    trigger: .init(input: .wheel(.up), whileHeld: [.mouse(4), .mouse(6)]),
                    action: .arg1(.keyPress([.c]))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 6, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: context))
        for button in [5, 5, 7] {
            XCTAssertNil(try transformer.transform(buttonEvent(button: button, pressed: true), in: context))
            XCTAssertNil(try transformer.transform(buttonEvent(button: button, pressed: false), in: context))
        }
        // Interleaved clicks do not bypass the wheel cooldown.
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: context))
        scheduler.advance(to: ms(300))
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 6, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionsPerformed = expectation(description: "shared button and wheel actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .press([.c]), .reset,
                .press([.a]), .reset,
                .press([.a]), .reset,
                .press([.b]), .reset,
                .press([.c]), .reset
            ])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertTrue(replayed.isEmpty)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testHorizontalWheelUsesDominantAxis() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let mapping = Mapping(trigger: .init(input: .wheel(.left)), action: .arg0(.none))
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertNil(try transformer.transform(
            scrollEvent(horizontal: 3, vertical: 1),
            in: .init(device: nil)
        ))
        XCTAssertNotNil(try transformer.transform(
            scrollEvent(horizontal: -3, vertical: 1),
            in: .init(device: nil)
        ))
    }

    func testRepeatedPendingChordDoesNotSuppressIndependentCompletedSwipe() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg0(.none), swipe: .init(right: .arg1(.keyPress([.a]))))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(6))),
                    outcomes: .init(swipe: .init(right: .arg1(.keyPress([.b]))))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )
        let context = EventTransformerContext(device: nil)

        _ = try transformer.transform(buttonEvent(button: 4, pressed: true), in: context)
        _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: context)
        _ = try transformer.transform(buttonEvent(button: 5, pressed: false), in: context)
        _ = try transformer.transform(buttonEvent(button: 6, pressed: true), in: context)
        _ = try transformer.transform(mouseMovedEvent(deltaX: 30), in: context)
        _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: context)
        _ = try transformer.transform(mouseMovedEvent(deltaX: 30), in: context)
        _ = try transformer.transform(buttonEvent(button: 6, pressed: false), in: context)
        _ = try transformer.transform(buttonEvent(button: 5, pressed: false), in: context)
        _ = try transformer.transform(buttonEvent(button: 4, pressed: false), in: context)

        let actionPerformed = expectation(description: "independent swipe performed at its threshold")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.b]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testUnrelatedActiveHoldDoesNotRaiseAPendingSwipeAboveACompletedSwipe() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(6))),
                    outcomes: .init(swipe: .init(right: .arg1(.keyPress([.b]))))
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(7))),
                    outcomes: .init(swipe: .init(right: .arg1(.keyPress([.c]))))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )
        let context = EventTransformerContext(device: nil)

        for event in [(4, true), (5, true), (5, false), (7, true)] {
            _ = try transformer.transform(buttonEvent(button: event.0, pressed: event.1), in: context)
        }
        _ = try transformer.transform(mouseMovedEvent(deltaX: 30), in: context)
        _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: context)
        _ = try transformer.transform(buttonEvent(button: 6, pressed: true), in: context)
        _ = try transformer.transform(mouseMovedEvent(deltaX: 30), in: context)
        for button in [7, 6, 5, 4] {
            _ = try transformer.transform(buttonEvent(button: button, pressed: false), in: context)
        }

        let actionPerformed = expectation(description: "the completed swipe wins despite the other held action")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [
                .down([.a]), .up([.a]), .reset,
                .down([.a]), .up([.a]), .reset,
                .press([.c]), .reset
            ])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testGestureWinsOnRepeatedTriggerAndHeldPrefixRemainsReusable() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let gestureTransformer = GestureButtonTransformer(
            trigger: .init(button: .mouse(5)),
            threshold: 10,
            deadZone: 40,
            cooldownMs: 0,
            actions: .init(right: .some(.none))
        )
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
                    outcomes: .init(shortPress: .arg1(.keyPress([.a])))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator,
            gestureTransformer: gestureTransformer
        )
        let context = EventTransformerContext(device: nil)

        _ = try transformer.transform(buttonEvent(button: 4, pressed: true), in: context)
        for triggersGesture in [false, true, false] {
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
            if triggersGesture {
                XCTAssertNil(try transformer.transform(draggedEvent(button: 5, deltaX: 10), in: context))
            }
            XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        }
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionsPerformed = expectation(description: "only the two clicks perform the chord action")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset, .press([.a]), .reset])
            actionsPerformed.fulfill()
        }
        wait(for: [actionsPerformed], timeout: 1)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testFirstGestureCancellationKeepsTheHeldPrefixForTheNextClick() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        var replayed = [CGEventType]()
        let gesture = GestureButtonTransformer(
            trigger: .init(button: .mouse(5)),
            threshold: 10,
            deadZone: 40,
            cooldownMs: 0,
            actions: .init(right: .some(.none))
        )
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(5)), whileHeld: [.mouse(4)]),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator,
            gestureTransformer: gesture
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)

        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(draggedEvent(button: 5, deltaX: 10), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: true), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 5, pressed: false), in: context))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 4, pressed: false), in: context))

        let actionPerformed = expectation(description: "the click after the gesture still uses the held prefix")
        DispatchQueue.main.async {
            XCTAssertEqual(keySimulator.events, [.press([.a]), .reset])
            actionPerformed.fulfill()
        }
        wait(for: [actionPerformed], timeout: 1)
        XCTAssertTrue(replayed.isEmpty)
        XCTAssertFalse(transformer.hasActiveInteraction)
    }

    func testHeldMappingInterleavingsRemainBalancedThroughTheTransformer() throws {
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(0)), whileHeld: [.mouse(4), .mouse(5)]),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let streams = [[4, -4, 4, -4], [5, -5], [6, -6, 6, -6]]
        var checkedTraces = 0

        func check(_ trace: [Int]) throws {
            let scheduler = ButtonMappingTestTimerScheduler()
            let keySimulator = ButtonMappingTestKeySimulator()
            var deliveredButtons = Set<Int>()
            var physicalButtons = Set<Int>()
            var expectedPresses = 0
            let message = "Physical events: \(trace)"

            func deliver(_ event: CGEvent) {
                guard let rawButton = MouseEventView(event).mouseButton?.rawValue else {
                    XCTFail("Missing mouse button: \(message)")
                    return
                }
                let button = rawButton == 0 ? 6 : Int(rawButton)
                if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
                    XCTAssertTrue(deliveredButtons.insert(button).inserted, message)
                } else {
                    XCTAssertNotNil(deliveredButtons.remove(button), message)
                }
            }

            let transformer = makeTransformer(
                mappings: [mapping],
                scheduler: scheduler,
                keySimulator: keySimulator,
                eventSink: deliver
            )
            for (index, event) in trace.enumerated() {
                if event > 0 {
                    if event == 6, physicalButtons.isSuperset(of: [4, 5]),
                       deliveredButtons.isDisjoint(with: [4, 5]) {
                        expectedPresses += 1
                    }
                    physicalButtons.insert(event)
                } else {
                    physicalButtons.remove(-event)
                }
                scheduler.advance(to: ms(UInt64(index)))
                let button = abs(event) == 6 ? 0 : abs(event)
                if let forwarded = try transformer.transform(
                    buttonEvent(button: button, pressed: event > 0),
                    in: .init(device: nil)
                ) {
                    deliver(forwarded)
                }
            }
            let expectedEvents: [ButtonMappingTestKeySimulator.Event] = (0 ..< expectedPresses).flatMap { _ in
                [.down([.a]), .up([.a]), .reset]
            }
            XCTAssertEqual(keySimulator.events, expectedEvents, message)
            XCTAssertTrue(deliveredButtons.isEmpty, message)
            XCTAssertFalse(transformer.hasActiveInteraction, message)
            transformer.deactivate()
            XCTAssertEqual(keySimulator.events, expectedEvents, message)
            checkedTraces += 1
        }

        func interleave(_ offsets: [Int], trace: [Int]) throws {
            if trace.count == 10 {
                try check(trace)
                return
            }
            for index in streams.indices where offsets[index] < streams[index].count {
                var nextOffsets = offsets
                nextOffsets[index] += 1
                try interleave(nextOffsets, trace: trace + [streams[index][offsets[index]]])
            }
        }

        try interleave([0, 0, 0], trace: [])
        XCTAssertEqual(checkedTraces, 3150)
    }

    func testSwappedPrimaryButtonMatchesItsRecordedLogicalButton() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(1))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            swapsPrimaryAndSecondaryButtons: true
        )

        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 0, pressed: true),
            in: .init(device: nil)
        ))
        XCTAssertNil(try transformer.transform(
            buttonEvent(button: 0, pressed: false),
            in: .init(device: nil)
        ))
    }

    func testLogitechQuickReleaseAllowsDeferredFallback() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(longPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        scheduler.advance(to: ms(100))
        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: false)),
            .handledAllowingSyntheticFallback
        )
    }

    func testLogitechLongPressSuppressesDeferredFallback() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(longPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        scheduler.advance(to: ms(500))
        XCTAssertEqual(transformer.handleLogitechControlEvent(logitech(identity, pressed: false)), .handled)
    }

    func testCancelingPendingLogitechPressDoesNotPerformShortPress() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertTrue(transformer.hasActiveInteraction)

        XCTAssertTrue(transformer.cancelLogitechControlInteraction(logitech(identity, pressed: false)))
        XCTAssertFalse(transformer.hasActiveInteraction)
        scheduler.advance(to: ms(1000))
        XCTAssertEqual(keySimulator.events, [])
    }

    func testCancelingCommittedLogitechHoldReleasesHeldKeys() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertEqual(keySimulator.events, [.down([.a])])

        XCTAssertTrue(transformer.cancelLogitechControlInteraction(logitech(identity, pressed: false)))
        XCTAssertFalse(transformer.hasActiveInteraction)
        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
    }

    func testCancelingLogitechChordReplaysBufferedPhysicalButtonDown() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(
                input: .button(.logitechControl(identity)),
                whileHeld: [.mouse(4)]
            ),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)
        var replayedEvents = [CGEventType]()

        let physicalDown = try buttonEvent(pressed: true)
        XCTAssertNil(transformer.transform(
            physicalDown,
            in: .init(device: nil) { replayedEvents.append($0.type) }
        ))
        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )

        XCTAssertTrue(transformer.cancelLogitechControlInteraction(logitech(identity, pressed: false)))
        XCTAssertEqual(replayedEvents, [.otherMouseDown])
        XCTAssertFalse(transformer.hasActiveInteraction)

        XCTAssertNotNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))
    }

    func testLogitechGestureWinsOverShortPressMapping() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(identity))),
            outcomes: .init(shortPress: .arg1(.keyPress([.a])))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator,
            gestureTransformer: makeGestureTransformer(button: .logitechControl(identity))
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertNil(try transformer.transform(mouseMovedEvent(deltaX: 10), in: .init(device: nil)))
        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: false)),
            .handled
        )
        XCTAssertEqual(keySimulator.events, [])
    }

    func testCancelingReusedLogitechPrefixReplaysOnlyThePendingMouseTrigger() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let identity = LogitechControlIdentity(controlID: 0xC4)
        var replayed = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(0)), whileHeld: [.logitechControl(identity)]),
                    outcomes: .init(shortPress: .arg0(.none))
                )
            ],
            scheduler: scheduler
        ) { replayed.append($0.type) }
        let context = EventTransformerContext(device: nil)

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(identity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        for timestamp: UInt64 in [100, 200] {
            scheduler.advance(to: ms(timestamp))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
            XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
        }
        XCTAssertEqual(replayed, [])
        scheduler.advance(to: ms(300))
        XCTAssertNil(try transformer.transform(buttonEvent(button: 0, pressed: true), in: context))
        XCTAssertTrue(transformer.cancelLogitechControlInteraction(logitech(identity, pressed: false)))
        XCTAssertEqual(replayed, [.leftMouseDown])
        XCTAssertFalse(transformer.hasActiveInteraction)
        XCTAssertNotNil(try transformer.transform(buttonEvent(button: 0, pressed: false), in: context))
    }

    func testSpecificLogitechPressMappingCancelsCompetingGenericGesture() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let generic = LogitechControlIdentity(controlID: 0xC4)
        let specific = LogitechControlIdentity(
            controlID: 0xC4,
            productID: 0x405E,
            serialNumber: "ABC"
        )
        let gestureTransformer = makeGestureTransformer(button: .logitechControl(generic))
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(specific))),
            outcomes: .init(press: .init(action: .arg0(.none), behavior: .perform))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            gestureTransformer: gestureTransformer
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(specific, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertFalse(gestureTransformer.hasActiveInteraction)
        XCTAssertTrue(transformer.hasActiveInteraction)
    }

    func testGenericLogitechControlMatchesDeviceSpecificEventIdentity() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let configured = LogitechControlIdentity(controlID: 0xC4)
        let eventIdentity = LogitechControlIdentity(controlID: 0xC4, productID: 0x405E, serialNumber: "ABC")
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(configured))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(eventIdentity, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertEqual(transformer.handleLogitechControlEvent(logitech(eventIdentity, pressed: false)), .handled)
    }

    func testLogitechIdentityFallbackIsRespected() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let configured = LogitechControlIdentity(controlID: 0xC4, productID: 0x405E, serialNumber: "ABC")
        let eventIdentity = LogitechControlIdentity(controlID: 0xC4, productID: 0x405E)
        let mapping = Mapping(
            trigger: .init(input: .button(.logitechControl(configured))),
            outcomes: .init(shortPress: .arg0(.none))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler)

        XCTAssertEqual(transformer.handleLogitechControlEvent(
            logitech(eventIdentity, pressed: true, allowsIdentityFallback: true)
        ), .handledDeferringSyntheticFallback)
        XCTAssertEqual(transformer.handleLogitechControlEvent(
            logitech(eventIdentity, pressed: false, allowsIdentityFallback: true)
        ), .handled)
    }

    func testDeviceSpecificLogitechMappingWinsOverGenericMapping() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let generic = LogitechControlIdentity(controlID: 0xC4)
        let specific = LogitechControlIdentity(controlID: 0xC4, productID: 0x405E, serialNumber: "ABC")
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.logitechControl(generic))),
                    outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
                ),
                Mapping(
                    trigger: .init(input: .button(.logitechControl(specific))),
                    outcomes: .init(press: .init(action: .arg1(.keyPress([.b])), behavior: .hold))
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(specific, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertEqual(keySimulator.events, [.down([.b])])
        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(specific, pressed: false)),
            .handled
        )
        XCTAssertEqual(keySimulator.events, [.down([.b]), .up([.b]), .reset])
    }

    func testGenericLogitechMappingRemainsAvailableWhenSpecificModifiersDoNotMatch() {
        let scheduler = ButtonMappingTestTimerScheduler()
        let generic = LogitechControlIdentity(controlID: 0xC4)
        let specific = LogitechControlIdentity(controlID: 0xC4, productID: 0x405E, serialNumber: "ABC")
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.logitechControl(generic))),
                    outcomes: .init(shortPress: .arg0(.none))
                ),
                Mapping(
                    trigger: .init(
                        input: .button(.logitechControl(specific)),
                        modifiers: [.command]
                    ),
                    outcomes: .init(shortPress: .arg0(.none))
                )
            ],
            scheduler: scheduler
        )

        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(specific, pressed: true)),
            .handledDeferringSyntheticFallback
        )
        XCTAssertEqual(
            transformer.handleLogitechControlEvent(logitech(specific, pressed: false)),
            .handled
        )
    }

    func testHoldPressUsesKeyDownAndKeyUpLifecycle() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))

        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
    }

    func testDeactivateEndsHeldKeyLifecycle() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertTrue(transformer.hasActiveInteraction)

        transformer.deactivate()

        XCTAssertFalse(transformer.hasActiveInteraction)
        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
    }

    func testDeactivateAfterCompletedHoldDoesNotResetKeySimulatorAgain() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg1(.keyPress([.a])), behavior: .hold))
        )
        let transformer = makeTransformer(
            mappings: [mapping],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))
        XCTAssertFalse(transformer.hasActiveInteraction)

        transformer.deactivate()

        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
    }

    func testDeactivateReplaysUncommittedBufferedPress() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var replayedEvents = [CGEventType]()
        let transformer = makeTransformer(
            mappings: [buttonMapping(short: .arg0(.none))],
            scheduler: scheduler
        ) { replayedEvents.append($0.type) }

        XCTAssertNil(try transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        XCTAssertTrue(transformer.hasActiveInteraction)

        transformer.deactivate()

        XCTAssertFalse(transformer.hasActiveInteraction)
        XCTAssertEqual(replayedEvents, [.otherMouseDown])
    }

    func testOverlappingHoldPressesReleaseIndependently() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let mappings = [
            Mapping(
                trigger: .init(input: .button(.mouse(4))),
                outcomes: .init(press: .init(action: .arg1(.keyPress([.command])), behavior: .hold))
            ),
            Mapping(
                trigger: .init(input: .button(.mouse(5))),
                outcomes: .init(press: .init(action: .arg1(.keyPress([.shift])), behavior: .hold))
            )
        ]
        let transformer = makeTransformer(
            mappings: mappings,
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        _ = try transformer.transform(buttonEvent(button: 4, pressed: true), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 5, pressed: false), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 4, pressed: false), in: .init(device: nil))

        XCTAssertEqual(keySimulator.events, [
            .down([.command]),
            .down([.shift]),
            .up([.shift]),
            .up([.command]),
            .reset
        ])
    }

    func testOverlappingHoldsReferenceCountSharedKeys() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let keySimulator = ButtonMappingTestKeySimulator()
        let holdA = Mapping.PressAction(action: .arg1(.keyPress([.a])), behavior: .hold)
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .button(.mouse(4))),
                    outcomes: .init(press: holdA)
                ),
                Mapping(
                    trigger: .init(input: .button(.mouse(5))),
                    outcomes: .init(press: holdA)
                )
            ],
            scheduler: scheduler,
            keySimulator: keySimulator
        )

        _ = try transformer.transform(buttonEvent(button: 4, pressed: true), in: .init(device: nil))
        _ = try transformer.transform(buttonEvent(button: 5, pressed: true), in: .init(device: nil))
        XCTAssertEqual(keySimulator.events, [.down([.a])])

        _ = try transformer.transform(buttonEvent(button: 4, pressed: false), in: .init(device: nil))
        XCTAssertEqual(keySimulator.events, [.down([.a])])

        _ = try transformer.transform(buttonEvent(button: 5, pressed: false), in: .init(device: nil))
        XCTAssertEqual(keySimulator.events, [.down([.a]), .up([.a]), .reset])
    }

    func testRemappedDragUsesPhysicalModifiersForPointerSpeed() throws {
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg0(.mouseButtonLeft), behavior: .remap))
        )
        let pipeline: [EventTransformer] = [
            makeTransformer(mappings: [mapping], scheduler: ButtonMappingTestTimerScheduler()),
            PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 0.25), warpPointer: { _ in
            }) { point, _ in point }
        ]
        let context = EventTransformerContext(device: nil)
        XCTAssertNotNil(try pipeline.transform(buttonEvent(pressed: true), in: context))
        let drag = try draggedEvent(button: 4, deltaX: 8)
        drag.flags = .maskAlternate
        let result = try XCTUnwrap(pipeline.transform(drag, in: context))
        XCTAssertEqual(result.type, .leftMouseDragged)
        XCTAssertFalse(result.flags.contains(.maskAlternate))
        XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), 2)
        XCTAssertNotNil(try pipeline.transform(buttonEvent(pressed: false), in: context))
    }

    func testRemapPressRewritesDownDragAndUpStream() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        var deferredEvents = [CGEventType]()
        let mapping = Mapping(
            trigger: .init(input: .button(.mouse(4))),
            outcomes: .init(press: .init(action: .arg0(.mouseButtonLeft), behavior: .remap))
        )
        let transformer = makeTransformer(mappings: [mapping], scheduler: scheduler) {
            deferredEvents.append($0.type)
        }

        let down = try XCTUnwrap(transformer.transform(buttonEvent(pressed: true), in: .init(device: nil)))
        let dragged = try XCTUnwrap(transformer.transform(
            draggedEvent(button: 4, deltaX: 3),
            in: .init(device: nil)
        ))
        let up = try XCTUnwrap(transformer.transform(buttonEvent(pressed: false), in: .init(device: nil)))

        XCTAssertEqual(down.type, .leftMouseDown)
        XCTAssertEqual(dragged.type, .leftMouseDragged)
        XCTAssertEqual(up.type, .leftMouseUp)
        XCTAssertEqual(MouseEventView(down).mouseButton, .left)
        XCTAssertEqual(MouseEventView(dragged).mouseButton, .left)
        XCTAssertEqual(MouseEventView(up).mouseButton, .left)
        XCTAssertEqual(deferredEvents, [])
    }

    func testHorizontalShortcutRepeatsWithoutIdleAcrossFreshRecognitionLanes() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.left)), action: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: simulator
        )
        for index in 0 ..< 20 {
            scheduler.advance(to: ms(UInt64(index) * 36))
            XCTAssertNil(try transformer.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        }
        scheduler.advance(to: ms(1440))
        XCTAssertNil(try transformer.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: Array(repeating: .press([.a]), count: 4))
    }

    func testContinuousShortcutUsesSameThrottleAndConsumesMomentum() throws {
        let ownership = ScrollGestureOwnership()
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.left)), action: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: simulator,
            scrollRecognizer: .init(gesture: ownership)
        )
        let pipeline: [EventTransformer] = [ScrollGestureTransformer(ownership: ownership), transformer]
        for index in 0 ..< 10 {
            let event = try scrollEvent(horizontal: 1)
            let view = ScrollWheelEventView(event)
            view.continuous = true
            view.deltaXPt = 2
            view.scrollPhase = index == 0 ? .began : .changed
            scheduler
                .advance(to: ms(UInt64(index) * 360)) // Continued scrolling can repeat without ending the gesture.
            XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        }
        let end = try scrollEvent()
        ScrollWheelEventView(end).scrollPhase = .ended
        XCTAssertNil(pipeline.transform(end, in: .init(device: nil)))
        let momentum = try scrollEvent(horizontal: 10)
        ScrollWheelEventView(momentum).momentumPhase = .begin
        XCTAssertNil(pipeline.transform(momentum, in: .init(device: nil)))
        let next = try scrollEvent(horizontal: 1)
        let view = ScrollWheelEventView(next)
        view.continuous = true
        view.deltaXPt = 8
        view.scrollPhase = .began
        XCTAssertNil(pipeline.transform(next, in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: Array(repeating: .press([.a]), count: 10))
    }

    func testControlVerticalWheelShortcutUsesFixedThrottle() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .wheel(.up), modifiers: [.control]),
                    action: .arg1(.keyPress([.a]))
                )
            ],
            scheduler: scheduler,
            keySimulator: simulator
        )
        let context = EventTransformerContext(device: nil)
        for time: UInt64 in [0, 10, 50, 249] {
            scheduler.advance(to: ms(6 * time / 5))
            let event = try scrollEvent(vertical: 1)
            event.flags = .maskControl
            XCTAssertNil(transformer.transform(event, in: context))
        }
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
        scheduler.advance(to: ms(300))
        let event = try scrollEvent(vertical: 1)
        event.flags = .maskControl
        XCTAssertNil(transformer.transform(event, in: context))
        assertScrollKeyEvents(simulator, equal: [.press([.a]), .press([.a])])
    }

    func testHighResolutionShortcutIsThrottledAcrossPartialDetents() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = ButtonMappingTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.up)), action: .arg1(.keyPress([.a])))],
            scheduleTimer: scheduler.schedule,
            monotonicClock: { scheduler.now },
            keySimulator: simulator,
            highResolutionWheelMultiplier: { _ in 8 },
            warpPointer: { _ in },
            eventSink: { _ in },
            syntheticClickEventSink: { _ in }
        )
        for index in 0 ..< 16 {
            scheduler.advance(to: ms(UInt64(index) * 12))
            let event = try scrollEvent(vertical: 1)
            let view = ScrollWheelEventView(event)
            view.deltaYFixedPt = 0.125
            view.deltaYPt = 20 // An accelerated pixel representation must not add steps.
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
        scheduler.advance(to: ms(336))
        XCTAssertNil(try transformer.transform(scrollEvent(vertical: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a]), .press([.a])])
    }

    func testHighResolutionControlWheelShortcutsPreserveDirection() throws {
        try assertHighResolutionControlWheelDirections(horizontal: false)
    }

    func testHighResolutionControlHorizontalWheelShortcutsPreserveDirection() throws {
        try assertHighResolutionControlWheelDirections(horizontal: true)
    }

    private func assertHighResolutionControlWheelDirections(horizontal: Bool) throws {
        // Cover fractional line deltas, point-only events, and integer fallback.
        for representation in 0 ..< 3 {
            let scheduler = ButtonMappingTestTimerScheduler()
            let simulator = ButtonMappingTestKeySimulator()
            let transformer = ButtonMappingTransformer(
                mappings: [
                    Mapping(
                        trigger: .init(input: .wheel(horizontal ? .left : .up), modifiers: [.control]),
                        action: .arg1(.keyPress([.a]))
                    ),
                    Mapping(
                        trigger: .init(input: .wheel(horizontal ? .right : .down), modifiers: [.control]),
                        action: .arg1(.keyPress([.b]))
                    )
                ],
                scheduleTimer: scheduler.schedule,
                monotonicClock: { scheduler.now },
                keySimulator: simulator,
                highResolutionWheelMultiplier: { _ in 8 },
                warpPointer: { _ in },
                eventSink: { _ in },
                syntheticClickEventSink: { _ in }
            )
            for (index, direction) in [1, -1, 1, -1].enumerated() {
                // Allow each direction through the shared axis throttle.
                scheduler.advance(to: ms(UInt64(index) * 300))
                let event = try scrollEvent()
                event.flags = .maskControl
                let view = ScrollWheelEventView(event)
                view.deltaY = representation == 1 ? 0 : Int64(direction)
                view.deltaYFixedPt = representation == 0 ? Double(direction) / 8 : 0
                view.deltaYPt = representation == 2 ? 0 : Double(direction) * 1.25
                view.ioHidScrollY = 0
                view.ioHidScrollX = 0
                if horizontal {
                    view.swapXY()
                }
                // Point-only events represent 0.1 detents; the other cases represent 0.125.
                for _ in 0 ..< (horizontal ? 1 : (representation == 1 ? 10 : 8)) {
                    XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
                }
            }
            assertScrollKeyEvents(simulator, equal: [.press([.a]), .press([.b]), .press([.a]), .press([.b])])
        }
    }

    func testHighResolutionPointOnlyShortcutEventsAreConsumedAndThrottled() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = ButtonMappingTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.up)), action: .arg1(.keyPress([.a])))],
            scheduleTimer: scheduler.schedule,
            monotonicClock: { scheduler.now },
            keySimulator: simulator,
            highResolutionWheelMultiplier: { _ in 8 },
            warpPointer: { _ in },
            eventSink: { _ in },
            syntheticClickEventSink: { _ in }
        )
        for _ in 0 ..< 10 {
            let event = try scrollEvent()
            ScrollWheelEventView(event).deltaYPt = 1
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testScrollStateSurvivesTargetChangeAndRouteDeactivation() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.left)), action: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: simulator
        )
        for pid in [Int64(1), 1, 2, 2] {
            let event = try scrollEvent(horizontal: 1)
            event.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
        transformer.deactivate()
        XCTAssertNil(try transformer.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testNavigationStrokeSurvivesReplacementOfApplicationRoute() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let sharedThrottle = ScrollActionThrottle()
        let sharedGesture = ScrollGestureOwnership()
        func route(recognizer: ScrollActionRecognizer, padding: Bool = false) -> ButtonMappingTransformer {
            let mapping = Mapping(trigger: .init(input: .wheel(.left)), action: .arg1(.keyPress([.a])))
            return ButtonMappingTransformer(
                mappings: padding ? [buttonMapping(short: .arg0(.none)), mapping] : [mapping],
                scheduleTimer: scheduler.schedule,
                monotonicClock: { scheduler.now },
                keySimulator: simulator,
                scrollRecognizer: recognizer,
                warpPointer: { _ in },
                eventSink: { _ in }
            ) { _ in }
        }
        let original = route(recognizer: .init(throttle: sharedThrottle, gesture: sharedGesture))
        let nextApp = route(recognizer: .init(throttle: sharedThrottle, gesture: sharedGesture), padding: true)
        let otherDevice = route(recognizer: ScrollActionRecognizer())
        let tiny = try scrollEvent(horizontal: 1)
        ScrollWheelEventView(tiny).deltaXFixedPt = 0.001
        XCTAssertNil(original.transform(tiny, in: .init(device: nil)))
        original.deactivate()
        scheduler.advance(to: ms(120))
        XCTAssertNil(try nextApp.transform(scrollEvent(horizontal: 10), in: .init(device: nil)))
        scheduler.advance(to: ms(240))
        XCTAssertNil(try original.transform(scrollEvent(horizontal: 10), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
        XCTAssertNil(try otherDevice.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a]), .press([.a])])
        scheduler.advance(to: ms(300))
        XCTAssertNil(try nextApp.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a]), .press([.a]), .press([.a])])
    }

    func testUnmappedReversalCannotRetriggerShortcutDuringCooldown() throws {
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [Mapping(trigger: .init(input: .wheel(.left)), action: .arg1(.keyPress([.a])))],
            scheduler: scheduler,
            keySimulator: simulator
        )
        XCTAssertNil(try transformer.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        scheduler.advance(to: ms(6))
        XCTAssertNotNil(try transformer.transform(scrollEvent(horizontal: -1), in: .init(device: nil)))
        scheduler.advance(to: ms(12))
        XCTAssertNil(try transformer.transform(scrollEvent(horizontal: 1), in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    func testModifierReleaseKeepsMappedMomentumConsumed() throws {
        let ownership = ScrollGestureOwnership()
        let scheduler = ButtonMappingTestTimerScheduler()
        let simulator = ButtonMappingTestKeySimulator()
        let transformer = makeTransformer(
            mappings: [
                Mapping(
                    trigger: .init(input: .wheel(.up), modifiers: [.control]),
                    action: .arg1(.keyPress([.a]))
                )
            ],
            scheduler: scheduler,
            keySimulator: simulator,
            scrollRecognizer: .init(gesture: ownership)
        )
        let pipeline: [EventTransformer] = [ScrollGestureTransformer(ownership: ownership), transformer]
        let event = try scrollEvent(vertical: 1)
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.continuous = true
        view.deltaYPt = 8
        view.scrollPhase = .began
        XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        event.flags = []
        view.momentumPhase = .begin
        XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        assertScrollKeyEvents(simulator, equal: [.press([.a])])
    }

    private func assertScrollKeyEvents(
        _ simulator: ButtonMappingTestKeySimulator,
        equal events: [ButtonMappingTestKeySimulator.Event],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let performed = expectation(description: "scroll actions performed")
        DispatchQueue.main.async {
            XCTAssertEqual(simulator.events.filter { $0 != .reset }, events, file: file, line: line)
            performed.fulfill()
        }
        wait(for: [performed], timeout: 1)
    }

    private func makeTransformer(
        mappings: [Mapping],
        policy: ButtonMappingPolicy = .default,
        scheduler: ButtonMappingTestTimerScheduler,
        swapsPrimaryAndSecondaryButtons: Bool = false,
        keySimulator: KeySimulating? = nil,
        scrollRecognizer: ScrollActionRecognizer = .init(),
        gestureTransformer: GestureButtonTransformer? = nil,
        warpPointer: @escaping (CGPoint) -> Void = { _ in },
        eventSink: @escaping (CGEvent) -> Void = { _ in }
    ) -> ButtonMappingTransformer {
        .init(
            mappings: mappings,
            policy: policy,
            swapsPrimaryAndSecondaryButtons: swapsPrimaryAndSecondaryButtons,
            scheduleTimer: scheduler.schedule,
            monotonicClock: { scheduler.now },
            keySimulator: keySimulator,
            scrollRecognizer: scrollRecognizer,
            gestureTransformer: gestureTransformer,
            warpPointer: warpPointer,
            eventSink: eventSink,
            syntheticClickScheduler: { $0() },
            syntheticClickReleaseScheduler: { _, handler in handler() },
            syntheticClickEventSink: eventSink
        )
    }

    private func makeGestureTransformer(button: Mapping.Button) -> GestureButtonTransformer {
        GestureButtonTransformer(
            trigger: .init(button: button),
            threshold: 10,
            deadZone: 40,
            cooldownMs: 500,
            actions: .init(right: .some(.none))
        )
    }

    private func buttonMapping(
        button: Int = 4,
        short: Mapping.Action? = nil,
        long: Mapping.Action? = nil
    ) -> Mapping {
        .init(
            trigger: .init(input: .button(.mouse(button))),
            outcomes: .init(shortPress: short, longPress: long)
        )
    }

    private func buttonEvent(button: Int = 4, pressed: Bool) throws -> CGEvent {
        let mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .center
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: mouseButton.fixedCGEventType(of: pressed ? .otherMouseDown : .otherMouseUp),
            mouseCursorPosition: .zero,
            mouseButton: mouseButton
        ))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.flags = []
        return event
    }

    private func draggedEvent(button: Int, deltaX: Double, deltaY: Double = 0) throws -> CGEvent {
        let mouseButton = CGMouseButton(rawValue: UInt32(button)) ?? .center
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: mouseButton.fixedCGEventType(of: .otherMouseDragged),
            mouseCursorPosition: .zero,
            mouseButton: mouseButton
        ))
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        event.setDoubleValueField(.mouseEventDeltaX, value: deltaX)
        event.setDoubleValueField(.mouseEventDeltaY, value: deltaY)
        event.flags = []
        return event
    }

    private func mouseMovedEvent(deltaX: Double, deltaY: Double = 0) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: .zero,
            mouseButton: .center
        ))
        event.setDoubleValueField(.mouseEventDeltaX, value: deltaX)
        event.setDoubleValueField(.mouseEventDeltaY, value: deltaY)
        event.flags = []
        return event
    }

    private func scrollEvent(horizontal: Int32 = 0, vertical: Int32 = 0) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: vertical,
            wheel2: horizontal,
            wheel3: 0
        ))
        event.flags = []
        return event
    }

    private func logitech(
        _ identity: LogitechControlIdentity,
        pressed: Bool,
        allowsIdentityFallback: Bool = false
    ) -> LogitechEventContext {
        .init(
            device: nil,
            pid: nil,
            display: nil,
            mouseLocation: .zero,
            controlIdentity: identity,
            allowsIdentityFallback: allowsIdentityFallback,
            isPressed: pressed,
            modifierFlags: []
        )
    }

    private func ms(_ milliseconds: UInt64) -> UInt64 {
        milliseconds * 1_000_000
    }
}
