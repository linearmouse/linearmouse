// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import Foundation

/// Redirects pointer movement to scrolling using a configured trigger button.
///
/// Supports three trigger modes:
/// - `hold`: redirects only while the trigger is held; a quick press without
///   movement is replayed as a normal click so the button keeps its own function.
/// - `toggle`: switches scroll redirection on and off with each trigger press.
/// - `sticky`: a quick click toggles scroll redirection on and off, while
///   holding the trigger temporarily switches the state until release.
final class PointerRedirectsToScrollTriggerTransformer {
    typealias Mode = Scheme.Pointer.RedirectsToScrollTriggerMode
    typealias Redirect = (CGEvent) -> Void
    typealias MonotonicClock = () -> UInt64

    /// Movement allowed before a press stops counting as a click. Matches the
    /// tolerance Auto Scroll uses to tell a click from a drag.
    static let clickMovementTolerance: Double = 10

    private struct DeferredEvent {
        var event: CGEvent
        var sink: (CGEvent) -> Void
    }

    private struct Pending {
        var button: CGMouseButton
        var press: DeferredEvent?
        var pressedAt: UInt64
        var anchor: CGPoint
        var deltaX: Double = 0
        var deltaY: Double = 0
        var bufferedMoves: [CGEvent] = []

        var exceedsClickMovementTolerance: Bool {
            hypot(deltaX, deltaY) > PointerRedirectsToScrollTriggerTransformer.clickMovementTolerance
        }
    }

    private enum PendingOrigin {
        /// Started from idle in `.hold` mode (quick click replays a normal click).
        case hold
        /// Started from idle in `.sticky` mode (quick click toggles scrolling on).
        case stickyFromIdle
        /// Started from toggled-on in `.sticky` mode (quick click toggles scrolling off).
        case stickyFromToggled
    }

    private enum State {
        case idle
        /// The trigger is down and it is not yet known whether this is a click or a hold.
        case pending(Pending, origin: PendingOrigin)
        /// The trigger is held to temporarily redirect movement to scrolling;
        /// releasing returns to `.idle`.
        case holdingOn(CGMouseButton)
        /// Toggle mode: the trigger was pressed to switch scrolling on and is
        /// still down; releasing consumes the up event and stays in `.toggled`.
        case togglingOn(CGMouseButton)
        /// Scrolling is toggled on with the trigger released.
        case toggled
        /// Sticky mode: scrolling is toggled on and the trigger is held to
        /// temporarily pause scrolling; releasing returns to `.toggled`.
        case holdingOff(CGMouseButton)
        /// Toggle mode: the trigger was pressed to switch scrolling off and is
        /// still down; releasing consumes the up event and returns to `.idle`.
        case suppressingRelease(CGMouseButton)
    }

    private let triggerButtonNumber: Int
    private let triggerModifierFlags: CGEventFlags
    private let mode: Mode
    private let redirect: Redirect
    private let warpPointer: (CGPoint) -> Void
    private let monotonicClock: MonotonicClock
    private let clickDurationNanoseconds: UInt64
    private let fallbackEventSink: (CGEvent) -> Void

    private var state = State.idle
    private var isRetiredForConfigurationChange = false

    /// Returns nil unless `trigger` is a valid redirects-to-scroll trigger.
    init?(
        trigger: Scheme.Trigger,
        mode: Mode = .hold,
        clickDuration: TimeInterval = ButtonMappingPolicy.default.longPressDuration,
        monotonicClock: @escaping MonotonicClock = { DispatchTime.now().uptimeNanoseconds },
        warpPointer: @escaping (CGPoint) -> Void = { CGWarpMouseCursorPosition($0) },
        eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
        redirect: @escaping Redirect = { PointerRedirectsToScrollTransformer.redirectToScroll($0) }
    ) {
        guard trigger.isValidRedirectsToScrollTrigger,
              case let .button(.mouse(buttonNumber)) = trigger.input else {
            return nil
        }

        triggerButtonNumber = buttonNumber
        triggerModifierFlags = trigger.modifierFlags
        self.mode = mode
        clickDurationNanoseconds = UInt64(clickDuration * 1_000_000_000)
        self.monotonicClock = monotonicClock
        self.warpPointer = warpPointer
        fallbackEventSink = eventSink
        self.redirect = redirect
    }

