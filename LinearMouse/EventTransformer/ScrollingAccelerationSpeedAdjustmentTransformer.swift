// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation
import os.log

class ScrollingAccelerationSpeedAdjustmentTransformer: EventTransformer {
    var handlesPointerMotion: Bool {
        false
    }

    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "ScrollingAccelerationSpeedAdjustment"
    )

    private let acceleration: Scheme.Scrolling.Bidirectional<Decimal>
    private let speed: Scheme.Scrolling.Bidirectional<Decimal>
    private var pointDeltas = SmoothedScrollPointDeltaAccumulator()

    init(
        acceleration: Scheme.Scrolling.Bidirectional<Decimal>,
        speed: Scheme.Scrolling.Bidirectional<Decimal>
    ) {
        self.acceleration = acceleration
        self.speed = speed
    }

    func transform(_ event: CGEvent, in _: EventTransformerContext) -> CGEvent? {
        guard event.type == .scrollWheel else {
            return event
        }

        if event.isLinearMouseSyntheticEvent {
            return event
        }

        let scrollWheelEventView = ScrollWheelEventView(event)
        let deltaYSignum = scrollWheelEventView.deltaYSignum
        let deltaXSignum = scrollWheelEventView.deltaXSignum

        if event.isLinearMouseHighResolutionScrollEvent, deltaXSignum != 0 {
            adjustHighResolutionHorizontal(scrollWheelEventView)
            return event
        }

        if deltaYSignum != 0,
           let acceleration = acceleration.vertical?.asTruncatedDouble, acceleration != 1 {
            scrollWheelEventView.scale(factorY: acceleration)
            os_log("deltaY: acceleration=%{public}f", log: Self.log, type: .info, acceleration)
        }

        if deltaXSignum != 0,
           let acceleration = acceleration.horizontal?.asTruncatedDouble, acceleration != 1 {
            scrollWheelEventView.scale(factorX: acceleration)
            os_log("deltaX: acceleration=%{public}f", log: Self.log, type: .info, acceleration)
        }

        if deltaYSignum != 0,
           let speed = speed.vertical?.asTruncatedDouble, speed != 0 {
            let targetPt = scrollWheelEventView.deltaYPt + Double(deltaYSignum) * speed
            scrollWheelEventView.deltaY = deltaYSignum * max(1, Int64(abs(targetPt) / 10))
            scrollWheelEventView.deltaYPt = targetPt
            scrollWheelEventView.deltaYFixedPt = targetPt / 10
            // TODO: Test if ioHidScrollY needs to be modified.
            os_log("deltaY: speed=%{public}f", log: Self.log, type: .info, speed)
        }

        if deltaXSignum != 0,
           let speed = speed.horizontal?.asTruncatedDouble, speed != 0 {
            let targetPt = scrollWheelEventView.deltaXPt + Double(deltaXSignum) * speed
            scrollWheelEventView.deltaX = deltaXSignum * max(1, Int64(abs(targetPt) / 10))
            scrollWheelEventView.deltaXPt = targetPt
            scrollWheelEventView.deltaXFixedPt = targetPt / 10
            os_log("deltaX: speed=%{public}f", log: Self.log, type: .info, speed)
        }

        os_log("newValue=%{public}@", log: Self.log, type: .info, String(describing: scrollWheelEventView.matrixValue))

        return event
    }

    /// Speed adds a fixed distance per wheel step. Scale it down for a fraction of a
    /// step, and carry the fraction of a point that a scroll event cannot store.
    private func adjustHighResolutionHorizontal(_ view: ScrollWheelEventView) {
        let steps = max(-1, min(1, view.deltaXFixedPt))
        let targetPt = view.deltaXPt * (acceleration.horizontal?.asTruncatedDouble ?? 1)
            + steps * (speed.horizontal?.asTruncatedDouble ?? 0)
        view.deltaX = Int64(targetPt / 10)
        view.deltaXPt = pointDeltas.horizontalPointDelta(for: targetPt)
        view.deltaXFixedPt = targetPt / 10
    }
}
