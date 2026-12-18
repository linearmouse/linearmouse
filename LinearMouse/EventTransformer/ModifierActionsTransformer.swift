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

    private let modifiers: Modifiers
    private let keySimulator: KeySimulating
    private let smoothing: SmoothedScrollingTransformer?
    // A held speed modifier can span pauses longer than a scroll gesture.
    private let slowedLines = ScrollMovementAccumulator(expiresAfterInactivity: false)
    private let zoomSteps: ScrollActionRecognizer
    private let highResolutionWheelMultiplier: (EventTransformerContext) -> Int?
    private let monotonicClock: () -> UInt64
    private let zoomShortcut: (Bool) -> KeyEquivalentResolver.Shortcut?

    private var pinchZoomBegan = false
    private var pinchZoomReversed = false

    init(
        modifiers: Modifiers,
        smoothing: SmoothedScrollingTransformer? = nil,
        keySimulator: KeySimulating? = nil,
        scrollGesture: ScrollGestureOwnership = .init(),
        highResolutionWheelMultiplier: @escaping (EventTransformerContext) -> Int? = { _ in nil },
        monotonicClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        zoomShortcut: @escaping (Bool) -> KeyEquivalentResolver.Shortcut? = defaultZoomShortcut
    ) {
        self.modifiers = modifiers
        self.smoothing = smoothing
        self.keySimulator = keySimulator ?? Self.defaultKeySimulator
        // Zoom is an incremental control like volume: it steps with the
        // movement instead of sharing the discrete-command cooldown.
        zoomSteps = ScrollActionRecognizer(gesture: scrollGesture)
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
        if pinchZoomBegan {
            return handlePinchZoom(event, reverse: pinchZoomReversed)
        }

        guard event.type == .scrollWheel else {
            if event.type == .flagsChanged {
                slowedLines.discard()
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
        slowedLines.discard()
        return output
    }

    private func applyModifiers(
        _ event: CGEvent,
        in context: EventTransformerContext,
        slowdown: inout Double
    ) -> CGEvent? {
        let scrollWheelEventView = ScrollWheelEventView(event)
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
        guard let modifiers = scrollWheelEventView.deltaYSignum != 0
            ? modifiers.vertical
            : modifiers.horizontal else {
            return event
        }

        let actions: [(CGEventFlags.Element, Action?)] = [
            (.maskCommand, modifiers.command),
            (.maskShift, modifiers.shift),
            (.maskAlternate, modifiers.option),
            (.maskControl, modifiers.control)
        ]
        var event = event
        for case let (flag, action) in actions where event.flags.contains(flag) {
            if case let .changeSpeed(scale)? = action, scale > 0, scale < 1,
               !scrollWheelEventView.continuous, phase == nil, scrollWheelEventView.momentumPhase == .none {
                slowdown *= scale.asTruncatedDouble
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
                guard let handledEvent = handleModifierKeyAction(for: event, action: action, in: context) else {
                    return nil
                }
                event = handledEvent
                event.flags.remove(flag)
            }
        }
        return event
    }

    /// A single line scaled by 0.5 would otherwise round back to one on every tick.
    /// Carry fractional lines across ticks and keep the wheel's other representations
    /// in sync so that clients cannot recover a suppressed tick from another field.
    private func slowWheel(_ event: CGEvent, factor: Double, flags: CGEventFlags) -> CGEvent? {
        let view = ScrollWheelEventView(event)
        let now = monotonicClock()
        func scale(_ delta: Int64, axis: ScrollInput.Axis) -> Double {
            guard delta != 0 else {
                return factor
            }
            let lines = slowedLines.consume(
                .init(axis: axis, delta: Double(delta) * factor, units: .lines),
                mapping: Int(truncatingIfNeeded: flags.rawValue),
                at: now
            )
            return Double(lines) / abs(Double(delta))
        }

        view.scale(factorX: scale(view.deltaX, axis: .horizontal), factorY: scale(view.deltaY, axis: .vertical))
        return view.deltaX == 0 && view.deltaY == 0 && view.deltaXPt == 0 && view.deltaYPt == 0 &&
            view.deltaXFixedPt == 0 && view.deltaYFixedPt == 0 ? nil : event
    }

    private func handleModifierKeyAction(
        for event: CGEvent,
        action: Action,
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
            let axis: ScrollInput.Axis = scrollWheelEventView.deltaYSignum != 0 ? .vertical : .horizontal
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
        case .pinchZoom:
            pinchZoomReversed = false
            return handlePinchZoom(event, reverse: false)
        case .pinchZoomReversed:
            pinchZoomReversed = true
            return handlePinchZoom(event, reverse: true)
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

    private func handlePinchZoom(_ event: CGEvent, reverse: Bool) -> CGEvent? {
        guard event.type == .scrollWheel || event.type == .flagsChanged else {
            return event
        }

        if event.type == .flagsChanged {
            pinchZoomBegan = false
            pinchZoomReversed = false
            GestureEvent(zoomSource: nil, phase: .ended, magnification: 0)?.post(tap: .cgSessionEventTap)
            os_log("pinch zoom ended", log: Self.log, type: .info)
            return event
        }

        if !pinchZoomBegan {
            GestureEvent(zoomSource: nil, phase: .began, magnification: 0)?.post(tap: .cgSessionEventTap)
            pinchZoomBegan = true
            os_log("pinch zoom began", log: Self.log, type: .info)
        }

        let scrollWheelEventView = ScrollWheelEventView(event)
        let direction = reverse ? -1.0 : 1.0
        let magnification = Double(scrollWheelEventView.deltaYPt) * 0.005 * direction
        GestureEvent(zoomSource: nil, phase: .changed, magnification: magnification)?.post(tap: .cgSessionEventTap)
        os_log("pinch zoom changed: magnification=%f", log: Self.log, type: .info, magnification)

        return nil
    }
}

extension ModifierActionsTransformer: Deactivatable {
    func deactivate() {
        smoothing?.deactivate()
        slowedLines.discard()
        // A reused route must not resume an earlier gesture's zoom progress.
        // Gesture ownership is shared and stays with the momentum tail.
        zoomSteps.discardMovement()
        if pinchZoomBegan {
            pinchZoomBegan = false
            pinchZoomReversed = false
            GestureEvent(zoomSource: nil, phase: .ended, magnification: 0)?.post(tap: .cgSessionEventTap)
            os_log("ModifierActionsTransformer is inactive, pinch zoom ended", log: Self.log, type: .info)
        }
    }
}
