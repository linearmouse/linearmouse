// MIT License
// Copyright (c) 2021-2026 LinearMouse

import ApplicationServices
import Foundation
import os.log

final class AutoScrollTransformer {
    typealias ActivationHitProvider = (CGEvent) -> AutoScrollActivationHit?
    typealias LongPressTimerScheduler = (TimeInterval, @escaping () -> Void) -> (() -> Void)?
    typealias ScrollTargetResolver = (CGPoint) -> AutoScrollScrollTarget?

    static let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "AutoScroll")

    private static let deadZone: Double = 10
    private static let timerInterval: TimeInterval = 1.0 / 60.0

    // Follows Firefox's autoscroll curve, implemented independently: the offset
    // is divided into 12px steps, and past the first step the speed grows with
    // the offset to the power of 1.5, in pixels per 20ms.
    // See ThirdPartyNotices/Firefox.txt for the source reference.
    private static let accelerationStep: Double = 12
    private static let accelerationInterval: TimeInterval = 0.02
    /// Caps the time a single tick may cover so a stall doesn't cause a jump.
    private static let maxTickInterval: TimeInterval = 0.1
    /// Keeps each event's delta well inside the signed 16.16 fixed-point
    /// scroll fields, which overflow past 32,767.
    static let maxScrollDeltaPerEvent: Double = 10_000

    private let trigger: Scheme.Buttons.Mapping
    private let modes: [Scheme.Buttons.AutoScroll.Mode]
    private let toggleActivation: Scheme.Buttons.AutoScroll.ToggleActivation
    private let reverse: Bool
    private let longPressDuration: TimeInterval
    private let scheduleLongPressTimer: LongPressTimerScheduler
    private let activationHitProvider: ActivationHitProvider?
    private let scrollTargetResolver: ScrollTargetResolver?
    private let fallbackEventSink: (CGEvent) -> Void

    private enum Session {
        case toggle
        case hold
        case pendingToggleOrHold
    }

    private struct DeferredEvent {
        var event: CGEvent
        var sink: EventTransformerContext.Continuation
    }

    private enum PendingActivationStrategy {
        case movement(Session)
        case longPress(Session)
        case movementOrLongPress

        var schedulesLongPress: Bool {
            switch self {
            case .longPress, .movementOrLongPress:
                return true
            case .movement:
                return false
            }
        }
    }

    private enum PendingActivationCause {
        case movement
        case longPress
    }

    private struct PendingActivation {
        var anchor: CGPoint
        /// The anchor in global display coordinates, for resolving the scroll target.
        var targetLocation: CGPoint
        var current: CGPoint
        var bufferedEvents: [DeferredEvent]
        var strategy: PendingActivationStrategy
        var isPhysicalTrigger: Bool
    }

    private enum State {
        case idle
        case pending(PendingActivation)
        case active(anchor: CGPoint, current: CGPoint, session: Session)
    }

    /// Live pointer stages can outlast a replay, including when its events cross routes.
    private(set) var motionReplayGeneration: UInt64 = 0

    var onPointerMotionRequirementChanged: (() -> Void)?
    var needsPointerMotion: Bool {
        hasPendingActivation || isAutoscrollActive
    }

    private var state: State = .idle {
        didSet {
            // Pending activation needs the very first delta to distinguish a
            // click from a drag. Timers can also end an interaction.
            if case .idle = oldValue {
                if needsPointerMotion {
                    onPointerMotionRequirementChanged?()
                }
            } else if !needsPointerMotion {
                onPointerMotionRequirementChanged?()
            }
        }
    }

    private var suppressTriggerUp = false
    private var suppressedExitMouseButton: CGMouseButton?
    private var longPressTimerCancellation: (() -> Void)?
    private var longPressTimerGeneration: UInt64 = 0
    private var timer: EventThreadTimer?
    private let indicatorController = AutoScrollIndicatorWindowController()
    private var lastIndicatorLocation: CGPoint?
    private var lastTickTime: TimeInterval?
    /// Sub-pixel scroll distance carried over to the next tick, per axis.
    private var scrollRemainder = CGVector.zero
    private var scrollTarget: AutoScrollScrollTarget?
    private let accessibilityActivationClassifier = AutoScrollAccessibilityActivationClassifier()

    static func shouldStartAutoScroll(for hit: AutoScrollActivationHit?) -> Bool {
        hit?.isPressable != true
    }

    init(
        trigger: Scheme.Buttons.Mapping,
        modes: [Scheme.Buttons.AutoScroll.Mode],
        toggleActivation: Scheme.Buttons.AutoScroll.ToggleActivation = .shortPress,
        reverse: Bool = false,
        longPressDuration: TimeInterval = ButtonMappingPolicy.default.longPressDuration,
        longPressTimerScheduler: @escaping LongPressTimerScheduler = AutoScrollTransformer
            .scheduleEventThreadLongPressTimer,
        activationHitProvider: ActivationHitProvider? = nil,
        scrollTargetResolver: ScrollTargetResolver? = nil,
        eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }
    ) {
        self.trigger = trigger
        self.modes = modes
        self.toggleActivation = toggleActivation
        self.reverse = reverse
        self.longPressDuration = longPressDuration
        scheduleLongPressTimer = longPressTimerScheduler
        self.activationHitProvider = activationHitProvider
        self.scrollTargetResolver = scrollTargetResolver
        fallbackEventSink = eventSink
    }

    deinit {
        longPressTimerCancellation?()
        DispatchQueue.main.async { [indicatorController] in
            indicatorController.hide()
        }
    }
}

