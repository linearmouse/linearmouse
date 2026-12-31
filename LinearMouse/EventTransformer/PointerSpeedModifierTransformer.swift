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
    private weak var autoScroll: AutoScrollTransformer?
    private let cursorLocation: () -> CGPoint?
    private let warpPointer: (CGPoint) -> Void
    fileprivate struct Motion {
        var lastTarget: CGPoint?
        var lastTimestamp: CGEventTimestamp = 0
        var remainder = CGPoint.zero
    }

    struct ReplayMotion {
        fileprivate let flag: CGEventFlags
        fileprivate let scale: Double
        fileprivate var motion: Motion
    }

    private var live = Motion()
    private var observedReplayGeneration: UInt64 = 0

    init(
        modifier: Scheme.Pointer.SpeedModifier,
        warpPointer: @escaping (CGPoint) -> Void,
        autoScroll: AutoScrollTransformer? = nil,
        cursorLocation: @escaping () -> CGPoint? = { CGEvent(source: nil)?.location },
        pointerInput: @escaping (CGEvent) -> CGPoint? = PointerSpeedModifierTransformer.deviceMovement,
        constrain: @escaping (CGPoint, CGPoint) -> CGPoint = {
            ScreenManager.shared.constrainedPointerLocation($0, from: $1)
        }
    ) {
        flag = modifier.key.flag
        scale = modifier.effectiveScale
        self.constrain = constrain
        self.autoScroll = autoScroll
        self.cursorLocation = cursorLocation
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
        let deferred = context.replayBatch != nil
        var motion = live
        if let batch = context.replayBatch {
            if let saved = batch.pointerMotion, saved.flag == flag, saved.scale == scale {
                motion = saved.motion
            } else {
                motion = Motion()
            }
        }
        defer {
            if let batch = context.replayBatch {
                batch.pointerMotion = ReplayMotion(flag: flag, scale: scale, motion: motion)
            } else {
                live = motion
            }
        }
        guard (context.physicalModifierFlags ?? event.flags).contains(flag) else {
            motion = Motion()
            return event
        }
        guard event.type.isPointerMotion else {
            return event
        }

        let original = event.location
        var dx = event.getDoubleValueField(.mouseEventDeltaX)
        var dy = event.getDoubleValueField(.mouseEventDeltaY)
        guard dx.isFinite, dy.isFinite else {
            motion = Motion()
            return event
        }
        let elapsed = event.timestamp &- motion.lastTimestamp
        let inBurst = motion.lastTarget != nil && elapsed < 100_000_000
        var gain = scale
        if scale > 1 {
            guard let input = pointerInput(event), input.x.isFinite, input.y.isFinite else {
                motion = Motion()
                return event
            }
            // The first report after a pause has no previous warp to feed back. Keep
            // native tracking acceleration even if it exceeds the HID delta. Only
            // bound subsequent live reports that may include our own correction.
            func bounded(_ delta: Double, by physical: Double) -> Double {
                guard delta.sign == physical.sign else {
                    return 0
                }
                guard inBurst, !deferred else {
                    return delta
                }
                return delta.sign == .minus ? -min(-delta, -physical) : min(delta, physical)
            }
            dx = bounded(dx, by: input.x)
            dy = bounded(dy, by: input.y)
            // Preserve sub-millisecond report intervals. Only a new burst or a
            // duplicate timestamp lacks a usable interval.
            let seconds = inBurst && elapsed > 0 ? Double(elapsed) / 1e9 : 0.008
            gain = Self.movementScale(maximum: scale, speed: hypot(dx, dy) / seconds)
        }
        // Carry the subpixel error so even one-point movements eventually move the cursor.
        let x = dx * gain + motion.remainder.x
        let y = dy * gain + motion.remainder.y
        let scaledX = x.rounded(.toNearestOrEven)
        let scaledY = y.rounded(.toNearestOrEven)
        motion.remainder = CGPoint(x: x - scaledX, y: y - scaledY)

        // Several HID events can be queued before WindowServer applies the first warp.
        // Integrate from our last target within a burst, then re-anchor after a pause.
        // The HID tap sees the cursor origin, before this movement is applied.
        var start = inBurst ? motion.lastTarget ?? original : original
        if !deferred, let generation = autoScroll?.motionReplayGeneration,
           generation != observedReplayGeneration {
            observedReplayGeneration = generation
            // Reposted drags may have moved the system cursor since this HID event
            // was queued. Sample once, preserving the live timing and remainder.
            if inBurst {
                start = cursorLocation() ?? original
            }
        }
        let proposed = CGPoint(x: start.x + scaledX, y: start.y + scaledY)
        let target = constrain(proposed, start)
        // Changing the CGEvent alone does not move the system cursor.
        motion.lastTimestamp = event.timestamp
        motion.lastTarget = target
        if !deferred {
            warpPointer(target)
        }
        event.location = target
        event.setDoubleValueField(.mouseEventDeltaX, value: target.x - start.x)
        event.setDoubleValueField(.mouseEventDeltaY, value: target.y - start.y)
        return event
    }

    func deactivate() {
        live = Motion()
    }
}
