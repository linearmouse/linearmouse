// MIT License
// Copyright (c) 2021-2027 LinearMouse

import GestureKit
import KeyKit
@testable import LinearMouse
import XCTest

private final class RecordingModifierKeySimulator: KeySimulating {
    struct ModifiedPress: Equatable {
        let keyCode: CGKeyCode
        let modifierFlags: CGEventFlags
        let restoringModifierFlags: CGEventFlags
    }

    private(set) var unmodifiedPresses: [[Key]] = []
    private(set) var modifiedPresses: [ModifiedPress] = []

    func down(keys _: [Key], tap _: CGEventTapLocation?) throws {}
    func up(keys _: [Key], tap _: CGEventTapLocation?) throws {}

    func press(keys: [Key], tap _: CGEventTapLocation?) throws {
        unmodifiedPresses.append(keys)
    }

    func press(keys _: [Key], modifierFlags _: CGEventFlags, tap _: CGEventTapLocation?) throws {
        XCTFail("Zoom should send a resolved physical shortcut")
    }

    func press(
        keys _: [Key],
        modifierFlags _: CGEventFlags,
        restoringModifierFlags _: CGEventFlags,
        tap _: CGEventTapLocation?
    ) throws {
        XCTFail("Zoom should send a resolved physical shortcut")
    }

    func press(
        keyCode: CGKeyCode,
        modifierFlags: CGEventFlags,
        restoringModifierFlags: CGEventFlags,
        tap _: CGEventTapLocation?
    ) throws {
        modifiedPresses.append(.init(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            restoringModifierFlags: restoringModifierFlags
        ))
    }

    func reset() {}

    func modifiedCGEventFlags(of _: CGEvent) -> CGEventFlags? {
        nil
    }
}

final class ModifierActionsTransformerTests: XCTestCase {
    /// A layout where zoom-out is not on the US minus key, and zoom-in needs Shift.
    private static func zoomShortcut(zoomIn: Bool) -> KeyEquivalentResolver.Shortcut? {
        .init(keyCode: zoomIn ? 24 : 44, modifierFlags: zoomIn ? [.maskCommand, .maskShift] : .maskCommand)
    }

