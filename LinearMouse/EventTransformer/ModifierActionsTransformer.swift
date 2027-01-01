// MIT License
// Copyright (c) 2021-2027 LinearMouse

import Carbon
import DockKit
import Foundation
import GestureKit
import KeyKit
import os.log

class ModifierActionsTransformer {
    enum ScrollActionCommand: Equatable {
        case volumeUp, volumeDown
        case brightnessUp, brightnessDown
        case spaceLeft, spaceRight
        case missionControl, appExpose
    }

    typealias CommandPerformer = (ScrollActionCommand) -> Void

    private static let log = OSLog(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "ModifierActionsTransformer"
    )

    private static let defaultKeySimulator = KeySimulator(
        eventSourceUserData: CGEvent.linearMouseSyntheticEventUserData
    )

    static let zoomShortcutResolver = KeyEquivalentResolver(keyEquivalents: ["+", "-"])

    /// Side wheels can report one physical detent as a short burst of pulses.
    /// Collapse those pulses without making repeated deliberate turns wait for
    /// the long discrete-command cooldown.
    static let modifierCommandThrottleIntervalNanoseconds: UInt64 = 60_000_000

    /// Mission Control should behave like a swipe gesture: one action per
    /// continuous scroll burst, regardless of how many wheel detents it contains.
    static let missionControlGestureIdleNanoseconds: UInt64 = 300_000_000

    typealias Modifiers = Scheme.Scrolling.Bidirectional<Scheme.Scrolling.Modifiers>
    typealias Action = Scheme.Scrolling.Modifiers.Action

    private let modifiers: Modifiers
    private let keySimulator: KeySimulating
    private let smoothing: SmoothedScrollingTransformer?
    // A held speed modifier can span pauses longer than a scroll gesture.
    private var wheelRemainders: [ScrollInput.Axis: WheelRemainder] = [:]
    private let actionRecognizer: ScrollActionRecognizer
    private let commandState: CommandState
    private let highResolutionWheelMultiplier: (EventTransformerContext) -> Int?
    private let monotonicClock: () -> UInt64
    private let zoomShortcut: (Bool) -> KeyEquivalentResolver.Shortcut?
    private let performCommand: CommandPerformer

    private let postPinchZoom: (CGSGesturePhase, Double) -> Void
    private var activePinchAxis: ScrollInput.Axis?

    /// Shared by all app and display routes for one physical device.
    final class CommandState {
        let volume = ScrollActionThrottle(intervalNanoseconds: modifierCommandThrottleIntervalNanoseconds)
        let brightness = ScrollActionThrottle(intervalNanoseconds: modifierCommandThrottleIntervalNanoseconds)
        let desktop = ScrollActionThrottle(intervalNanoseconds: modifierCommandThrottleIntervalNanoseconds)
        let continuousDesktop = ScrollActionThrottle()
        private var lastActivity: UInt64?
        private var missionControlDispatched = false

        func resetMissionControl() {
            lastActivity = nil
            missionControlDispatched = false
        }

        func allowsMissionControl(hasPhase: Bool, hasStep: Bool, at now: UInt64) -> Bool {
            // Only wheels without explicit gesture boundaries need an idle timeout.
            if !hasPhase, let last = lastActivity, now < last || now - last >= missionControlGestureIdleNanoseconds {
                missionControlDispatched = false
            }
            lastActivity = now
            guard hasStep, !missionControlDispatched else {
                return false
            }
            missionControlDispatched = true
            return true
        }

        func reset() {
            volume.reset()
            brightness.reset()
            desktop.reset()
            continuousDesktop.reset()
            resetMissionControl()
        }
    }

    init(
        modifiers: Modifiers,
        smoothing: SmoothedScrollingTransformer? = nil,
        keySimulator: KeySimulating? = nil,
        scrollGesture: ScrollGestureOwnership = .init(),
        commandState: CommandState = .init(),
        highResolutionWheelMultiplier: @escaping (EventTransformerContext) -> Int? = { _ in nil },
        postPinchZoom: @escaping (CGSGesturePhase, Double) -> Void = { phase, magnification in
            GestureEvent(zoomSource: nil, phase: phase, magnification: magnification)?.post(tap: .cgSessionEventTap)
        },
        monotonicClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        zoomShortcut: @escaping (Bool) -> KeyEquivalentResolver.Shortcut? = defaultZoomShortcut,
        performCommand: @escaping CommandPerformer = ModifierActionsTransformer.performDefaultCommand
    ) {
        self.modifiers = modifiers
        self.commandState = commandState
        self.smoothing = smoothing
        self.keySimulator = keySimulator ?? Self.defaultKeySimulator
        actionRecognizer = ScrollActionRecognizer(gesture: scrollGesture)
        self.postPinchZoom = postPinchZoom
        self.highResolutionWheelMultiplier = highResolutionWheelMultiplier
        self.monotonicClock = monotonicClock
        self.zoomShortcut = zoomShortcut
        self.performCommand = performCommand
    }

    private static func performDefaultCommand(_ command: ScrollActionCommand) {
        switch command {
        case .volumeUp:
            postSystemDefinedKey(.soundUp)
        case .volumeDown:
            postSystemDefinedKey(.soundDown)
        case .brightnessUp:
            postSystemDefinedKey(.brightnessUp)
        case .brightnessDown:
            postSystemDefinedKey(.brightnessDown)
        case .spaceLeft:
            postSymbolicHotKeyEvent(.spaceLeft)
        case .spaceRight:
            postSymbolicHotKeyEvent(.spaceRight)
        case .missionControl:
            missionControl()
        case .appExpose:
            appExpose()
        }
    }

