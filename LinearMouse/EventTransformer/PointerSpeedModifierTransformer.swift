// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import Foundation

/// Scale motion locally without changing the device's tracking settings or consuming the key.
final class PointerSpeedModifierTransformer: EventTransformer, Deactivatable {
    private let flag: CGEventFlags
    private let scale: Double
    private let constrain: (CGPoint, CGPoint) -> CGPoint
    private let pointerInput: (CGEvent) -> CGPoint?
    private let warpPointer: (CGPoint) -> Void
    private var lastTarget: CGPoint?
    private var lastTimestamp: CGEventTimestamp = 0
    private var remainder = CGPoint.zero

    init(
        modifier: Scheme.Pointer.SpeedModifier,
        warpPointer: @escaping (CGPoint) -> Void,
        pointerInput: @escaping (CGEvent) -> CGPoint? = PointerSpeedModifierTransformer.deviceMovement,
        constrain: @escaping (CGPoint, CGPoint) -> CGPoint = {
            ScreenManager.shared.constrainedPointerLocation($0, from: $1)
        }
    ) {
        flag = modifier.key.flag
        scale = modifier.effectiveScale
        self.constrain = constrain
        self.warpPointer = warpPointer
        self.pointerInput = pointerInput
    }

    /// Read the device report, independently of the WindowServer delta after a cursor warp.
    private static func deviceMovement(_ event: CGEvent) -> CGPoint? {
        guard let report = CGEventCopyIOHIDEvent(event),
              IOHIDEventGetType(report) == kIOHIDEventTypePointer else {
            return nil
        }
        return CGPoint(
            x: IOHIDEventGetFloatValue(report, kIOHIDEventFieldPointerX),
            y: IOHIDEventGetFloatValue(report, kIOHIDEventFieldPointerY)
        )
    }

    /// Preserve fine control at low speeds and reach the selected gain on fast swipes.
    /// Use elapsed time so the curve does not depend on the device's reporting rate.
    static func movementScale(maximum: Double, speed: Double) -> Double {
        guard maximum > 1 else {
            return maximum
        }
        let t = min(1, max(0, (speed - 300) / 2700))
        return 1 + (maximum - 1) * t * t * (3 - 2 * t)
    }

    func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        guard event.type.isPointerMotion || event.type == .flagsChanged,
              !event.isLinearMouseSyntheticEvent else {
            return event
        }
        guard (context.physicalModifierFlags ?? event.flags).contains(flag) else {
            deactivate()
            return event
        }
        guard event.type.isPointerMotion else {
            return event
        }

        let original = event.location
        var dx = event.getDoubleValueField(.mouseEventDeltaX)
        var dy = event.getDoubleValueField(.mouseEventDeltaY)
        guard dx.isFinite, dy.isFinite else {
            deactivate()
            return event
        }
        let elapsed = event.timestamp &- lastTimestamp
        let inBurst = lastTarget != nil && elapsed < 100_000_000
        var gain = scale
        if scale > 1 {
            guard let input = pointerInput(event), input.x.isFinite, input.y.isFinite else {
                deactivate()
                return event
            }
            // Preserve the system tracking curve for small movements. Never amplify a
            // correction beyond the physical report, or against the device direction.
            func bounded(_ delta: Double, by physical: Double) -> Double {
                guard delta.sign == physical.sign else {
                    return 0
                }
                return delta.sign == .minus ? -min(-delta, -physical) : min(delta, physical)
            }
            dx = bounded(dx, by: input.x)
            dy = bounded(dy, by: input.y)
            // A new burst has no measured interval. Start at a nominal 125 Hz.
            let seconds = inBurst && elapsed > 0 ? max(0.001, Double(elapsed) / 1e9) : 0.008
            gain = Self.movementScale(maximum: scale, speed: hypot(dx, dy) / seconds)
        }
        // Carry the subpixel error so even one-point movements eventually move the cursor.
        let x = dx * gain + remainder.x
        let y = dy * gain + remainder.y
        let scaledX = x.rounded(.toNearestOrEven)
        let scaledY = y.rounded(.toNearestOrEven)
        remainder = CGPoint(x: x - scaledX, y: y - scaledY)

        // Several HID events can be queued before WindowServer applies the first warp.
        // Integrate from our last target within a burst, then re-anchor after a pause.
        // The HID tap sees the cursor origin, before this movement is applied.
        let start = inBurst ? lastTarget ?? original : original
        let proposed = CGPoint(x: start.x + scaledX, y: start.y + scaledY)
        let target = constrain(proposed, start)
        // Changing the CGEvent alone does not move the system cursor.
        lastTimestamp = event.timestamp
        lastTarget = target
        warpPointer(target)
        event.location = target
        event.setDoubleValueField(.mouseEventDeltaX, value: target.x - start.x)
        event.setDoubleValueField(.mouseEventDeltaY, value: target.y - start.y)
        return event
    }

    func deactivate() {
        lastTarget = nil
        remainder = .zero
    }
}
