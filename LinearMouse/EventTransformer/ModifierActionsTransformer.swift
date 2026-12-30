// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Carbon
import Foundation
import GestureKit
import KeyKit
import os.log

class ModifierActionsTransformer {
    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "ModifierActionsTransformer"
    )

    private static let defaultKeySimulator = KeySimulator(
        eventSourceUserData: CGEvent.linearMouseSyntheticEventUserData
    )

    static let zoomShortcutResolver = KeyEquivalentResolver(keyEquivalents: ["+", "-"])

    typealias Modifiers = Scheme.Scrolling.Bidirectional<Scheme.Scrolling.Modifiers>
    typealias Action = Scheme.Scrolling.Modifiers.Action
    typealias PinchZoomEndScheduler = (TimeInterval, @escaping () -> Void) -> EventThreadTimer?

    /// Without a modifier key there is no release to end the pinch, and a wheel
    /// does not report the end of a movement. The pinch ends once the wheel has
    /// been still this long.
    static let pinchZoomIdleInterval: TimeInterval = 0.15

    private let modifiers: Modifiers
    private let keySimulator: KeySimulating
    private let smoothing: SmoothedScrollingTransformer?
    // A held speed modifier can span pauses longer than a scroll gesture.
    private var wheelRemainders: [ScrollInput.Axis: WheelRemainder] = [:]
    private let zoomSteps: ScrollActionRecognizer
    private let highResolutionWheelMultiplier: (EventTransformerContext) -> Int?
    private let monotonicClock: () -> UInt64
    private let zoomShortcut: (Bool) -> KeyEquivalentResolver.Shortcut?

    private let postPinchZoom: (CGSGesturePhase, Double) -> Void
    private let schedulePinchZoomEnd: PinchZoomEndScheduler
    private var activePinchAxis: ScrollInput.Axis?
    private var pinchZoomEndTimer: EventThreadTimer?

    init(
        modifiers: Modifiers,
        smoothing: SmoothedScrollingTransformer? = nil,
        keySimulator: KeySimulating? = nil,
        scrollGesture: ScrollGestureOwnership = .init(),
        highResolutionWheelMultiplier: @escaping (EventTransformerContext) -> Int? = { _ in nil },
        postPinchZoom: @escaping (CGSGesturePhase, Double) -> Void = { phase, magnification in
            GestureEvent(zoomSource: nil, phase: phase, magnification: magnification)?.post(tap: .cgSessionEventTap)
        },
        schedulePinchZoomEnd: @escaping PinchZoomEndScheduler = { interval, handler in
            EventThread.shared.scheduleTimer(interval: interval, repeats: false, handler: handler)
        },
        monotonicClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        zoomShortcut: @escaping (Bool) -> KeyEquivalentResolver.Shortcut? = defaultZoomShortcut
    ) {
        self.modifiers = modifiers
        self.smoothing = smoothing
        self.keySimulator = keySimulator ?? Self.defaultKeySimulator
        // Zoom is an incremental control like volume: it steps with the
        // movement instead of sharing the discrete-command cooldown.
        zoomSteps = ScrollActionRecognizer(gesture: scrollGesture)
        self.postPinchZoom = postPinchZoom
        self.schedulePinchZoomEnd = schedulePinchZoomEnd
        self.highResolutionWheelMultiplier = highResolutionWheelMultiplier
        self.monotonicClock = monotonicClock
        self.zoomShortcut = zoomShortcut
    }

    static func defaultZoomShortcut(zoomIn: Bool) -> KeyEquivalentResolver.Shortcut? {
        if #available(macOS 12, *) {
            return zoomShortcutResolver.shortcut(for: zoomIn ? "+" : "-")
        }
        // Preserve the legacy behavior on systems without AppKit's automatic shortcut localization.
        return .init(
            keyCode: CGKeyCode(zoomIn ? kVK_ANSI_KeypadPlus : kVK_ANSI_KeypadMinus),
            modifierFlags: .maskCommand
        )
    }
}

