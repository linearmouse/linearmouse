// MIT License
// Copyright (c) 2021-2026 LinearMouse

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
    private let actionRecognizer: ScrollActionRecognizer
    private let stepThrottle = ScrollActionThrottle(
        intervalNanoseconds: ModifierActionsTransformer.modifierCommandThrottleIntervalNanoseconds
    )
    private let continuousThrottle = ScrollActionThrottle()
    private let highResolutionWheelMultiplier: (EventTransformerContext) -> Int?
    private let monotonicClock: () -> UInt64
    private let zoomShortcut: (Bool) -> KeyEquivalentResolver.Shortcut?
    private let performCommand: CommandPerformer

    private var pinchZoomBegan = false
    private var pinchZoomReversed = false
    private var missionControlLastEventTimes: [ScrollInput.Axis: UInt64] = [:]
    private var missionControlActivePhasedAxes = Set<ScrollInput.Axis>()

    init(
        modifiers: Modifiers,
        keySimulator: KeySimulating? = nil,
        scrollGesture: ScrollGestureOwnership = .init(),
        highResolutionWheelMultiplier: @escaping (EventTransformerContext) -> Int? = { _ in nil },
        monotonicClock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        zoomShortcut: @escaping (Bool) -> KeyEquivalentResolver.Shortcut? = defaultZoomShortcut,
        performCommand: @escaping CommandPerformer = ModifierActionsTransformer.performDefaultCommand
    ) {
        self.modifiers = modifiers
        self.keySimulator = keySimulator ?? Self.defaultKeySimulator
        actionRecognizer = ScrollActionRecognizer(gesture: scrollGesture)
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
        if pinchZoomBegan {
            return handlePinchZoom(event, reverse: pinchZoomReversed)
        }

        guard event.type == .scrollWheel else {
            return event
        }

        let scrollWheelEventView = ScrollWheelEventView(event)
        // Gesture boundaries end zoom progress even when they do not reach the
        // zoom action, e.g. without movement or after the modifier is released.
        // A zooming end sample is still counted before its progress is cleared.
        let phase = scrollWheelEventView.scrollPhase
        if phase == .began {
            actionRecognizer.discardMovement()
            missionControlLastEventTimes.removeAll()
            missionControlActivePhasedAxes.removeAll()
        }
        defer {
            if phase == .ended || phase == .cancelled {
                actionRecognizer.discardMovement()
                missionControlLastEventTimes.removeAll()
                missionControlActivePhasedAxes.removeAll()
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
                let throttle = result.isContinuous ? continuousThrottle : stepThrottle
                guard throttle.allowsAction(on: axis, at: monotonicClock()) else {
                    return nil
                }
                performCommand(command)
                return nil
            }
            var count = result.count
            if result.coalescesPulses {
                guard stepThrottle.allowsAction(on: axis, at: monotonicClock()) else {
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
            if scrollWheelEventView.scrollPhase != nil {
                guard !missionControlActivePhasedAxes.contains(axis),
                      result.count >= 1,
                      let command = Self.scrollCommand(for: action, axis: axis, positive: result.positive) else {
                    return nil
                }
                missionControlActivePhasedAxes.insert(axis)
                performCommand(command)
                return nil
            }
            let now = monotonicClock()
            if let previousEventTime = missionControlLastEventTimes[axis],
               now >= previousEventTime,
               now - previousEventTime < Self.missionControlGestureIdleNanoseconds {
                if result.hasInput {
                    missionControlLastEventTimes[axis] = now
                }
                return nil
            }
            guard result.count >= 1,
                  let command = Self.scrollCommand(for: action, axis: axis, positive: result.positive) else {
                return nil
            }
            missionControlLastEventTimes[axis] = now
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
            let axis: ScrollInput.Axis = scrollWheelEventView.deltaYSignum != 0 ? .vertical : .horizontal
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
    private func scrollCommandSteps(
        for view: ScrollWheelEventView,
        axis: ScrollInput.Axis,
        flags: CGEventFlags,
        policy: ScrollActionRecognizer.Policy,
        in context: EventTransformerContext
    ) -> (count: Int, positive: Bool, coalescesPulses: Bool, isContinuous: Bool, hasInput: Bool) {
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
            return (0, false, false, false, false)
        }
        let count = actionRecognizer.consume(input, mapping: 0, policy: policy, at: monotonicClock())
        let isContinuous = input.units == .points || input.hasPhase
        return (count, input.delta > 0, input.units == .lines && !input.hasPhase, isContinuous, true)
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
        // A reused route must not resume an earlier gesture's zoom progress.
        // Gesture ownership is shared and stays with the momentum tail.
        actionRecognizer.discardMovement()
        stepThrottle.reset()
        continuousThrottle.reset()
        missionControlLastEventTimes.removeAll()
        missionControlActivePhasedAxes.removeAll()
        if pinchZoomBegan {
            pinchZoomBegan = false
            pinchZoomReversed = false
            GestureEvent(zoomSource: nil, phase: .ended, magnification: 0)?.post(tap: .cgSessionEventTap)
            os_log("ModifierActionsTransformer is inactive, pinch zoom ended", log: Self.log, type: .info)
        }
    }
}
