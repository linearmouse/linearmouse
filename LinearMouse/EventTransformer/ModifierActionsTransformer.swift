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
            return event
        }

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
