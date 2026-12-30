// MIT License
// Copyright (c) 2021-2026 LinearMouse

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

    func testSlowWheelWithoutModifierKeyAccumulatesFractionalLines() throws {
        let transformer = ModifierActionsTransformer(
            modifiers: .init(vertical: .init(unmodified: .changeSpeed(scale: 0.5))),
            zoomShortcut: Self.zoomShortcut
        )
        let context = EventTransformerContext(device: nil)
        func wheel() throws -> CGEvent {
            let event = try optionWheel(vertical: 1)
            event.flags = []
            return event
        }

        XCTAssertNil(try transformer.transform(wheel(), in: context))
        let event = try XCTUnwrap(transformer.transform(wheel(), in: context))
        XCTAssertEqual(ScrollWheelEventView(event).deltaY, 1)
        XCTAssertEqual(ScrollWheelEventView(event).deltaYPt, 10)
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

    private func wheelEvent(x: Double = 0, y: Double = 0, flags: CGEventFlags = []) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0
        ))
        event.flags = flags
        let view = ScrollWheelEventView(event)
        // Like a real wheel: a movement smaller than a line still reports one line.
        view.deltaX = Int64(x.rounded(.awayFromZero))
        view.deltaY = Int64(y.rounded(.awayFromZero))
        view.deltaXFixedPt = x
        view.deltaYFixedPt = y
        view.deltaXPt = x * 10
        view.deltaYPt = y * 10
        return event
    }

    private func redirectedPointerScroll(deltaX: Double) throws -> CGEvent {
        let movement = try XCTUnwrap(CGEvent(
            mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left
        ))
        movement.setDoubleValueField(.mouseEventDeltaX, value: deltaX)
        var scroll: CGEvent?
        PointerRedirectsToScrollTransformer.redirectToScroll(
            movement,
            warpPointer: { _ in },
            eventSink: { scroll = $0 }
        )
        let event = try XCTUnwrap(scroll)
        event.flags = []
        return event
    }

    func testUnmodifiedPinchZoomEndsOnlyWhenTheWheelStops() throws {
        var phases: [CGSGesturePhase] = []
        var magnifications: [Double] = []
        var endings: [(interval: TimeInterval, handler: () -> Void)] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(unmodified: .pinchZoom)),
            postPinchZoom: { phase, magnification in
                phases.append(phase)
                magnifications.append(magnification)
            },
            schedulePinchZoomEnd: { interval, handler in
                endings.append((interval, handler))
                return nil
            },
            zoomShortcut: Self.zoomShortcut
        )
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(wheelEvent(x: 2), in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed, .changed])
        XCTAssertEqual(magnifications, [0, 0.05, 0.1])
        // Every movement restarts the wait.
        XCTAssertEqual(endings.map(\.interval), [0.15, 0.15])

        try XCTUnwrap(endings.last).handler()
        XCTAssertEqual(phases, [.began, .changed, .changed, .ended])

        XCTAssertNil(try transformer.transform(wheelEvent(x: -1), in: .init(device: nil)))
        XCTAssertEqual(phases.suffix(2), [.began, .changed])
        XCTAssertEqual(try XCTUnwrap(magnifications.last), -0.05, accuracy: 1e-9)
        transformer.deactivate()
        XCTAssertEqual(phases.last, .ended)
    }

    func testUnmodifiedPinchZoomLeavesOtherInputAlone() throws {
        var pinches = 0
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(unmodified: .pinchZoom)),
            postPinchZoom: { _, _ in pinches += 1 },
            schedulePinchZoomEnd: { _, _ in nil },
            zoomShortcut: Self.zoomShortcut
        )
        func passes(_ event: CGEvent) -> Bool {
            transformer.transform(event, in: .init(device: nil)) != nil
        }
        XCTAssertTrue(try passes(wheelEvent(y: 1)), "main wheel")
        XCTAssertTrue(try passes(wheelEvent()), "no movement")
        for flag in [CGEventFlags.maskCommand, .maskShift, .maskAlternate, .maskControl] {
            XCTAssertTrue(try passes(wheelEvent(x: 1, flags: flag)), "modifier without its own action")
        }

        let synthetic = try wheelEvent(x: 1)
        synthetic.isLinearMouseSyntheticEvent = true
        XCTAssertTrue(passes(synthetic), "posted by LinearMouse")
        XCTAssertTrue(try passes(redirectedPointerScroll(deltaX: 20)), "pointer movement redirected to scroll")

        let trackpad = try wheelEvent(x: 1)
        ScrollWheelEventView(trackpad).scrollPhase = .changed
        XCTAssertTrue(passes(trackpad), "trackpad gesture")
        let momentum = try wheelEvent(x: 1)
        ScrollWheelEventView(momentum).momentumPhase = .continuous
        XCTAssertTrue(passes(momentum), "trackpad momentum")
        XCTAssertEqual(pinches, 0)
    }

    func testUnmodifiedWheelRunsTheOtherActions() throws {
        let simulator = RecordingModifierKeySimulator()
        func transform(_ action: Scheme.Scrolling.Modifiers.Action) throws -> CGEvent? {
            let transformer = ModifierActionsTransformer(
                modifiers: .init(horizontal: .init(unmodified: action)),
                keySimulator: simulator,
                zoomShortcut: Self.zoomShortcut
            )
            return try transformer.transform(wheelEvent(x: 2), in: .init(device: nil))
        }
        for action in [Scheme.Scrolling.Modifiers.Action.auto, .ignore] {
            let view = try ScrollWheelEventView(XCTUnwrap(transform(action)))
            XCTAssertEqual([view.deltaXPt, view.deltaYPt], [20, 0])
        }
        XCTAssertNil(try transform(.preventDefault))

        let swapped = try ScrollWheelEventView(XCTUnwrap(transform(.alterOrientation)))
        XCTAssertEqual([swapped.deltaXPt, swapped.deltaYPt], [0, 20])
        let faster = try ScrollWheelEventView(XCTUnwrap(transform(.changeSpeed(scale: 3))))
        XCTAssertEqual([faster.deltaXPt, faster.deltaYPt], [60, 0])

        XCTAssertTrue(simulator.modifiedPresses.isEmpty)
        XCTAssertNil(try transform(.zoom))
        XCTAssertFalse(simulator.modifiedPresses.isEmpty)
        XCTAssertTrue(simulator.modifiedPresses.allSatisfy(\.restoringModifierFlags.isEmpty))
    }

    func testModifierZoomStillCountsDetentsOnAWheelThatPinchesOnItsOwn() throws {
        let simulator = RecordingModifierKeySimulator()
        var pinches = 0
        let normalizer = LogitechHighResolutionWheelNormalizer(
            verticalMode: .lowResolution,
            horizontalMode: .lowResolutionWithModifierKey,
            highResolutionWheelMultiplier: { _ in 8 },
            now: { 0 }
        )
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(unmodified: .pinchZoom, command: .zoom)),
            keySimulator: simulator,
            postPinchZoom: { phase, _ in pinches += phase == .changed ? 1 : 0 },
            schedulePinchZoomEnd: { _, _ in nil },
            monotonicClock: { 0 },
            zoomShortcut: Self.zoomShortcut
        )
        func turnOneDetent(flags: CGEventFlags) throws {
            for _ in 0 ..< 8 {
                let event = try wheelEvent(x: 0.125, flags: flags)
                if let event = normalizer.transform(event, in: .init(device: nil)) {
                    XCTAssertNil(transformer.transform(event, in: .init(device: nil)))
                }
            }
        }
        try turnOneDetent(flags: .maskCommand)
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
        XCTAssertEqual(pinches, 0)
        try turnOneDetent(flags: [])
        XCTAssertEqual(simulator.modifiedPresses.count, 1)
        XCTAssertEqual(pinches, 8)
    }

    func testPinchZoomScaleAppliesToEveryPinchOfItsWheel() throws {
        var magnifications: [Double] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(
                vertical: .init(command: .pinchZoom),
                horizontal: .init(unmodified: .pinchZoom, command: .pinchZoomReversed, pinchZoomScale: 0.5)
            ),
            postPinchZoom: { phase, magnification in
                if phase == .changed {
                    magnifications.append(magnification)
                }
            },
            schedulePinchZoomEnd: { _, _ in nil },
            zoomShortcut: Self.zoomShortcut
        )
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1, flags: .maskCommand), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(wheelEvent(y: 1, flags: .maskCommand), in: .init(device: nil)))
        XCTAssertEqual(magnifications.count, 3)
        for (magnification, expected) in zip(magnifications, [0.025, -0.025, 0.05]) {
            XCTAssertEqual(magnification, expected, accuracy: 1e-6)
        }
    }

    func testScrollingMadeByLinearMouseDoesNotEndAnActivePinch() throws {
        var phases: [CGSGesturePhase] = []
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(unmodified: .pinchZoom)),
            postPinchZoom: { phase, _ in phases.append(phase) },
            schedulePinchZoomEnd: { _, _ in nil },
            zoomShortcut: Self.zoomShortcut
        )
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1), in: .init(device: nil)))
        // The tail of a smoothed main-wheel scroll.
        let smoothed = try wheelEvent(y: 1)
        smoothed.isLinearMouseSyntheticEvent = true
        XCTAssertNotNil(transformer.transform(smoothed, in: .init(device: nil)))
        XCTAssertNotNil(try transformer.transform(redirectedPointerScroll(deltaX: 20), in: .init(device: nil)))
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1), in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed, .changed])
        XCTAssertNotNil(try transformer.transform(wheelEvent(y: 1), in: .init(device: nil)))
        XCTAssertEqual(phases.last, .ended)
    }

    func testPinchZoomWithAModifierKeyEndsOnReleaseAndNotWhenIdle() throws {
        var phases: [CGSGesturePhase] = []
        var scheduledEndings = 0
        let transformer = ModifierActionsTransformer(
            modifiers: .init(horizontal: .init(unmodified: .pinchZoom, command: .pinchZoom)),
            postPinchZoom: { phase, _ in phases.append(phase) },
            schedulePinchZoomEnd: { _, _ in
                scheduledEndings += 1
                return nil
            },
            zoomShortcut: Self.zoomShortcut
        )
        XCTAssertNil(try transformer.transform(wheelEvent(x: 1, flags: .maskCommand), in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed])
        XCTAssertEqual(scheduledEndings, 0)

        let release = try XCTUnwrap(CGEvent(source: nil))
        release.type = .flagsChanged
        XCTAssertNotNil(transformer.transform(release, in: .init(device: nil)))
        XCTAssertEqual(phases, [.began, .changed, .ended])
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
}