extension AutoScrollTransformer: EventTransformer {
    var handlesPointerMotion: Bool {
        needsPointerMotion
    }

    func needsDeferredEventContinuation(for event: CGEvent) -> Bool {
        // Only pending activation buffers movement for possible click replay.
        !event.type.isPointerMotion || hasPendingActivation
    }

    func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        guard !SettingsState.shared.recording else {
            if case .pending = state {
                // Drain older input first, then resume the event that started recording
                // as live input. A replay token would suppress its cursor correction.
                let current = deferredEvent(event, in: context)
                replayPendingActivation()
                current.sink(current.event, nil)
                return nil
            }

            cancelInteractionForButtonMappingRecording()
            return event
        }

        if case .pending = state,
           isAnyMouseDownEvent(event),
           !matchesTriggerButton(event) {
            replayPendingActivation(including: deferredEvent(event, in: context))
            return nil
        }

        if case let .active(_, _, session) = state,
           session == .toggle,
           isAnyMouseDownEvent(event),
           !matchesTriggerButton(event) {
            suppressedExitMouseButton = MouseEventView(event).mouseButton
            deactivate()
            return nil
        }

        if let suppressedExitMouseButton,
           isMouseUpEvent(event, for: suppressedExitMouseButton) {
            self.suppressedExitMouseButton = nil
            return nil
        }

