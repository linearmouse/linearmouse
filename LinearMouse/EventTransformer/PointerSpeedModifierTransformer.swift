// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics

/// Scale motion locally without changing the device's tracking settings or consuming the key.
final class PointerSpeedModifierTransformer: EventTransformer, Deactivatable {
    private let flag: CGEventFlags
    private let scale: Double
    private let constrain: (CGPoint, CGPoint) -> CGPoint
    private var remainder = CGPoint.zero

    init(
        modifier: Scheme.Pointer.SpeedModifier,
        constrain: @escaping (CGPoint, CGPoint) -> CGPoint = {
            ScreenManager.shared.constrainedPointerLocation($0, from: $1)
        }
    ) {
        flag = modifier.key.flag
        scale = modifier.effectiveScale
        self.constrain = constrain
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

        let dx = event.getDoubleValueField(.mouseEventDeltaX)
        let dy = event.getDoubleValueField(.mouseEventDeltaY)
        // Carry the subpixel error so even one-point movements eventually move the cursor.
        let x = dx * scale + remainder.x
        let y = dy * scale + remainder.y
        let scaledX = x.rounded(.toNearestOrEven)
        let scaledY = y.rounded(.toNearestOrEven)
        remainder = CGPoint(x: x - scaledX, y: y - scaledY)

        let original = event.location
        let start = CGPoint(x: original.x - dx, y: original.y - dy)
        let target = constrain(CGPoint(x: start.x + scaledX, y: start.y + scaledY), original)
        event.location = target
        event.setDoubleValueField(.mouseEventDeltaX, value: target.x - start.x)
        event.setDoubleValueField(.mouseEventDeltaY, value: target.y - start.y)
        return event
    }

    func deactivate() {
        remainder = .zero
    }
}