extension ModifierActionsTransformer: EventTransformer {
    var handlesPointerMotion: Bool {
        false
    }

    func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        if event.type == .flagsChanged {
            endPinchZoom()
        }

        guard event.type == .scrollWheel else {
            if event.type == .flagsChanged {
                wheelRemainders.removeAll()
            }
            return event
        }

        let flags = event.flags
        var slowdown = 1.0
        guard let input = applyModifiers(event, in: context, slowdown: &slowdown) else {
            return nil
        }
        // Smoothing can consume fractional lines directly. Only round the remaining wheel output.
        var output = input
        if let smoothing {
            guard let remaining = smoothing.transform(input, in: context, scale: slowdown) else {
                return nil
            }
            output = remaining
        }
        if slowdown < 1 {
            return slowWheel(output, factor: slowdown, flags: flags)
        }
        wheelRemainders.removeAll()
        return output
    }

    private func applyModifiers(
        _ event: CGEvent,
        in context: EventTransformerContext,
        slowdown: inout Double
    ) -> CGEvent? {
        let scrollWheelEventView = ScrollWheelEventView(event)
        let axis = scrollWheelEventView.modifierAxis
        let isUnmodified = ModifierState.generic(from: event.flags).isEmpty
        let hasMovement = scrollWheelEventView.deltaXSignum != 0 || scrollWheelEventView.deltaYSignum != 0
        // Without a modifier key only a wheel counts: scrolling that LinearMouse
        // makes itself must not start, continue or end a pinch.
        let isIgnoredOwnScroll = isUnmodified &&
            (event.isLinearMouseSyntheticEvent || event.isPointerRedirectedScroll)
        if let activePinchAxis, !isIgnoredOwnScroll {
            guard hasMovement else {
                return nil
            }
            // Compare the physical wheels before actions such as Shift swap the axes.
            if activePinchAxis != axis {
                endPinchZoom()
            }
        }

        // Gesture boundaries end zoom progress even when they do not reach the
        // zoom action, e.g. without movement or after the modifier is released.
        // A zooming end sample is still counted before its progress is cleared.
        let phase = scrollWheelEventView.scrollPhase
        if phase == .began {
            zoomSteps.discardMovement()
        }
        defer {
            if phase == .ended || phase == .cancelled {
                zoomSteps.discardMovement()
            }
        }
        guard let modifiers = axis == .vertical ? modifiers.vertical : modifiers.horizontal else {
            return event
        }

        if isUnmodified {
            // Trackpad gestures carry a phase and keep scrolling: taking them
            // over would also break swiping between pages.
            guard let action = modifiers.unmodified, action != .auto, hasMovement, !isIgnoredOwnScroll,
                  phase == nil, scrollWheelEventView.momentumPhase == .none else {
                return event
            }
            if let factor = wheelSlowdown(of: action, for: scrollWheelEventView) {
                slowdown = factor
                return event
            }
            return handleModifierKeyAction(for: event, action: action, routingAxis: axis, in: context)
        }

        let actions: [(CGEventFlags.Element, Action?)] = [
            (.maskCommand, modifiers.command),
            (.maskShift, modifiers.shift),
            (.maskAlternate, modifiers.option),
            (.maskControl, modifiers.control)
        ]
        var event = event
        for case let (flag, action) in actions where event.flags.contains(flag) {
            if let factor = wheelSlowdown(of: action, for: scrollWheelEventView) {
                slowdown *= factor
                event.flags.remove(flag)
                continue
            }
            // Zoom consumes the event before smoothing or whole-line delivery can apply the factor.
            if slowdown < 1, action == .zoom || action == .zoomReversed ||
                action == .pinchZoom || action == .pinchZoomReversed {
                scrollWheelEventView.scale(factor: slowdown)
                slowdown = 1
            }
            if let action, action != .auto {
                guard let handledEvent = handleModifierKeyAction(
                    for: event, action: action, routingAxis: axis, in: context
                ) else {
                    return nil
                }
                event = handledEvent
                event.flags.remove(flag)
            }
        }
        return event
    }

    /// The factor of an action that slows down a wheel, which has to keep fractions of a line.
    private func wheelSlowdown(of action: Action?, for view: ScrollWheelEventView) -> Double? {
        guard case let .changeSpeed(scale)? = action, scale > 0, scale < 1,
              !view.continuous, view.scrollPhase == nil, view.momentumPhase == .none else {
            return nil
        }
        return scale.asTruncatedDouble
    }

    /// Each column of ScrollWheelEventView.matrixValue contains lines, fixed-point lines,
    /// points and HID movement. Their ratios can change from tick to tick after speed adjustment.
    private struct WheelRemainder {
        let flags: CGEventFlags
        let direction: FloatingPointSign
        var pending = SIMD4<Double>.zero

        mutating func consume(_ tick: SIMD4<Double>) -> SIMD4<Double> {
            pending += tick
            let lines = floor(abs(pending.x) + 1e-9)
            guard lines >= 1 else {
                return .zero
            }

            // Only the last tick can straddle the whole-line boundary. Keep its unused
            // share and carry rounding error at the precision of the Core Graphics fields.
            let remainder = max(0, abs(pending.x) - lines)
            var output = pending - tick * (remainder / abs(tick.x))
            output.x = direction == .minus ? -lines : lines
            output.y = (output.y * 65_536).rounded() / 65_536
            output.z = output.z.rounded()
            pending -= output
            return output
        }
    }

    private func slowWheel(_ event: CGEvent, factor: Double, flags: CGEventFlags) -> CGEvent? {
        let view = ScrollWheelEventView(event)
        func scale(_ input: SIMD4<Double>, axis: ScrollInput.Axis) -> SIMD4<Double> {
            let tick = input * factor
            guard tick.x != 0 else {
                return tick
            }
            var state = WheelRemainder(flags: flags, direction: tick.x.sign)
            if let previous = wheelRemainders[axis], previous.flags == flags, previous.direction == tick.x.sign {
                state = previous
            }
            let output = state.consume(tick)
            wheelRemainders[axis] = state
            return output
        }

        let input = view.matrixValue
        let x = scale(input[0], axis: .horizontal)
        let y = scale(input[1], axis: .vertical)
        (view.deltaX, view.deltaXFixedPt, view.deltaXPt, view.ioHidScrollX) = (Int64(x.x), x.y, x.z, x.w)
        (view.deltaY, view.deltaYFixedPt, view.deltaYPt, view.ioHidScrollY) = (Int64(y.x), y.y, y.z, y.w)
        return view.deltaX == 0 && view.deltaY == 0 && view.deltaXPt == 0 && view.deltaYPt == 0 &&
            view.deltaXFixedPt == 0 && view.deltaYFixedPt == 0 ? nil : event
    }

    private func handleModifierKeyAction(
        for event: CGEvent,
        action: Action,
        routingAxis: ScrollInput.Axis,
        in context: EventTransformerContext
    ) -> CGEvent? {
        let scrollWheelEventView = ScrollWheelEventView(event)

        switch action {
        case .auto, .ignore:
            break
        case .preventDefault:
            return nil
        case .alterOrientation:
            scrollWheelEventView.swapXY()
        case let .changeSpeed(scale: scale):
            scrollWheelEventView.scale(factor: scale.asTruncatedDouble)
        case .zoom, .zoomReversed:
            let scrollWheelEventView = ScrollWheelEventView(event)
            var deltaSignum = scrollWheelEventView.deltaYSignum != 0 ? scrollWheelEventView
                .deltaYSignum : scrollWheelEventView.deltaXSignum
            if action == .zoomReversed {
                deltaSignum *= -1
            }
            if deltaSignum == 0 {
                return event
            }
            guard scrollWheelEventView.momentumPhase == .none else {
                return nil
            }
            let axis = scrollWheelEventView.modifierAxis
            let steps = zoomSteps(for: scrollWheelEventView, axis: axis, flags: event.flags, in: context)
            let restoringModifierFlags = ModifierState.normalize(event.flags)
            if steps > 0, let shortcut = zoomShortcut(deltaSignum > 0) {
                for _ in 0 ..< steps {
                    try? keySimulator.press(
                        keyCode: shortcut.keyCode,
                        modifierFlags: shortcut.modifierFlags,
                        restoringModifierFlags: restoringModifierFlags,
                        tap: .cgSessionEventTap
                    )
                }
            }
            return nil
        case .pinchZoom, .pinchZoomReversed:
            updatePinchZoom(
                scrollWheelEventView,
                routingAxis: routingAxis,
                reverse: action == .pinchZoomReversed,
                endsWhenIdle: ModifierState.generic(from: event.flags).isEmpty
            )
            return nil
        }

        return event
    }

    /// One step per wheel event or high-resolution detent, and one per 32 pt
    /// of continuous input (trackpads, Magic Mouse, pixel-distance scrolling).
    private func zoomSteps(
        for view: ScrollWheelEventView,
        axis: ScrollInput.Axis,
        flags: CGEventFlags,
        in context: EventTransformerContext
    ) -> Int {
        zoomSteps.updateModifiers(flags.rawValue)
        if view.scrollPhase == .began {
            zoomSteps.beginGesture()
        }
        defer {
            if view.scrollPhase == .ended || view.scrollPhase == .cancelled {
                zoomSteps.endGesture()
            }
        }
        guard view.scrollPhase != .cancelled,
              let input = ScrollInput.read(
                  from: view,
                  highResolutionMultiplier: highResolutionWheelMultiplier(context),
                  axis: axis
              ) else {
            return 0
        }
        return zoomSteps.consume(input, mapping: 0, policy: .steps, at: monotonicClock())
    }

    private func updatePinchZoom(
        _ view: ScrollWheelEventView,
        routingAxis: ScrollInput.Axis,
        reverse: Bool,
        endsWhenIdle: Bool
    ) {
        let axis = view.modifierAxis
        let delta = axis == .vertical ? view.deltaYPt : view.deltaXPt
        guard delta != 0 else {
            return
        }
        if activePinchAxis == nil {
            postPinchZoom(.began, 0)
            activePinchAxis = routingAxis
            os_log("pinch zoom began", log: Self.log, type: .info)
        }

        let modifiers = routingAxis == .vertical ? modifiers.vertical : modifiers.horizontal
        let scale = modifiers?.pinchZoomScale?.asTruncatedDouble ?? 1
        let magnification = delta * 0.005 * scale * (reverse ? -1 : 1)
        postPinchZoom(.changed, magnification)
        pinchZoomEndTimer?.invalidate()
        pinchZoomEndTimer = !endsWhenIdle ? nil : schedulePinchZoomEnd(Self.pinchZoomIdleInterval) { [weak self] in
            self?.endPinchZoom()
        }
        os_log("pinch zoom changed: magnification=%f", log: Self.log, type: .info, magnification)
    }

    private func endPinchZoom() {
        pinchZoomEndTimer?.invalidate()
        pinchZoomEndTimer = nil
        guard activePinchAxis != nil else {
            return
        }
        activePinchAxis = nil
        postPinchZoom(.ended, 0)
        os_log("pinch zoom ended", log: Self.log, type: .info)
    }
}

extension ModifierActionsTransformer: Deactivatable {
    func deactivate() {
        smoothing?.deactivate()
        wheelRemainders.removeAll()
        // A reused route must not resume an earlier gesture's zoom progress.
        // Gesture ownership is shared and stays with the momentum tail.
        zoomSteps.discardMovement()
        endPinchZoom()
    }
}

private extension ScrollWheelEventView {
    var modifierAxis: ScrollInput.Axis {
        deltaYSignum != 0 ? .vertical : .horizontal
    }
}
