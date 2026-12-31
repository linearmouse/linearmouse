// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import Foundation
import HIDPP

/// Turns diverted side wheel rotation into pixel scroll events. One native
/// wheel step stays one line (10 points), split into finer movements.
struct LogitechThumbWheelScrollConverter {
    private static let pointsPerNativeStep = 10.0

    let info: ThumbWheel.Info
    private var pointDeltas = SmoothedScrollPointDeltaAccumulator()

    init(info: ThumbWheel.Info) {
        self.info = info
    }

    /// macOS applies natural scrolling only to events from the HID driver.
    static var isNaturalScrollingEnabled: Bool {
        UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
    }

    mutating func makeEvent(rotation: Int, naturalScrolling: Bool) -> CGEvent? {
        let steps = Double(rotation) * Double(info.nativeResolution) / Double(info.divertedResolution)
        // A positive horizontal delta scrolls left.
        let scrollsLeft = info.positiveRotationScrollsRight == naturalScrolling
        let points = pointDeltas.horizontalPointDelta(
            for: (scrollsLeft ? steps : -steps) * Self.pointsPerNativeStep
        )
        guard points != 0,
              let event = CGEvent(
                  scrollWheelEvent2Source: nil,
                  units: .pixel,
                  wheelCount: 2,
                  wheel1: 0,
                  wheel2: Int32(points),
                  wheel3: 0
              ) else {
            return nil
        }
        event.isLinearMouseHighResolutionScrollEvent = true
        return event
    }
}