    /// Whether scroll redirection is persistently toggled on with no trigger
    /// button currently pressed.
    var isToggledActive: Bool {
        if case .toggled = state {
            return true
        }
        return false
    }

    /// Cancels any active toggled session, stops any in-flight toggle or sticky
    /// gesture by converting it to `.suppressingRelease` so its release is
    /// consumed without entering `.toggled`, and prevents retired triggers from
    /// starting a new gesture while their route remains pinned. Live `.hold`
    /// gestures (`.holdingOn` and `.pending(_, .hold)`) finish in `.idle` on
    /// release and are allowed to complete until the button is released.
    func retireForConfigurationChange() {
        isRetiredForConfigurationChange = true
        switch state {
        case .idle, .suppressingRelease:
            break
        case let .holdingOn(button):
            if mode == .sticky {
                state = .suppressingRelease(button)
            }
        case .toggled:
            state = .idle
        case let .togglingOn(button), let .holdingOff(button):
            state = .suppressingRelease(button)
        case let .pending(pending, origin):
            switch origin {
            case .hold:
                break
            case .stickyFromIdle, .stickyFromToggled:
                state = .suppressingRelease(pending.button)
            }
        }
    }
}

extension PointerRedirectsToScrollTriggerTransformer: EventTransformer {
    var handlesPointerMotion: Bool {
        if case .idle = state {
            return false
        }
        return true
    }

    func needsDeferredEventContinuation(for event: CGEvent) -> Bool {
        // A replayed click in hold mode must still pass through the later
        // stages, such as button mappings, so the button keeps its configured function.
        mode == .hold && (isMouseDown(event) || isMouseUp(event))
    }

    func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        if SettingsState.shared.recording {
            if case .toggled = state {
                state = .idle
            }
            guard hasActiveInteraction else {
                return event
            }
        }

        if isMouseDown(event) {
            return handleMouseDown(event, in: context)
        }

