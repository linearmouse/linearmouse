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
        event.location = CGPoint(x: 100 + dx, y: 100 + dy)
        event.setDoubleValueField(.mouseEventDeltaX, value: dx)
        event.setDoubleValueField(.mouseEventDeltaY, value: dy)
        return event
    }

    func testDeferredDragKeepsItsOriginalModifiersAfterRemapping() throws {
        final class BufferedDrag: EventTransformer {
            var replay: (() -> Void)?

            func needsDeferredEventContinuation(for _: CGEvent) -> Bool { true }

            func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
                event.type = .leftMouseDragged
                event.flags = []
                replay = { context.deferredEventSink?(event) }
                return nil
            }
        }

        let buffer = BufferedDrag()
        let pipeline: [EventTransformer] = [
            buffer,
            PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 0.25)) { point, _ in point }
        ]
        var replayed: CGEvent?
        let resolution = EventTransformerResolution(transformer: pipeline, context: context)
        let drag = try movement(.otherMouseDragged, dx: 8, dy: 0)
        XCTAssertNil(resolution.transform(drag) { replayed = $0 })
        XCTAssertNil(replayed)
        buffer.replay?()
        let result = try XCTUnwrap(replayed)
        XCTAssertEqual(result.flags, [])
        XCTAssertEqual(result.location, CGPoint(x: 102, y: 100))
        XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), 2)
    }

    func testSmallMovementsAccumulateIndependentlyAcrossBothAxes() throws {
        let transformer = PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 0.25)) { point, _ in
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
        let transformer = PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 2)) { point, _ in
            point
        }
        for type: CGEventType in [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            let event = try movement(type, dx: -4, dy: 7, flags: [.maskAlternate, .maskShift])
            event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
            let result = try XCTUnwrap(transformer.transform(event, in: context))
            XCTAssertEqual(result.type, type)
            XCTAssertEqual(result.flags, [.maskAlternate, .maskShift])
            XCTAssertEqual(result.getIntegerValueField(.mouseEventButtonNumber), 3)
            XCTAssertEqual(result.location, CGPoint(x: 92, y: 114))
            XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaX), -8)
            XCTAssertEqual(result.getDoubleValueField(.mouseEventDeltaY), 14)
        }
    }

    func testUnmodifiedAndSyntheticMotionAndOtherEventsPassThrough() throws {
        let transformer = PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 0.25)) { point, _ in
            XCTFail("No pointer movement should be scaled")
            return point
        }
        let synthetic = try movement()
        synthetic.isLinearMouseSyntheticEvent = true
        for event in try [movement(flags: [.maskControl]), movement(.leftMouseDown), synthetic] {
            XCTAssertIdentical(transformer.transform(event, in: context), event)
            XCTAssertEqual(event.location, CGPoint(x: 101, y: 99))
        }
    }

    func testSpeedupAllowsCrossingBetweenDisplaysButStopsAtGaps() throws {
        let displays = [
            (CGRect(x: -200, y: 50, width: 200, height: 150), "Left"),
            (CGRect(x: 0, y: 0, width: 200, height: 200), "Right")
        ]
        let transformer = PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 2)) { point, original in
            ScreenManager.constrainedPointerLocation(point, from: original, displays: displays)
        }
        let crossing = try XCTUnwrap(transformer.transform(movement(dx: -60, dy: 0), in: context))
        XCTAssertEqual(crossing.location, CGPoint(x: -20, y: 100))

        let gap = try XCTUnwrap(transformer.transform(movement(dx: -60, dy: -40), in: context))
        XCTAssertEqual(gap.location, CGPoint(x: 0, y: 20))
        XCTAssertEqual(gap.getDoubleValueField(.mouseEventDeltaX), -100)
        XCTAssertEqual(gap.getDoubleValueField(.mouseEventDeltaY), -80)
    }

    func testReleaseAndDeactivationDiscardRemainders() throws {
        let transformer = PointerSpeedModifierTransformer(modifier: .init(key: .option, scale: 0.4)) { point, _ in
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
