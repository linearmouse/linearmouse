// MIT License
// Copyright (c) 2021-2026 LinearMouse

import HIDPP
@testable import LinearMouse
import XCTest

final class LogitechThumbWheelScrollConverterTests: XCTestCase {
    private let context = EventTransformerContext(device: nil)

    /// A slow full turn, reported one unit at a time.
    private func fullTurn(naturalScrolling: Bool = false, direction: Int = 1) -> [CGEvent] {
        var converter = LogitechThumbWheelScrollConverter(info: .init(
            nativeResolution: 18, divertedResolution: 120, positiveRotationScrollsRight: true
        ))
        return (0 ..< 120).compactMap { _ in
            converter.makeEvent(rotation: direction, naturalScrolling: naturalScrolling)
        }
    }

    private func points(_ events: [CGEvent]) -> Double {
        events.reduce(0) { $0 + ScrollWheelEventView($1).deltaXPt }
    }

    func testFullTurnKeepsNativeStepDistanceInFinerMovements() {
        let events = fullTurn()

        XCTAssertGreaterThan(events.count, 100)
        XCTAssertEqual(points(events), -180, accuracy: 1)
        XCTAssertTrue(events.allSatisfy { ScrollWheelEventView($0).continuous })
        XCTAssertFalse(events.contains(where: \.isLinearMouseSyntheticEvent))
    }

    func testDirectionFollowsRotationAndNaturalScrolling() {
        XCTAssertGreaterThan(points(fullTurn(naturalScrolling: true)), 0)
        XCTAssertGreaterThan(points(fullTurn(direction: -1)), 0)
    }

    func testByLinesCountsWheelStepsInsteadOfEvents() {
        let transformer = LinearScrollingHorizontalTransformer(distance: .line(3))
        let events = fullTurn().compactMap { transformer.transform($0, in: context) }

        XCTAssertEqual(Double(events.reduce(0) { $0 + ScrollWheelEventView($1).deltaX }), -54, accuracy: 3)
        XCTAssertTrue(events.allSatisfy { abs(ScrollWheelEventView($0).deltaXFixedPt) >= 3 })
    }

    func testByPixelsKeepsConfiguredDistancePerStep() {
        for distance in [5, 36] {
            let transformer = LinearScrollingHorizontalTransformer(
                distance: .pixel(Decimal(distance))
            )
            let events = fullTurn().compactMap { transformer.transform($0, in: context) }

            XCTAssertEqual(points(events), Double(-18 * distance), accuracy: Double(distance))
        }
    }

    func testAccelerationAndSpeedApplyPerStep() {
        let transformer = ScrollingAccelerationSpeedAdjustmentTransformer(
            acceleration: .init(vertical: nil, horizontal: 0.5), speed: .init(vertical: nil, horizontal: 20)
        )
        let events = fullTurn().compactMap { transformer.transform($0, in: context) }

        // 18 steps of 10 * 0.5 + 20 points.
        XCTAssertEqual(points(events), -450, accuracy: 5)
    }

    func testVerticalHighResolutionNormalizerLeavesEventsAlone() {
        let normalizer = LogitechHighResolutionWheelNormalizer(
            verticalMode: .lowResolution, horizontalMode: .lowResolution
        ) { _ in 8 }
        let events = fullTurn()

        XCTAssertEqual(events.compactMap { normalizer.transform($0, in: context) }.count, events.count)
    }
}
