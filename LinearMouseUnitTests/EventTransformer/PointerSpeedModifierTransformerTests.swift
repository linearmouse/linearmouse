// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class PointerSpeedModifierTransformerTests: XCTestCase {
    private let context = EventTransformerContext(device: nil)

    private func movement(
        _ type: CGEventType = .mouseMoved,
        dx: Double = 1,
        dy: Double = -1,
        flags: CGEventFlags = [.maskAlternate]
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.type = type
        event.flags = flags
        event.location = CGPoint(x: 100, y: 100)
        event.setDoubleValueField(.mouseEventDeltaX, value: dx)
        event.setDoubleValueField(.mouseEventDeltaY, value: dy)
        return event
    }

    private static func testMovement(_ event: CGEvent) -> CGPoint? {
        CGPoint(
            x: event.getDoubleValueField(.mouseEventDeltaX),
            y: event.getDoubleValueField(.mouseEventDeltaY)
        )
    }

    func testAccelerationCurveHasSmoothBoundedGainAndPreservesSlowdown() {
        for maximum in [1.25, 2, 4] {
            let gains = stride(from: 0, through: 4000, by: 10).map {
                PointerSpeedModifierTransformer.movementScale(maximum: maximum, speed: Double($0))
            }
            XCTAssertEqual(gains[30], 1)
            XCTAssertEqual(gains[165], (1 + maximum) / 2)
            XCTAssertEqual(gains[300], maximum)
            XCTAssertEqual(gains.last, maximum)
            for (a, b) in zip(gains, gains.dropFirst()) {
                XCTAssertGreaterThanOrEqual(b, a)
                XCTAssertLessThan(b - a, 0.02)
            }
        }
        XCTAssertEqual(PointerSpeedModifierTransformer.movementScale(maximum: 0.25, speed: 5000), 0.25)
    }

    func testSustainedSpeedupContinuesBeyondTrialDistanceAndResetsAfterPause() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { _ in },
            pointerInput: Self.testMovement
        ) { point, _ in point }
        for index in 1 ... 40 {
            let event = try movement(dx: 25, dy: 0)
            event.timestamp = UInt64(index) * 8_000_000
            let output = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(output.location.x, 100 + CGFloat(index) * 50)
        }
        let slow = try movement(dx: 2, dy: 0)
        slow.timestamp = 800_000_000
        XCTAssertEqual(transformer.transform(slow, in: context)?.location.x, 102)
    }

    func testHighReportingRatesUseTheMeasuredInterval() throws {
        for interval: UInt64 in [1_000_000, 500_000, 250_000, 125_000] {
            let transformer = PointerSpeedModifierTransformer(
                modifier: .init(key: .option, scale: 4),
                warpPointer: { _ in },
                pointerInput: Self.testMovement
            ) { point, _ in point }
            // 8,000 points/s at each rate. Start with no movement to initialize the clock.
            let start = try movement(dx: 0, dy: 0)
            start.timestamp = 10_000_000
            _ = transformer.transform(start, in: context)
            let dx = Double(interval) / 125_000
            let event = try movement(dx: dx, dy: 0)
            event.timestamp = start.timestamp + interval
            let result = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), dx * 4)
        }
    }

    func testFirstAcceleratedReportKeepsNativeTrackingAfterReleaseOrPause() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { _ in },
            pointerInput: { _ in CGPoint(x: 5, y: 0) }
        ) { point, _ in point }
        for timestamp: UInt64 in [1, 200_000_001, 201_000_001] {
            let event = try movement(dx: 20, dy: 0)
            event.timestamp = timestamp
            let result = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertGreaterThanOrEqual(result.getDoubleValueField(.mouseEventDeltaX), 20)
            if timestamp == 200_000_001 {
                _ = try transformer.transform(movement(.flagsChanged, flags: []), in: context)
            }
        }
    }

    func testAccelerationDoesNotAmplifyPreviousCursorCorrections() throws {
        var targets: [CGPoint] = []
        var report = CGPoint(x: 1, y: -1)
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { targets.append($0) },
            pointerInput: { _ in report },
            constrain: { point, _ in point }
        )
        for index in 1 ... 64 {
            let event = try movement(dx: Double(index), dy: -Double(index))
            event.timestamp = UInt64(index) * 8_000_000
            let output = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(output.getDoubleValueField(.mouseEventDeltaX), 1)
            XCTAssertEqual(output.getDoubleValueField(.mouseEventDeltaY), -1)
        }
        XCTAssertEqual(targets.last, CGPoint(x: 164, y: 36))
        report = .zero
        let stationary = try movement(dx: 64, dy: -64)
        stationary.timestamp = 520_000_000
        _ = transformer.transform(stationary, in: context)
        XCTAssertEqual(targets.last, CGPoint(x: 164, y: 36))
    }

    func testSpeedupPreservesSlowTrackingAndRejectsOpposingFeedback() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { _ in },
            pointerInput: { _ in CGPoint(x: 12, y: 1) },
            constrain: { point, _ in point }
        )
        let event = try movement(dx: 5, dy: -32)
        let result = try XCTUnwrap(transformer.transform(event, in: context))
        XCTAssertEqual(result.location, CGPoint(x: 105, y: 100))
        XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), 5)
        XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaY), 0)
    }

    func testAccelerationPassesThroughWhenDeviceInputIsUnavailable() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .shift, scale: 4),
            warpPointer: { _ in XCTFail("Unexpected cursor warp") },
            pointerInput: { _ in nil }
        )
        let event = try movement(dx: 11, dy: -5, flags: .maskShift)
        XCTAssertIdentical(transformer.transform(event, in: context), event)
        XCTAssertEqual(event.location, CGPoint(x: 100, y: 100))
    }

    func testSystemCursorTracksQueuedEventsAndReanchorsAfterRelease() throws {
        var targets: [CGPoint] = []
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 0.25),
            warpPointer: { targets.append($0) },
            constrain: { point, _ in point }
        )
        for (index, type) in [CGEventType.mouseMoved, .leftMouseDragged].enumerated() {
            let event = try movement(type, dx: 8, dy: 0)
            event.timestamp = UInt64(index + 1) * 10_000_000
            let result = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(result.location, targets.last)
        }
        _ = try transformer.transform(movement(.flagsChanged, flags: []), in: context)
        _ = try transformer.transform(movement(dx: 8, dy: 0), in: context)
        XCTAssertEqual(targets.map(\.x), [102, 104, 102])
    }

    func testDeferredDragKeepsItsOriginalModifiersAfterRemapping() throws {
        final class BufferedDrag: EventTransformer {
            var replay: (() -> Void)?

            func needsDeferredEventContinuation(for event: CGEvent) -> Bool {
                event.type == .otherMouseDragged
            }

            func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
                guard event.type == .otherMouseDragged else {
                    return event
                }
                event.type = .leftMouseDragged
                event.flags = []
                replay = { context.deferredEventSink?(event) }
                return nil
            }
        }

        let buffer = BufferedDrag()
        var targets: [CGPoint] = []
        let pipeline: [EventTransformer] = [
            buffer,
            PointerSpeedModifierTransformer(
                modifier: .init(key: .option, scale: 0.25),
                warpPointer: { targets.append($0) }
            ) { point, _ in point }
        ]
        var replayed: CGEvent?
        let resolution = EventTransformerResolution(transformer: pipeline, context: context)
        let drag = try movement(.otherMouseDragged, dx: 8, dy: 0)
        XCTAssertNil(resolution.transform(drag) { replayed = $0 })
        XCTAssertNil(replayed)
        _ = try resolution.transform(movement(.flagsChanged, flags: []))
        let live = try movement(dx: 8, dy: 0)
        live.location = CGPoint(x: 400, y: 300)
        live.timestamp = drag.timestamp + 1_000_000
        _ = resolution.transform(live)
        buffer.replay?()
        XCTAssertEqual(targets, [CGPoint(x: 402, y: 300)])
        let next = try movement(dx: 8, dy: 0)
        next.timestamp = live.timestamp + 1_000_000
        _ = resolution.transform(next)
        XCTAssertEqual(targets.last, CGPoint(x: 404, y: 300))
        let result = try XCTUnwrap(replayed)
        XCTAssertEqual(result.flags, [])
        XCTAssertEqual(result.location, CGPoint(x: 102, y: 100))
        XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), 2)
    }

    func testOneReplayCarriesFractionsAcrossRoutesWithTheSameSpeed() throws {
        func stage(_ scale: Decimal) -> PointerSpeedModifierTransformer {
            PointerSpeedModifierTransformer(
                modifier: .init(key: .option, scale: scale),
                warpPointer: { _ in XCTFail("Only live motion may warp the cursor") }
            ) { point, _ in point }
        }
        let first = stage(0.25)
        let second = stage(0.25)
        var replay = context
        replay.replayBatch = .init()
        func drag(_ transformer: PointerSpeedModifierTransformer) throws -> Int64 {
            let event = try movement(.leftMouseDragged, dy: 0)
            let output = try XCTUnwrap(transformer.transform(event, in: replay))
            return output.getIntegerValueField(.mouseEventDeltaX)
        }

        XCTAssertEqual(try drag(first), 0)
        XCTAssertEqual(try drag(first), 0)
        first.deactivate()
        XCTAssertEqual(try drag(second) + drag(second), 1)

        // A different multiplier must not inherit the previous route's half point.
        XCTAssertEqual(try drag(second) + drag(second), 0)
        XCTAssertEqual(try drag(stage(0.5)), 0)
    }

    func testSeparateReplayBatchesReanchorEvenWhenTimestampsAreClose() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 0.25),
            warpPointer: { _ in XCTFail("Replays must not warp the cursor") }
        ) { point, _ in point }
        var replay = context
        replay.replayBatch = .init()
        for index in 0 ..< 3 {
            let event = try movement(.leftMouseDragged, dx: 8, dy: 0)
            event.timestamp = UInt64(index + 1) * 1_000_000
            if index == 2 {
                replay.replayBatch = .init()
                event.location = CGPoint(x: 500, y: 100)
            }
            let result = try XCTUnwrap(transformer.transform(event, in: replay))
            XCTAssertEqual(result.location.x, [102, 104, 502][index])
        }
    }

    func testSmallMovementsAccumulateIndependentlyAcrossBothAxes() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 0.25),
            warpPointer: { _ in }
        ) { point, _ in
            point
        }
        var total = CGPoint.zero
        for _ in 0 ..< 4 {
            let event = try XCTUnwrap(transformer.transform(movement(dy: -3), in: context))
            total.x += event.getDoubleValueField(.mouseEventDeltaX)
            total.y += event.getDoubleValueField(.mouseEventDeltaY)
        }
        XCTAssertEqual(total, CGPoint(x: 1, y: -3))
    }

    func testSpeedupKeepsDragTypeButtonsAndModifiers() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { _ in },
            pointerInput: Self.testMovement
        ) { point, _ in
            point
        }
        for type: CGEventType in [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            transformer.deactivate()
            let event = try movement(type, dx: -16, dy: 28, flags: [.maskAlternate, .maskShift])
            event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
            let result = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(result.type, type)
            XCTAssertEqual(result.flags, [.maskAlternate, .maskShift])
            XCTAssertEqual(result.getIntegerValueField(.mouseEventButtonNumber), 3)
            XCTAssertEqual(result.location, CGPoint(x: 68, y: 156))
            XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), -32)
            XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaY), 56)
        }
    }

    func testUnmodifiedAndSyntheticMotionAndOtherEventsPassThrough() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 0.25),
            warpPointer: { _ in }
        ) { point, _ in
            XCTFail("No pointer movement should be scaled")
            return point
        }
        let synthetic = try movement()
        synthetic.isLinearMouseSyntheticEvent = true
        for event in try [movement(flags: [.maskControl]), movement(.leftMouseDown), synthetic] {
            XCTAssertIdentical(transformer.transform(event, in: context), event)
            XCTAssertEqual(event.location, CGPoint(x: 100, y: 100))
        }
    }

    func testSpeedupAllowsCrossingBetweenDisplaysButStopsAtGaps() throws {
        let displays = [
            (CGRect(x: -200, y: 50, width: 200, height: 150), "Left"),
            (CGRect(x: 0, y: 0, width: 200, height: 200), "Right")
        ]
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 2),
            warpPointer: { _ in },
            pointerInput: Self.testMovement
        ) { point, original in
            ScreenManager.constrainedPointerLocation(point, from: original, displays: displays)
        }
        let crossing = try XCTUnwrap(transformer.transform(movement(dx: -60, dy: 0), in: context))
        XCTAssertEqual(crossing.location, CGPoint(x: -20, y: 100))

        transformer.deactivate()
        let gap = try XCTUnwrap(transformer.transform(movement(dx: -60, dy: -40), in: context))
        XCTAssertEqual(gap.location, CGPoint(x: 0, y: 20))
        XCTAssertEqual(gap.getDoubleValueField(.mouseEventDeltaX), -100)
        XCTAssertEqual(gap.getDoubleValueField(.mouseEventDeltaY), -80)
    }

    func testReleaseAndDeactivationDiscardRemainders() throws {
        let transformer = PointerSpeedModifierTransformer(
            modifier: .init(key: .option, scale: 0.4),
            warpPointer: { _ in }
        ) { point, _ in
            point
        }
        func firstMove() throws {
            let result = try XCTUnwrap(transformer.transform(movement(), in: context))
            XCTAssertEqual(result.location, CGPoint(x: 100, y: 100))
        }
        try firstMove()
        let release = try movement(.flagsChanged, flags: [])
        XCTAssertIdentical(transformer.transform(release, in: context), release)
        try firstMove()
        transformer.deactivate()
        try firstMove()
    }
}