        switch event.type {
        case triggerMouseDownEventType:
            return handleTriggerDown(event, in: context)
        case triggerMouseUpEventType:
            return handleTriggerUp(event, in: context)
        case triggerMouseDraggedEventType, .mouseMoved:
            return handlePointerMoved(event, in: context)
        default:
            return event
        }
    }

    private var triggerMouseDownEventType: CGEventType {
        triggerMouseButton.fixedCGEventType(of: .otherMouseDown)
    }

    private var triggerMouseUpEventType: CGEventType {
        triggerMouseButton.fixedCGEventType(of: .otherMouseUp)
    }

    private var triggerMouseDraggedEventType: CGEventType {
        triggerMouseButton.fixedCGEventType(of: .otherMouseDragged)
    }

    private var triggerMouseButton: CGMouseButton {
        let defaultButton = UInt32(CGMouseButton.center.rawValue)
        let buttonNumber = trigger.button?.syntheticMouseButtonNumber ?? Int(defaultButton)
        return CGMouseButton(rawValue: UInt32(buttonNumber)) ?? .center
    }

    private var triggerIsLogitechControl: Bool {
        trigger.button?.logitechControl != nil
    }

    private func handleTriggerDown(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        guard matchesTriggerButton(event) else {
            return event
        }

        if case let .active(_, _, session) = state, session == .toggle {
            guard hasToggleMode else {
                return nil
            }

            deactivate()
            suppressTriggerUp = true
            return nil
        }

        guard matchesActivationTrigger(event) else {
            return event
        }

        if usesLongPressToggle {
            let strategy: PendingActivationStrategy = hasHoldMode
                ? .movementOrLongPress
                : .longPress(.toggle)
            beginPendingActivation(
                with: event,
                in: context,
                strategy: strategy
            )
            return nil
        }

        if isHoldOnlyMode {
            beginPendingActivation(with: event, in: context, strategy: .movement(.hold))
            return nil
        }

        let activationHitResult: AutoScrollActivationHit?
        if let activationHitProvider {
            activationHitResult = activationHitProvider(event)
        } else {
            activationHitResult = activationHit(for: event)
        }
        guard Self.shouldStartAutoScroll(for: activationHitResult) else {
            // Delay the native stream only until movement distinguishes a click from
            // an Auto Scroll drag. A click replays the complete stream in order.
            beginPendingActivation(
                with: event,
                in: context,
                strategy: .movement(activationSession)
            )
            return nil
        }

        activate(at: pointerLocation(for: event), targetLocation: event.location, session: activationSession)
        suppressTriggerUp = true
        return nil
    }

    private func handleTriggerUp(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        guard matchesTriggerButton(event) else {
            return event
        }

        if case .pending = state {
            replayPendingActivation(including: deferredEvent(event, in: context))
            return nil
        }

        guard suppressTriggerUp else {
            return event
        }

        switch state {
        case .pending:
            break

        case let .active(anchor, current, session):
            switch session {
            case .hold:
                deactivate()
            case .pendingToggleOrHold:
                if exceedsDeadZone(from: anchor, to: current) {
                    deactivate()
                } else {
                    state = .active(anchor: anchor, current: current, session: .toggle)
                }
            case .toggle:
                break
            }

        case .idle:
            break
        }

        suppressTriggerUp = false
        return nil
    }

    private func handlePointerMoved(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        switch state {
        case var .pending(pending):
            let isTriggerDrag = event.type == triggerMouseDraggedEventType
                && matchesTriggerButton(event)
            let isLogitechMove = triggerIsLogitechControl && event.type == .mouseMoved
            guard isTriggerDrag || isLogitechMove else {
                return event
            }

            let point = pointerLocation(for: event)
            pending.current = point
            if isTriggerDrag {
                pending.bufferedEvents.append(deferredEvent(event, in: context))
            }
            state = .pending(pending)

            if exceedsDeadZone(from: pending.anchor, to: point),
               activatePending(for: .movement) {
                return handlePointerMoved(event, in: context)
            }

            return isTriggerDrag ? nil : event

        case let .active(anchor, _, session):
            let point = pointerLocation(for: event)
            let resolvedSession: Session
            let isTriggerDrag = event.type == triggerMouseDraggedEventType
                && matchesTriggerButton(event)
            let isDragOrLogitechMove = isTriggerDrag
                || (triggerIsLogitechControl && event.type == .mouseMoved)
            if session == .pendingToggleOrHold,
               isDragOrLogitechMove,
               exceedsDeadZone(from: anchor, to: point) {
                resolvedSession = .hold
            } else {
                resolvedSession = session
            }

            state = .active(anchor: anchor, current: point, session: resolvedSession)

            if isTriggerDrag, suppressTriggerUp {
                return nil
            }

            return event

        case .idle:
            return event
        }
    }

    var isAutoscrollActive: Bool {
        if case .active = state {
            return true
        }
        return false
    }

    private var hasPendingActivation: Bool {
        if case .pending = state {
            return true
        }
        return false
    }

    private func deferredEvent(_ event: CGEvent, in context: EventTransformerContext) -> DeferredEvent {
        .init(
            event: event.copy() ?? event,
            sink: context.continuation(fallback: fallbackEventSink)
        )
    }

    private func beginPendingActivation(
        with event: CGEvent,
        in context: EventTransformerContext,
        strategy: PendingActivationStrategy
    ) {
        let point = pointerLocation(for: event)
        beginPendingActivation(
            at: point,
            targetLocation: event.location,
            bufferedEvents: [deferredEvent(event, in: context)],
            strategy: strategy,
            isPhysicalTrigger: true
        )
    }

    private func beginPendingActivation(
        at point: CGPoint,
        targetLocation: CGPoint,
        bufferedEvents: [DeferredEvent],
        strategy: PendingActivationStrategy,
        isPhysicalTrigger: Bool
    ) {
        cancelLongPressTimer()
        state = .pending(.init(
            anchor: point,
            targetLocation: targetLocation,
            current: point,
            bufferedEvents: bufferedEvents,
            strategy: strategy,
            isPhysicalTrigger: isPhysicalTrigger
        ))

        if strategy.schedulesLongPress {
            schedulePendingLongPressActivation()
        }
    }

    private func replayPendingActivation(including finalEvent: DeferredEvent? = nil) {
        guard case let .pending(pending) = state else {
            return
        }

        state = .idle
        cancelLongPressTimer()
        var events = pending.bufferedEvents
        if let finalEvent {
            events.append(finalEvent)
        }
        // Share fractional pointer movement only within this pending activation.
        let batch = EventTransformerContext.ReplayBatch()
        let hasMotion = events.contains(where: \.event.type.isPointerMotion)
        for event in events {
            event.sink(event.event, batch)
        }
        if hasMotion {
            motionReplayGeneration &+= 1
        }
    }

    @discardableResult
    private func activatePending(for cause: PendingActivationCause) -> Bool {
        guard case let .pending(pending) = state else {
            return false
        }

        let session: Session
        switch (pending.strategy, cause) {
        case let (.movement(pendingSession), .movement),
             let (.longPress(pendingSession), .longPress):
            session = pendingSession
        case (.movementOrLongPress, .movement):
            session = .hold
        case (.movementOrLongPress, .longPress):
            session = .pendingToggleOrHold
        default:
            return false
        }

        cancelLongPressTimer()
        suppressTriggerUp = pending.isPhysicalTrigger
        activate(
            at: pending.anchor,
            current: pending.current,
            targetLocation: pending.targetLocation,
            session: session
        )
        return true
    }

    private func schedulePendingLongPressActivation() {
        longPressTimerGeneration &+= 1
        let generation = longPressTimerGeneration
        longPressTimerCancellation = scheduleLongPressTimer(
            longPressDuration
        ) { [weak self] in
            self?.longPressThresholdReached(generation: generation)
        }
    }

    private func longPressThresholdReached(generation: UInt64) {
        guard generation == longPressTimerGeneration,
              case .pending = state else {
            return
        }

        longPressTimerCancellation = nil
        activatePending(for: .longPress)
    }

    private func cancelLongPressTimer() {
        longPressTimerGeneration &+= 1
        longPressTimerCancellation?()
        longPressTimerCancellation = nil
    }

    private static func scheduleEventThreadLongPressTimer(
        interval: TimeInterval,
        handler: @escaping () -> Void
    ) -> (() -> Void)? {
        guard let timer = EventThread.shared.scheduleTimer(
            interval: interval,
            repeats: false,
            handler: handler
        ) else {
            return nil
        }

        return {
            timer.invalidate()
        }
    }

    private func matchesActivationTrigger(_ event: CGEvent) -> Bool {
        guard matchesTriggerButton(event) else {
            return false
        }

        return trigger.matches(modifierFlags: event.flags)
    }

    private func matchesTriggerButton(_ event: CGEvent) -> Bool {
        guard let eventButton = MouseEventView(event).mouseButton else {
            return false
        }

        return eventButton == triggerMouseButton
    }

    private func isAnyMouseDownEvent(_ event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return true
        default:
            return false
        }
    }

    private func isMouseUpEvent(_ event: CGEvent, for button: CGMouseButton) -> Bool {
        guard let eventButton = MouseEventView(event).mouseButton else {
            return false
        }

        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return eventButton == button
        default:
            return false
        }
    }

    private func activate(
        at point: CGPoint,
        current: CGPoint? = nil,
        targetLocation: CGPoint,
        session: Session
    ) {
        os_log(
            "Auto scroll activated (modes=%{public}@, button=%{public}d)",
            log: Self.log,
            type: .info,
            modes.map(\.rawValue).joined(separator: ","),
            Int(triggerMouseButton.rawValue)
        )

        suppressedExitMouseButton = nil
        // Resolve before the indicator appears so the hit test cannot land on it.
        scrollTarget = scrollTargetResolver?(targetLocation)
        let current = current ?? point
        state = .active(anchor: point, current: current, session: session)
        lastIndicatorLocation = current
        lastTickTime = ProcessInfo.processInfo.systemUptime
        scrollRemainder = .zero
        let delta = CGVector(dx: current.x - point.x, dy: current.y - point.y)
        DispatchQueue.main.async { [indicatorController] in
            indicatorController.show(at: point)
            indicatorController.update(delta: delta)
        }
        startTimerIfNeeded()
    }

    private func startTimerIfNeeded() {
        guard timer == nil else {
            return
        }

        timer = EventThread.shared.scheduleTimer(
            interval: Self.timerInterval,
            repeats: true
        ) { [weak self] in
            self?.tick()
        }
    }

    private func tick() {
        guard case let .active(anchor, current, _) = state else {
            return
        }

        // Input stays at full precision; the HUD only needs the latest position
        // at the existing scroll timer's 60 Hz, not a main-queue task per report.
        if lastIndicatorLocation != current {
            lastIndicatorLocation = current
            let delta = CGVector(dx: current.x - anchor.x, dy: current.y - anchor.y)
            DispatchQueue.main.async { [indicatorController] in
                indicatorController.update(delta: delta)
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = min(Self.maxTickInterval, max(0, now - (lastTickTime ?? now)))
        lastTickTime = now

        let distance = Self.scrollDistance(from: anchor, to: current, over: elapsed, reverse: reverse)
        let (horizontal, horizontalRemainder) = Self.scrollDelta(for: scrollRemainder.dx + distance.dx)
        let (vertical, verticalRemainder) = Self.scrollDelta(for: scrollRemainder.dy + distance.dy)
        scrollRemainder = CGVector(dx: horizontalRemainder, dy: verticalRemainder)

        guard horizontal != 0 || vertical != 0 else {
            return
        }

        postContinuousScrollEvent(horizontal: horizontal, vertical: vertical)
    }

    /// The scroll wheel distance on each axis for the pointer's offset from the anchor.
    /// Unreversed, the view moves toward the pointer; reversed, the content follows
    /// the pointer as if it were being dragged.
    static func scrollDistance(
        from anchor: CGPoint,
        to current: CGPoint,
        over elapsed: TimeInterval,
        reverse: Bool
    ) -> CGVector {
        let direction: Double = reverse ? -1 : 1
        return CGVector(
            dx: direction * scrollDistance(forOffset: anchor.x - current.x, over: elapsed),
            dy: direction * scrollDistance(forOffset: current.y - anchor.y, over: elapsed)
        )
    }

    /// The distance, in pixels, to scroll for a pointer offset over a period of time.
    static func scrollDistance(forOffset offset: Double, over elapsed: TimeInterval) -> Double {
        let steps = offset / accelerationStep
        guard abs(steps) > 1 else {
            return 0
        }

        let distancePerInterval = steps * abs(steps).squareRoot() - (steps > 0 ? 1 : -1)
        return distancePerInterval * elapsed / accelerationInterval
    }

    /// Splits a desired distance into the whole pixels to scroll now and the
    /// fraction to carry, so slow speeds still move steadily instead of being
    /// rounded away. Distance beyond the per-event limit is dropped.
    static func scrollDelta(for distance: Double) -> (delta: Double, remainder: Double) {
        let limit = maxScrollDeltaPerEvent
        guard abs(distance) <= limit else {
            return (distance > 0 ? limit : -limit, 0)
        }

        let delta = distance.rounded(.towardZero)
        return (delta, distance - delta)
    }

    private func postContinuousScrollEvent(horizontal: Double, vertical: Double) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: 0,
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }

        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: vertical)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: vertical)
        event.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: horizontal)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: horizontal)
        event.flags = []
        if let scrollTarget {
            scrollTarget.post(event)
        } else {
            fallbackEventSink(event)
        }
    }

    private var hasToggleMode: Bool {
        modes.contains(.toggle)
    }

    private var hasHoldMode: Bool {
        modes.contains(.hold)
    }

    private var isHoldOnlyMode: Bool {
        hasHoldMode && !hasToggleMode
    }

    private var usesLongPressToggle: Bool {
        hasToggleMode && toggleActivation == .longPress
    }

    private var activationSession: Session {
        switch (hasToggleMode, hasHoldMode) {
        case (true, true):
            .pendingToggleOrHold
        case (false, true):
            .hold
        default:
            .toggle
        }
    }

    private func pointerLocation(for event: CGEvent) -> CGPoint {
        event.unflippedLocation
    }

    /// Logitech contexts carry the cursor in global display coordinates
    /// (top-left origin). Convert it to the space `unflippedLocation` uses so
    /// the anchor matches the pointer events that follow.
    private func pointerLocation(for context: LogitechEventContext) -> CGPoint {
        let mainDisplayHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: context.mouseLocation.x, y: mainDisplayHeight - context.mouseLocation.y)
    }

    private func exceedsDeadZone(from anchor: CGPoint, to point: CGPoint) -> Bool {
        abs(point.x - anchor.x) > Self.deadZone || abs(point.y - anchor.y) > Self.deadZone
    }

    private func cancelInteractionForButtonMappingRecording() {
        guard hasPendingActivation || isAutoscrollActive || suppressTriggerUp || suppressedExitMouseButton != nil else {
            return
        }

        suppressedExitMouseButton = nil
        deactivate()
    }

    private func hitTestPoint(for event: CGEvent) -> CGPoint {
        event.location
    }

    private func activationHit(for event: CGEvent) -> AutoScrollActivationHit? {
        guard AccessibilityPermission.enabled else {
            return nil
        }

        // Use the event snapshot position instead of re-sampling the current cursor location.
        // This keeps the AX hit-test anchored to the original click we are classifying.
        let point = hitTestPoint(for: event)
        let classification = accessibilityActivationClassifier.classify(at: point)
        logAccessibilityHit(
            initial: classification.initial,
            resolved: classification.resolved
        )
        return classification.resolved.hit
    }

    private func logAccessibilityHit(initial: AutoScrollActivationProbe, resolved: AutoScrollActivationProbe) {
        let initialPointDescription = String(format: "(%.1f, %.1f)", initial.point.x, initial.point.y)
        let resolvedPointDescription = String(format: "(%.1f, %.1f)", resolved.point.x, resolved.point.y)
        let initialPathDescription = initial.hit.path.isEmpty ? "-" : initial.hit.path.joined(separator: " -> ")
        let resolvedPathDescription = resolved.hit.path.isEmpty ? "-" : resolved.hit.path.joined(separator: " -> ")

        if initial.hit.summary == resolved.hit.summary,
           initial.hit.path == resolved.hit.path,
           initial.point == resolved.point {
            os_log(
                "Auto scroll AX hit result=%{public}@ point=%{public}@ path=%{public}@",
                log: Self.log,
                type: .info,
                resolved.hit.summary,
                resolvedPointDescription,
                resolvedPathDescription
            )
            return
        }

        os_log(
            "Auto scroll AX hit initial=%{public}@ initialPoint=%{public}@ initialPath=%{public}@ resolved=%{public}@ resolvedPoint=%{public}@ resolvedPath=%{public}@",
            log: Self.log,
            type: .info,
            initial.hit.summary,
            initialPointDescription,
            initialPathDescription,
            resolved.hit.summary,
            resolvedPointDescription,
            resolvedPathDescription
        )
    }
}