    func testModifierActions() throws {
        var event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 2,
            wheel3: 0
        ))
        let modifiers = Scheme.Scrolling.Modifiers(
            command: .auto,
            shift: .alterOrientation,
            option: .changeSpeed(scale: 2),
            control: .changeSpeed(scale: 3)
        )
        let transformer = ModifierActionsTransformer(modifiers: .init(vertical: modifiers, horizontal: modifiers))
        event.flags = .maskCommand
        event.flags.insert(.maskShift)
        event.flags.insert(.maskAlternate)
        event.flags.insert(.maskControl)
        event = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        var view = ScrollWheelEventView(event)
        XCTAssertEqual(view.deltaX, 6)
        XCTAssertEqual(view.deltaY, 12)

        event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 1,
            wheel2: 2,
            wheel3: 0
        ))
        event.flags = .maskCommand
        event.flags.insert(.maskShift)
        event.flags.insert(.maskAlternate)
        event = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        view = ScrollWheelEventView(event)
        XCTAssertEqual(view.deltaX, 2)
        XCTAssertEqual(view.deltaY, 4)
    }

    func testSlowWheelAccumulatesFractionalLinesIndependentlyOnEachAxis() throws {
        let modifiers = Scheme.Scrolling.Modifiers(option: .changeSpeed(scale: 0.5))
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { 0 },
            zoomShortcut: Self.zoomShortcut
        )
        let context = EventTransformerContext(device: nil)
        XCTAssertNil(try transformer.transform(optionWheel(vertical: 1), in: context))
        XCTAssertNil(try transformer.transform(optionWheel(horizontal: -1), in: context))

        let event = try XCTUnwrap(transformer.transform(optionWheel(vertical: 1), in: context))
        XCTAssertEqual(event.flags, [])
        let view = ScrollWheelEventView(event)
        XCTAssertEqual(view.deltaY, 1)
        XCTAssertEqual(view.deltaYPt, 10)
        XCTAssertEqual(view.deltaYFixedPt, 1)
        let horizontal = try XCTUnwrap(transformer.transform(optionWheel(horizontal: -1), in: context))
        XCTAssertEqual(ScrollWheelEventView(horizontal).deltaX, -1)
    }

    func testSlowWheelPreservesAdjustedPointAndFixedPointTotals() throws {
        let context = EventTransformerContext(device: nil)
        let adjust = ScrollingAccelerationSpeedAdjustmentTransformer(
            acceleration: .init(),
            speed: .init(vertical: 5, horizontal: 5)
        )
        let modifiers = Scheme.Scrolling.Modifiers(option: .changeSpeed(scale: 0.5))
        let slow = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            zoomShortcut: Self.zoomShortcut
        )

        // A speed offset turns 1 and 3 lines into 15 and 35 points. Test both orders:
        // a suppressed tick followed by a larger one, and a partially emitted tick.
        for ticks: [Int32] in [[1, 3], [3, 1]] {
            var lines: Int64 = 0
            var points = 0.0
            var fixed = 0.0
            for tick in ticks {
                let event = try optionWheel(vertical: tick, horizontal: -tick)
                let adjusted = try XCTUnwrap(adjust.transform(event, in: context))
                guard let output = slow.transform(adjusted, in: context) else {
                    continue
                }
                let view = ScrollWheelEventView(output)
                XCTAssertEqual(view.deltaX, -view.deltaY)
                XCTAssertEqual(view.deltaXPt, -view.deltaYPt)
                XCTAssertEqual(view.deltaXFixedPt, -view.deltaYFixedPt, accuracy: 0.0001)
                lines += view.deltaY
                points += view.deltaYPt
                fixed += view.deltaYFixedPt
            }
            XCTAssertEqual(lines, 2)
            XCTAssertEqual(points, 25)
            XCTAssertEqual(fixed, 2.5, accuracy: 0.0001)
        }
    }

    func testSlowWheelKeepsHalfLinesAcrossPausesWhileOptionIsHeld() throws {
        var now: UInt64 = 0
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: .init(option: .changeSpeed(scale: 0.5))),
            monotonicClock: { now },
            zoomShortcut: Self.zoomShortcut
        )
        let context = EventTransformerContext(device: nil)
        for pause: UInt64 in [600_000_000, 5_000_000_000] {
            XCTAssertNil(try transformer.transform(optionWheel(vertical: 1), in: context))
            now += pause
            let event = try XCTUnwrap(transformer.transform(optionWheel(vertical: 1), in: context))
            XCTAssertEqual(ScrollWheelEventView(event).deltaY, 1)
        }
    }

    func testSlowdownPrecedesZoomWhenBothModifiersAreHeld() throws {
        for action: Scheme.Scrolling.Modifiers.Action in [.zoom, .zoomReversed] {
            let simulator = RecordingModifierKeySimulator()
            let transformer = ModifierActionsTransformer(
                modifiers: .init(vertical: .init(command: .changeSpeed(scale: 0.5), option: action)),
                keySimulator: simulator,
                highResolutionWheelMultiplier: { _ in 8 },
                monotonicClock: { 0 },
                zoomShortcut: Self.zoomShortcut
            )
            // Each sample starts at half a detent. After scaling, two samples reach the zoom threshold.
            for expectedCount in [0, 1] {
                let event = try optionWheel(vertical: 1)
                event.flags.insert(.maskCommand)
                let view = ScrollWheelEventView(event)
                view.deltaYFixedPt = 0.5
                view.deltaYPt = 5
                view.ioHidScrollY = 0
                XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
                XCTAssertEqual(view.deltaYFixedPt, 0.25, accuracy: 0.001)
                XCTAssertEqual(simulator.modifiedPresses.count, expectedCount)
            }
        }
    }

    func testSlowWheelDiscardsFractionsWhenDirectionOrModifiersChangeOrRouteDeactivates() throws {
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: .init(option: .changeSpeed(scale: 0.5))),
            monotonicClock: { 0 },
            zoomShortcut: Self.zoomShortcut
        )
        let context = EventTransformerContext(device: nil)
        XCTAssertNil(try transformer.transform(optionWheel(vertical: 1), in: context))
        XCTAssertNil(try transformer.transform(optionWheel(vertical: -1), in: context))
        let release = try XCTUnwrap(CGEvent(source: nil))
        release.type = .flagsChanged
        release.flags = []
        XCTAssertNotNil(transformer.transform(release, in: context))
        XCTAssertNil(try transformer.transform(optionWheel(vertical: -1), in: context))
        transformer.deactivate()
        XCTAssertNil(try transformer.transform(optionWheel(vertical: -1), in: context))
        let unmodified = try optionWheel(vertical: -1)
        unmodified.flags = []
        XCTAssertNotNil(transformer.transform(unmodified, in: context))
        XCTAssertNil(try transformer.transform(optionWheel(vertical: -1), in: context))
    }

    private func optionWheel(vertical: Int32 = 0, horizontal: Int32 = 0) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: vertical,
            wheel2: horizontal,
            wheel3: 0
        ))
        event.flags = .maskAlternate
        let view = ScrollWheelEventView(event)
        view.deltaXFixedPt = Double(horizontal)
        view.deltaYFixedPt = Double(vertical)
        view.deltaXPt = Double(horizontal) * 10
        view.deltaYPt = Double(vertical) * 10
        return event
    }

    func testZoomAttachesCommandWithoutPressingCommandKey() throws {
        let keySimulator = RecordingModifierKeySimulator()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(command: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: keySimulator,
            monotonicClock: { now },
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = .maskCommand

        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
        now = 300_000_000
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -1)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -1)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: -10)
        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))

        XCTAssertTrue(keySimulator.unmodifiedPresses.isEmpty)
        XCTAssertEqual(
            keySimulator.modifiedPresses,
            [
                .init(
                    keyCode: 24,
                    modifierFlags: [.maskCommand, .maskShift],
                    restoringModifierFlags: .maskCommand
                ),
                .init(
                    keyCode: 44,
                    modifierFlags: .maskCommand,
                    restoringModifierFlags: .maskCommand
                )
            ]
        )
    }

    func testZoomStepsOncePerWheelEventWithoutSharingTheCommandCooldown() throws {
        let simulator = RecordingModifierKeySimulator()
        let throttle = ScrollActionThrottle()
        let recognizer = ScrollActionRecognizer(throttle: throttle)
        let input = ScrollInput(axis: .vertical, delta: 1, units: .detents)
        XCTAssertEqual(recognizer.consume(input, mapping: 0, repeats: false, at: 0), 1)
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            monotonicClock: { now },
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        for index in 1 ... 5 {
            now = UInt64(index) * 20_000_000
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
            XCTAssertEqual(simulator.modifiedPresses.count, index)
        }
        // Zooming neither checks nor advances the cooldown of mapped commands.
        XCTAssertEqual(recognizer.consume(input, mapping: 0, repeats: false, at: 300_000_000), 1)
    }

    func testZoomStepsOncePerSideWheelEventRegardlessOfAcceleration() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 1, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        for fixed in [0.1, 2.07, 8.29] {
            view.deltaXFixedPt = fixed
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertEqual(simulator.modifiedPresses.count, 3)
    }

    func testZoomStepsByHighResolutionDetentWhenGivenAMultiplier() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            highResolutionWheelMultiplier: { _ in 8 },
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.deltaYFixedPt = 1.0 / 8
        view.deltaYPt = 1.25
        view.ioHidScrollY = 0
        // Half a detent starts, then every full detent: 4, 12, 20 of 24 pieces.
        for _ in 0 ..< 24 {
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertEqual(simulator.modifiedPresses.count, 3)
    }

    func testZoomStepsEvery32PointsOfContinuousInput() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 4, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 4
        view.scrollPhase = .began
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        view.scrollPhase = .changed
        for _ in 1 ..< 36 {
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        // 144 points: 16, 48, 80, 112, 144.
        XCTAssertEqual(simulator.modifiedPresses.count, 5)
    }

    func testZoomMomentumStaysConsumedAfterModifierReleaseAndOnAnotherRoute() throws {
        let simulator = RecordingModifierKeySimulator()
        let ownership = ScrollGestureOwnership()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            scrollGesture: ownership,
            zoomShortcut: Self.zoomShortcut
        )
        let pipeline: [EventTransformer] = [ScrollGestureTransformer(ownership: ownership), transformer]
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 16, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
        event.flags = []
        let view = ScrollWheelEventView(event)
        view.momentumPhase = .begin
        XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        let next = ScrollGestureTransformer(ownership: ownership)
        XCTAssertNil(next.transform(event, in: .init(device: nil)))
        view.momentumPhase = .end
        XCTAssertNil(next.transform(event, in: .init(device: nil)))
        view.momentumPhase = .none
        view.scrollPhase = .began
        XCTAssertNotNil(pipeline.transform(event, in: .init(device: nil)))
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
    }

    func testDirectScrollingAfterReleasingZoomModifierRestoresNativeMomentum() throws {
        let simulator = RecordingModifierKeySimulator()
        let ownership = ScrollGestureOwnership()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            scrollGesture: ownership,
            zoomShortcut: Self.zoomShortcut
        )
        let pipeline: [EventTransformer] = [ScrollGestureTransformer(ownership: ownership), transformer]
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 16, wheel2: 0, wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.momentumPhase = .none
        view.scrollPhase = .changed
        event.flags = .maskControl
        XCTAssertNil(pipeline.transform(event, in: .init(device: nil)))
        XCTAssertTrue(ownership.isOwned)
        event.flags = []
        XCTAssertNotNil(pipeline.transform(event, in: .init(device: nil)))
        XCTAssertFalse(ownership.isOwned)
        view.scrollPhase = nil
        view.momentumPhase = .begin
        XCTAssertNotNil(pipeline.transform(event, in: .init(device: nil)))
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
    }

    func testZoomDiscardsProgressAtMovementFreeGestureBoundaries() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 12
        view.scrollPhase = .began
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        let boundary = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 0, wheel2: 0, wheel3: 0
        ))
        boundary.flags = .maskControl
        for phase: CGScrollPhase in [.ended, .began] {
            ScrollWheelEventView(boundary).scrollPhase = phase
            XCTAssertNotNil(transformer.transform(boundary, in: .init(device: nil)))
        }
        view.deltaYPt = 4
        view.scrollPhase = .changed
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertTrue(simulator.modifiedPresses.isEmpty)
    }

    func testZoomDiscardsProgressAtBoundariesWhileTheModifierIsReleased() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 12
        event.flags = .maskControl
        view.scrollPhase = .began
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        event.flags = []
        for phase: CGScrollPhase in [.ended, .began] {
            view.scrollPhase = phase
            XCTAssertNotNil(transformer.transform(event, in: .init(device: nil)))
        }
        event.flags = .maskControl
        view.deltaYPt = 4
        view.scrollPhase = .changed
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertTrue(simulator.modifiedPresses.isEmpty)
    }

    func testZoomDiscardsProgressWhenDeactivated() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 12, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 12
        view.scrollPhase = .changed
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        transformer.deactivate()
        view.deltaYPt = 4
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertTrue(simulator.modifiedPresses.isEmpty)
    }

    func testZoomIgnoresMomentum() throws {
        let simulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(control: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskControl
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        ScrollWheelEventView(event).momentumPhase = .begin
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
    }

    func testZoomRestoresNonCommandTriggerModifier() throws {
        let keySimulator = RecordingModifierKeySimulator()
        let modifiers = Scheme.Scrolling.Modifiers(option: .zoom)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            keySimulator: keySimulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        let leftOptionFlag = CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))
        event.flags = [.maskAlternate, leftOptionFlag]

        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
        XCTAssertEqual(
            keySimulator.modifiedPresses,
            [
                .init(
                    keyCode: 24,
                    modifierFlags: [.maskCommand, .maskShift],
                    restoringModifierFlags: [.maskAlternate, leftOptionFlag]
                )
            ]
        )
    }

    func testHorizontalPinchZoomFollowsTheSideWheelUntilTheModifierIsReleased() throws {
        var phases: [CGSGesturePhase] = []
        var magnifications: [Double] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(control: .pinchZoom)),
            postPinchZoom: { phase, magnification in
                phases.append(phase)
                magnifications.append(magnification)
            },
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 1, wheel3: 0
        ))
        event.flags = .maskControl
        let view = ScrollWheelEventView(event)
        view.deltaXPt = 10
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        view.deltaX = -1
        view.deltaXPt = -20
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))

        let release = try XCTUnwrap(CGEvent(source: nil))
        release.type = .flagsChanged
        XCTAssertNotNil(transformer.transform(release, in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed, .changed, .ended])
        XCTAssertEqual(magnifications, [0, 0.05, -0.1, 0])
    }

    func testOrientationChangeDoesNotRestartPinchOnTheSameWheel() throws {
        var phases: [CGSGesturePhase] = []
        var magnifications: [Double] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(shift: .alterOrientation, control: .pinchZoom)),
            postPinchZoom: { phase, magnification in
                phases.append(phase)
                magnifications.append(magnification)
            },
            zoomShortcut: Self.zoomShortcut
        )
        for _ in 0 ..< 2 {
            let event = try XCTUnwrap(CGEvent(
                scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 1, wheel3: 0
            ))
            event.flags = [.maskShift, .maskControl]
            ScrollWheelEventView(event).deltaXPt = 10
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertEqual(phases, [.began, .changed, .changed])
        XCTAssertEqual(magnifications, [0, 0.05, 0.05])
    }

    func testPinchZoomUsesEachAxisDirectionWhileTheModifierStaysHeld() throws {
        var phases: [CGSGesturePhase] = []
        var magnifications: [Double] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: .init(option: .pinchZoom), horizontal: .init(option: .pinchZoomReversed)),
            postPinchZoom: { phase, magnification in
                phases.append(phase)
                magnifications.append(magnification)
            },
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 10, wheel3: 0
        ))
        event.flags = .maskAlternate
        let view = ScrollWheelEventView(event)
        view.deltaXPt = 10
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        // The vertical mapping takes precedence on diagonal input.
        view.deltaYPt = 20
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed, .ended, .began, .changed])
        XCTAssertEqual(magnifications, [0, -0.05, 0, 0, 0.1])
    }

    func testHorizontalReversedZoomUsesTheOppositeResolvedShortcut() throws {
        let simulator = RecordingModifierKeySimulator()
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: nil, horizontal: .init(control: .zoomReversed)),
            keySimulator: simulator,
            zoomShortcut: Self.zoomShortcut
        )
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 1,
            wheel3: 0
        ))
        event.flags = .maskControl

        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(simulator.modifiedPresses, [
            .init(keyCode: 44, modifierFlags: .maskCommand, restoringModifierFlags: .maskControl)
        ])
    }

    func testZoomDoesNotSendAnOldOrGuessedShortcutWhileLayoutIsUnresolved() throws {
        let simulator = RecordingModifierKeySimulator()
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: .init(command: .zoom), horizontal: nil),
            keySimulator: simulator
        ) { _ in nil }
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: 1,
            wheel2: 0,
            wheel3: 0
        ))
        event.flags = .maskCommand

        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertTrue(simulator.modifiedPresses.isEmpty)
        XCTAssertTrue(simulator.unmodifiedPresses.isEmpty)
    }

    func testChangeVolumeUsesScrollDirectionAndConsumesMovement() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        let modifiers = Scheme.Scrolling.Modifiers(control: .changeVolume)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers)
        ) { commands.append($0) }

        let up = try scrollEvent(vertical: 1)
        up.flags = .maskControl
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertEqual(commands, [.volumeUp])

        let down = try scrollEvent(vertical: -1)
        down.flags = .maskControl
        XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
        XCTAssertEqual(commands, [.volumeUp, .volumeDown])

        let momentum = try scrollEvent(vertical: 1)
        momentum.flags = .maskControl
        ScrollWheelEventView(momentum).momentumPhase = .begin
        XCTAssertNil(transformer.transform(momentum, in: .init(device: nil)))
        XCTAssertEqual(commands, [.volumeUp, .volumeDown])
    }

    func testChangeBrightnessUsesHorizontalSideWheel() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(option: .changeBrightness)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }

        let left = try scrollEvent(horizontal: 1)
        left.flags = .maskAlternate
        XCTAssertNil(transformer.transform(left, in: .init(device: nil)))
        // The second pulse of the same physical detent is coalesced.
        now = 30_000_000
        XCTAssertNil(transformer.transform(left, in: .init(device: nil)))
        XCTAssertEqual(commands, [.brightnessDown])

        now = 60_000_000
        let right = try scrollEvent(horizontal: -1)
        right.flags = .maskAlternate
        XCTAssertNil(transformer.transform(right, in: .init(device: nil)))
        XCTAssertEqual(commands, [.brightnessDown, .brightnessUp])
    }

    func testSwitchDesktopIsThrottledPerAxis() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(command: .switchDesktop)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }
        let event = try scrollEvent(horizontal: 1)
        event.flags = .maskCommand

        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft])

        now = 30_000_000
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft])

        now = 60_000_000
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft, .spaceLeft])

        now = 700_000_000
        let reverse = try scrollEvent(horizontal: -1)
        reverse.flags = .maskCommand
        XCTAssertNil(transformer.transform(reverse, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft, .spaceLeft, .spaceRight])
    }

    func testCommandCooldownAndMissionControlSurviveRouteChanges() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let state = ModifierActionsTransformer.CommandState()
        let modifiers = Scheme.Scrolling.Modifiers(command: .switchDesktop, shift: .missionControl)
        func route() -> ModifierActionsTransformer {
            ModifierActionsTransformer(
                modifiers: .init(vertical: modifiers, horizontal: modifiers),
                commandState: state,
                monotonicClock: { now }
            ) { commands.append($0) }
        }

        let first = route()
        let wheel = try scrollEvent(vertical: 1)
        wheel.flags = .maskCommand
        let gesture = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 32, wheel2: 0, wheel3: 0
        ))
        gesture.flags = .maskCommand
        let view = ScrollWheelEventView(gesture)
        view.deltaYPt = 32
        view.scrollPhase = .changed
        XCTAssertNil(first.transform(wheel, in: .init(device: nil)))
        XCTAssertNil(first.transform(gesture, in: .init(device: nil)))
        wheel.flags = .maskShift
        XCTAssertNil(first.transform(wheel, in: .init(device: nil)))
        first.deactivate()

        now = 30_000_000
        let second = route()
        XCTAssertNil(second.transform(wheel, in: .init(device: nil)))
        wheel.flags = .maskCommand
        XCTAssertNil(second.transform(wheel, in: .init(device: nil)))
        XCTAssertNil(second.transform(gesture, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft, .spaceLeft, .missionControl])

        state.reset()
        commands.removeAll()
        XCTAssertNil(second.transform(wheel, in: .init(device: nil)))
        XCTAssertNil(second.transform(gesture, in: .init(device: nil)))
        wheel.flags = .maskShift
        XCTAssertNil(second.transform(wheel, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft, .spaceLeft, .missionControl])
    }

    func testMissionControlWaitsForGestureEndAcrossLongPauses() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(shift: .missionControl)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 32, wheel2: 0, wheel3: 0
        ))
        event.flags = .maskShift
        let view = ScrollWheelEventView(event)
        view.deltaYPt = 32
        view.scrollPhase = .began
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        now = 400_000_000
        view.scrollPhase = .changed
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])

        for phase in [CGScrollPhase.ended, .cancelled] {
            view.scrollPhase = phase
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
            view.scrollPhase = .changed
            XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        }
        XCTAssertEqual(commands, [.missionControl, .missionControl, .missionControl])
    }

    func testPulseCoalescingIsIndependentForEachAction() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(option: .changeBrightness, control: .changeVolume)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }
        let event = try scrollEvent(horizontal: -1)
        event.flags = .maskControl
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        now = 30_000_000
        event.flags = .maskAlternate
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        event.flags = .maskControl
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.volumeUp, .brightnessUp])
    }

    func testMissionControlTriggersOncePerScrollBurst() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(shift: .missionControl)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }

        let up = try scrollEvent(vertical: 1)
        up.flags = .maskShift
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])

        now = 100_000_000
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        now = 200_000_000
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])

        now = 500_000_000
        let down = try scrollEvent(vertical: -1)
        down.flags = .maskShift
        XCTAssertNil(transformer.transform(down, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl, .appExpose])
    }

    func testMissionControlIgnoresZeroDeltaEventsBeforeGesture() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(shift: .missionControl)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }

        let empty = try scrollEvent(vertical: 0, horizontal: 0)
        empty.flags = .maskShift
        XCTAssertNil(transformer.transform(empty, in: .init(device: nil)))
        XCTAssertTrue(commands.isEmpty)

        now = 100_000_000
        let up = try scrollEvent(vertical: 1)
        up.flags = .maskShift
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])
    }

    func testMissionControlSharesSuppressionAcrossAxes() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(shift: .missionControl)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }

        let up = try scrollEvent(vertical: 1)
        up.flags = .maskShift
        XCTAssertNil(transformer.transform(up, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])

        now = 100_000_000
        let sideways = try scrollEvent(horizontal: -1)
        sideways.flags = .maskShift
        XCTAssertNil(transformer.transform(sideways, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl])

        now = 500_000_000
        XCTAssertNil(transformer.transform(sideways, in: .init(device: nil)))
        XCTAssertEqual(commands, [.missionControl, .appExpose])
    }

    func testSwitchDesktopThrottlesContinuousInput() throws {
        var commands = [ModifierActionsTransformer.ScrollActionCommand]()
        var now: UInt64 = 0
        let modifiers = Scheme.Scrolling.Modifiers(shift: .switchDesktop)
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: modifiers, horizontal: modifiers),
            monotonicClock: { now }
        ) { commands.append($0) }
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ))
        let view = ScrollWheelEventView(event)
        view.deltaXPt = 32
        view.deltaXFixedPt = 32
        view.scrollPhase = .changed
        event.flags = .maskShift

        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft])

        now = 100_000_000
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft])

        now = 300_000_000
        XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
        XCTAssertEqual(commands, [.spaceLeft, .spaceLeft])
    }

    private func scrollEvent(vertical: Int32 = 0, horizontal: Int32 = 0) throws -> CGEvent {
        try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: vertical,
            wheel2: horizontal,
            wheel3: 0
        ))
    }
}