        if isMouseUp(event) {
            return handleMouseUp(event, in: context)
        }

        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return handlePointerMoved(event)
        default:
            return event
        }
    }

    private func matchesTrigger(_ event: CGEvent) -> CGMouseButton? {
        guard let button = MouseEventView(event).mouseButton,
              Int(button.rawValue) == triggerButtonNumber,
              ModifierState.generic(from: event.flags) == triggerModifierFlags else {
            return nil
        }

        return button
    }

    private func makePending(
        button: CGMouseButton,
        event: CGEvent,
        in context: EventTransformerContext,
        capturePress: Bool
    ) -> Pending {
        let press: DeferredEvent? = capturePress
            ? .init(
                event: event.copy() ?? event,
                sink: context.deferredEventSink ?? fallbackEventSink
            )
            : nil

        return Pending(
            button: button,
            press: press,
            pressedAt: monotonicClock(),
            anchor: event.location
        )
    }

    private func handleMouseDown(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        let button = MouseEventView(event).mouseButton

        switch state {
        case .idle:
            guard !isRetiredForConfigurationChange,
                  let triggerButton = matchesTrigger(event) else {
                return event
            }

            switch mode {
            case .hold:
                state = .pending(
                    makePending(button: triggerButton, event: event, in: context, capturePress: true),
                    origin: .hold
                )
            case .toggle:
                state = .togglingOn(triggerButton)
            case .sticky:
                state = .pending(
                    makePending(button: triggerButton, event: event, in: context, capturePress: false),
                    origin: .stickyFromIdle
                )
            }
            return nil

        case .toggled:
            guard let triggerButton = matchesTrigger(event) else {
                return event
            }

            switch mode {
            case .hold:
                state = .idle
                return event
            case .toggle:
                state = .suppressingRelease(triggerButton)
                return nil
            case .sticky:
                state = .pending(
                    makePending(button: triggerButton, event: event, in: context, capturePress: false),
                    origin: .stickyFromToggled
                )
                return nil
            }

        case let .pending(pending, origin):
            // Pressing another button while holding the trigger uses it as a
            // hold, so its release does not count as a click.
            if button != pending.button {
                switch origin {
                case .hold, .stickyFromIdle:
                    state = .holdingOn(pending.button)
                case .stickyFromToggled:
                    state = .holdingOff(pending.button)
                }
            }
            return event

        case .holdingOn, .togglingOn, .holdingOff, .suppressingRelease:
            return event
        }
    }

    private func handleMouseUp(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        switch state {
        case .idle, .toggled:
            return event

        case let .pending(pending, origin):
            guard MouseEventView(event).mouseButton == pending.button else {
                return event
            }

            let heldNanoseconds = monotonicClock() &- pending.pressedAt
            let isClick = heldNanoseconds < clickDurationNanoseconds
            let recording = SettingsState.shared.recording

            switch origin {
            case .hold:
                state = .idle
                guard isClick, let press = pending.press else {
                    return nil
                }

                // Replay through the deferred sink so the press and release reach
                // the remaining stages and the system in order.
                press.sink(press.event)
                let releaseSink = context.deferredEventSink ?? fallbackEventSink
                releaseSink(event.copy() ?? event)
                return nil

            case .stickyFromIdle:
                state = (!recording && isClick) ? .toggled : .idle
                return nil

            case .stickyFromToggled:
                state = (!recording && !isClick) ? .toggled : .idle
                return nil
            }

        case let .holdingOn(button), let .suppressingRelease(button):
            guard MouseEventView(event).mouseButton == button else {
                return event
            }

            state = .idle
            return nil

        case let .togglingOn(button), let .holdingOff(button):
            guard MouseEventView(event).mouseButton == button else {
                return event
            }

            state = SettingsState.shared.recording ? .idle : .toggled
            return nil
        }
    }

    private func handlePointerMoved(_ event: CGEvent) -> CGEvent? {
        switch state {
        case .idle:
            return event

        case let .holdingOff(button), let .suppressingRelease(button):
            return normalizeSuppressedTriggerDrag(event, triggerButton: button)

        case var .pending(pending, origin):
            pending.deltaX += event.getDoubleValueField(.mouseEventDeltaX)
            pending.deltaY += event.getDoubleValueField(.mouseEventDeltaY)
            if origin != .stickyFromToggled {
                pending.bufferedMoves.append(event.copy() ?? event)
            }

            let heldPastClickDuration = origin != .hold
                && (monotonicClock() &- pending.pressedAt) >= clickDurationNanoseconds
            guard pending.exceedsClickMovementTolerance || heldPastClickDuration else {
                state = .pending(pending, origin: origin)
                // Dropping the event does not stop the cursor, so hold it at
                // the press location until the gesture is decided.
                warpPointer(pending.anchor)
                return nil
            }

            switch origin {
            case .hold, .stickyFromIdle:
                state = .holdingOn(pending.button)
                for move in pending.bufferedMoves {
                    redirect(move)
                }
                return nil

            case .stickyFromToggled:
                state = .holdingOff(pending.button)
                return normalizeSuppressedTriggerDrag(event, triggerButton: pending.button)
            }

        case .holdingOn, .togglingOn:
            redirect(event)
            return nil

        case .toggled:
            // Match always-on redirects-to-scroll: only redirect plain pointer
            // movement so dragging with other buttons (e.g. text selection) works.
            guard event.type == .mouseMoved else {
                return event
            }

            redirect(event)
            return nil
        }
    }

    /// Rewrites drag events generated by the consumed trigger button into plain
    /// `.mouseMoved` events so applications do not see orphaned drags without a
    /// matching press/release.
    private func normalizeSuppressedTriggerDrag(
        _ event: CGEvent,
        triggerButton: CGMouseButton
    ) -> CGEvent {
        guard event.type == triggerButton.fixedCGEventType(of: .otherMouseDragged),
              MouseEventView(event).mouseButton == triggerButton else {
            return event
        }

        event.type = .mouseMoved
        return event
    }

    private func isMouseDown(_ event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return true
        default:
            return false
        }
    }

    private func isMouseUp(_ event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return true
        default:
            return false
        }
    }
}

extension PointerRedirectsToScrollTriggerTransformer: EventTransformerInteractionTracking {
    var hasActiveInteraction: Bool {
        switch state {
        case .idle, .toggled:
            return false
        case .pending, .holdingOn, .togglingOn, .holdingOff, .suppressingRelease:
            return true
        }
    }
}

extension PointerRedirectsToScrollTriggerTransformer: Deactivatable {
    func deactivate() {
        state = .idle
    }
}