extension AutoScrollTransformer: LogitechControlEventHandling {
    func handleLogitechControlEvent(_ context: LogitechEventContext) -> LogitechControlEventHandlingResult {
        guard !SettingsState.shared.recording else {
            cancelInteractionForButtonMappingRecording()
            return .notHandled
        }

        guard let triggerLogitechControl = trigger.button?.logitechControl,
              context.matches(triggerLogitechControl) else {
            return .notHandled
        }

        if context.isPressed {
            // If already active in toggle mode, deactivate on re-press
            if case let .active(_, _, session) = state, session == .toggle {
                guard hasToggleMode else {
                    return .handled
                }
                deactivate()
                return .handled
            }

            guard trigger.matches(modifierFlags: context.modifierFlags) else {
                return .notHandled
            }

            if usesLongPressToggle {
                let strategy: PendingActivationStrategy = hasHoldMode
                    ? .movementOrLongPress
                    : .longPress(.toggle)
                beginPendingActivation(
                    at: pointerLocation(for: context),
                    targetLocation: context.mouseLocation,
                    bufferedEvents: [],
                    strategy: strategy,
                    isPhysicalTrigger: false
                )
                return .handledDeferringSyntheticFallback
            }

            if isHoldOnlyMode {
                beginPendingActivation(
                    at: pointerLocation(for: context),
                    targetLocation: context.mouseLocation,
                    bufferedEvents: [],
                    strategy: .movement(.hold),
                    isPhysicalTrigger: false
                )
                return .handledDeferringSyntheticFallback
            }

            activate(
                at: pointerLocation(for: context),
                targetLocation: context.mouseLocation,
                session: activationSession
            )
            return .handled
        }

        switch state {
        case .pending:
            replayPendingActivation()
            return .notHandled
        case let .active(anchor, current, session):
            switch session {
            case .hold:
                deactivate()
            case .pendingToggleOrHold:
                if exceedsDeadZone(from: anchor, to: current) {
                    deactivate()
                } else {
                    state = .active(anchor: anchor, current: current, session: .toggle)
                }
            case .toggle:
                break
            }
        default:
            break
        }

        return .handled
    }
}