    private static func postSymbolicHotKeyEvent(_ hotkey: SymbolicHotKey) {
        do {
            try KeyKit.postSymbolicHotKey(
                hotkey,
                eventSourceUserData: CGEvent.linearMouseSyntheticEventUserData
            )
        } catch {
            os_log(
                "Failed to post symbolic hot key %{public}@: %{public}@",
                log: log,
                type: .error,
                String(describing: hotkey),
                String(describing: error)
            )
        }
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
        if let activePinchAxis {
            guard scrollWheelEventView.deltaXSignum != 0 || scrollWheelEventView.deltaYSignum != 0 else {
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
            actionRecognizer.discardMovement()
            commandState.resetMissionControl()
        }
        defer {
            if phase == .ended || phase == .cancelled {
                actionRecognizer.discardMovement()
                commandState.resetMissionControl()
            }
        }
        guard let modifiers = axis == .vertical ? modifiers.vertical : modifiers.horizontal else {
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
        case .changeVolume, .changeBrightness, .switchDesktop:
            guard scrollWheelEventView.momentumPhase == .none else {
                return nil
            }
            let axis: ScrollInput.Axis = scrollWheelEventView.deltaYSignum != 0 ? .vertical : .horizontal
            let result = scrollCommandSteps(
                for: scrollWheelEventView,
                axis: axis,
                flags: event.flags,
                policy: .steps,
                in: context
            )
            guard result.count >= 1,
                  let command = Self.scrollCommand(for: action, axis: axis, positive: result.positive) else {
                return nil
            }
            if action == .switchDesktop {
                let throttle = result.isContinuous ? commandState.continuousDesktop : commandState.desktop
                guard throttle.allowsAction(on: axis, at: monotonicClock()) else {
                    return nil
                }
                performCommand(command)
                return nil
            }
            var count = result.count
            if result.coalescesPulses {
                let throttle = action == .changeVolume ? commandState.volume : commandState.brightness
                guard throttle.allowsAction(on: axis, at: monotonicClock()) else {
                    return nil
                }
                count = 1
            }
            for _ in 0 ..< count {
                performCommand(command)
            }
            return nil
        case .missionControl:
            guard scrollWheelEventView.momentumPhase == .none else {
                return nil
            }
            let axis: ScrollInput.Axis = scrollWheelEventView.deltaYSignum != 0 ? .vertical : .horizontal
            let result = scrollCommandSteps(
                for: scrollWheelEventView,
                axis: axis,
                flags: event.flags,
                policy: .steps,
                in: context
            )
            guard commandState.allowsMissionControl(
                hasPhase: scrollWheelEventView.scrollPhase != nil,
                hasStep: result.count >= 1,
                at: monotonicClock()
            ), let command = Self.scrollCommand(for: action, axis: axis, positive: result.positive) else {
                return nil
            }
            performCommand(command)
            return nil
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
            let steps = scrollCommandSteps(
                for: scrollWheelEventView,
                axis: axis,
                flags: event.flags,
                policy: .steps,
                in: context
            ).count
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
            updatePinchZoom(scrollWheelEventView, routingAxis: routingAxis, reverse: action == .pinchZoomReversed)
            return nil
        }

        return event
    }

    /// One step per wheel event or high-resolution detent, and one per 32 pt
    /// of continuous input (trackpads, Magic Mouse, pixel-distance scrolling).
    private func scrollCommandSteps(
        for view: ScrollWheelEventView,
        axis: ScrollInput.Axis,
        flags: CGEventFlags,
        policy: ScrollActionRecognizer.Policy,
        in context: EventTransformerContext
    ) -> (count: Int, positive: Bool, coalescesPulses: Bool, isContinuous: Bool) {
        actionRecognizer.updateModifiers(flags.rawValue)
        if view.scrollPhase == .began {
            actionRecognizer.beginGesture()
        }
        defer {
            if view.scrollPhase == .ended || view.scrollPhase == .cancelled {
                actionRecognizer.endGesture()
            }
        }
        guard view.scrollPhase != .cancelled,
              let input = ScrollInput.read(
                  from: view,
                  highResolutionMultiplier: highResolutionWheelMultiplier(context),
                  axis: axis
              ) else {
            return (0, false, false, false)
        }
        let count = actionRecognizer.consume(input, mapping: 0, policy: policy, at: monotonicClock())
        let isContinuous = input.units == .points || input.hasPhase
        return (count, input.delta > 0, input.units == .lines && !input.hasPhase, isContinuous)
    }

    private static func scrollCommand(
        for action: Action,
        axis: ScrollInput.Axis,
        positive: Bool
    ) -> ScrollActionCommand? {
        switch action {
        case .changeVolume:
            let increases = axis == .horizontal ? !positive : positive
            return increases ? .volumeUp : .volumeDown
        case .changeBrightness:
            let increases = axis == .horizontal ? !positive : positive
            return increases ? .brightnessUp : .brightnessDown
        case .switchDesktop:
            return positive ? .spaceLeft : .spaceRight
        case .missionControl:
            return positive ? .missionControl : .appExpose
        default:
            return nil
        }
    }

    private func updatePinchZoom(_ view: ScrollWheelEventView, routingAxis: ScrollInput.Axis, reverse: Bool) {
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

        let magnification = delta * 0.005 * (reverse ? -1 : 1)
        postPinchZoom(.changed, magnification)
        os_log("pinch zoom changed: magnification=%f", log: Self.log, type: .info, magnification)
    }

    private func endPinchZoom() {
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
        actionRecognizer.discardMovement()
        endPinchZoom()
    }
}

private extension ScrollWheelEventView {
    var modifierAxis: ScrollInput.Axis {
        deltaYSignum != 0 ? .vertical : .horizontal
    }
}