extension AutoScrollTransformer: LogitechControlInteractionCanceling {
    @discardableResult
    func cancelLogitechControlInteraction(_ context: LogitechEventContext) -> Bool {
        guard let triggerLogitechControl = trigger.button?.logitechControl,
              context.matches(triggerLogitechControl),
              hasPendingActivation || isAutoscrollActive else {
            return false
        }

        deactivate()
        return true
    }
}

extension AutoScrollTransformer: Deactivatable {
    func deactivate() {
        replayPendingActivation()
        cancelLongPressTimer()

        if isAutoscrollActive {
            os_log("Auto scroll deactivated", log: Self.log, type: .info)
        }

        state = .idle
        scrollTarget = nil
        suppressTriggerUp = false
        DispatchQueue.main.async { [indicatorController] in
            indicatorController.hide()
        }

        timer?.invalidate()
        timer = nil
        lastTickTime = nil
        scrollRemainder = .zero
    }
}

extension AutoScrollTransformer {
    func matchesConfiguration(
        trigger: Scheme.Buttons.Mapping,
        modes: [Scheme.Buttons.AutoScroll.Mode],
        toggleActivation: Scheme.Buttons.AutoScroll.ToggleActivation,
        reverse: Bool,
        longPressDuration: TimeInterval
    ) -> Bool {
        self.trigger == trigger &&
            self.modes == modes &&
            self.toggleActivation == toggleActivation &&
            self.reverse == reverse &&
            self.longPressDuration == longPressDuration
    }
}
