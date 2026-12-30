// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import Foundation

/// Shared timing and movement policy for structured button mappings.
///
/// These values live outside individual mappings. Configurable long-press and
/// swipe settings come from the matched scheme.
struct ButtonMappingPolicy: Equatable {
    static let `default` = Self(
        chordWindow: 0.08,
        longPressDuration: Scheme.Buttons.LongPress().effectiveTimeInterval,
        swipeThreshold: Scheme.Buttons.Swipe.defaultThreshold,
        swipeDeadZone: 40
    )

    var chordWindow: TimeInterval
    var longPressDuration: TimeInterval
    var swipeThreshold: Double
    var swipeDeadZone: Double
    var lockPointer = false

    static func configured(
        by swipe: Scheme.Buttons.Swipe,
        longPress: Scheme.Buttons.LongPress = .init()
    ) -> Self {
        var policy = Self.default
        policy.longPressDuration = longPress.effectiveTimeInterval
        policy.swipeThreshold = swipe.effectiveThreshold
        policy.lockPointer = swipe.lockPointer ?? false
        return policy
    }

    var chordWindowNanoseconds: UInt64 {
        UInt64(chordWindow * 1_000_000_000)
    }

    var longPressNanoseconds: UInt64 {
        UInt64(longPressDuration * 1_000_000_000)
    }
}

struct ButtonMappingEngine {
    typealias Mapping = Scheme.Buttons.Mapping
    typealias Button = Mapping.Button
    typealias Action = Mapping.Action
    typealias PressAction = Mapping.PressAction

    enum SwipeDirection: Equatable {
        case up, down, left, right
    }

    enum LifecycleEvent: Equatable {
        case began(PressAction, buttons: Set<Button>)
        case ended(PressAction, buttons: Set<Button>)
    }

    enum PointerHandling: Equatable {
        case forwardAsMovement
        case remap(to: CGMouseButton)
    }

    struct Output: Equatable {
        struct CompletedChord: Equatable {
            var buttons: Set<Button>
            var priority: Int
        }

        var consumesEvent = false
        /// The current physical event belongs to an unresolved interaction and
        /// must be retained until that interaction commits or falls back.
        var buffersEvent = false
        var actions = [Action]()
        /// The final action in this output is the impulse from this wheel mapping.
        var wheelMappingIndex: Int?
        var lifecycleEvents = [LifecycleEvent]()
        var replaysBufferedEvents = false
        /// A pending interaction committed, so its retained physical events
        /// must not be visible to the system or a later fallback stream.
        var discardsBufferedEvents = false
        /// The current event belongs to a fallback stream whose buffered prefix
        /// has already been replayed and must follow the same delivery path.
        var forwardsCapturedEvent = false
        var pointerHandling: PointerHandling?
        /// Internal precedence used when concurrent recognizers can accept the
        /// same physical event. Higher values follow the normal mapping
        /// specificity and configuration-order rules.
        /// A consumed event without a priority continues an already-owned stream.
        var recognitionPriority: Int?
        /// The button chord considered by this event, excluding held modifiers.
        // swiftlint:disable:next discouraged_optional_collection
        var recognitionChord: Set<Button>?
        var recognitionComplete = false
        var recognitionFallback: CompletedChord?

        var completedChord: CompletedChord? {
            if recognitionComplete, let buttons = recognitionChord, let priority = recognitionPriority {
                return .init(buttons: buttons, priority: priority)
            }
            return recognitionFallback
        }

        mutating func append(_ output: Self) {
            consumesEvent = consumesEvent || output.consumesEvent
            buffersEvent = buffersEvent || output.buffersEvent
            actions += output.actions
            lifecycleEvents += output.lifecycleEvents
            replaysBufferedEvents = replaysBufferedEvents || output.replaysBufferedEvents
            discardsBufferedEvents = discardsBufferedEvents || output.discardsBufferedEvents
            forwardsCapturedEvent = forwardsCapturedEvent || output.forwardsCapturedEvent
            pointerHandling = output.pointerHandling ?? pointerHandling
            if let chord = output.recognitionChord {
                recognitionChord = chord
                recognitionComplete = output.recognitionComplete
                recognitionFallback = output.recognitionFallback
                recognitionPriority = output.recognitionPriority
            } else {
                recognitionPriority = max(recognitionPriority ?? Int.min, output.recognitionPriority ?? Int.min)
                if recognitionPriority == Int.min {
                    recognitionPriority = nil
                }
            }
        }
    }

    enum State: Equatable {
        case idle
        case waitingForChord
        case tracking
        case committed
    }

    private struct Candidate {
        var index: Int
        var mapping: Mapping
        var trigger: Mapping.Trigger
    }

    private enum Commitment {
        case statefulAction
        case impulse
    }

    private struct Resolution {
        var candidate: Candidate
        var activatedAt: UInt64
    }

    private struct Session {
        var startedAt: UInt64
        var candidates: [Candidate]
        var capturesHeldPrefix: Bool
        var capturedButtons: Set<Button>
        var heldPrefixButtons: Set<Button>
        var resolution: Resolution?
        var commitment: Commitment?
        var deltaX = 0.0
        var deltaY = 0.0

        /// Includes reused modifiers whose down events were consumed by an
        /// earlier mapping and are therefore absent from this session's buffer.
        var involvedButtons: Set<Button> {
            if let resolution {
                return capturedButtons.union(resolution.candidate.trigger.whileHeld ?? [])
            }
            return candidates.reduce(into: capturedButtons) {
                $0.formUnion($1.trigger.whileHeld ?? [])
            }
        }
    }

    private struct ActiveCapture {
        var buttons: Set<Button>
        var remainingButtons: Set<Button>
        var heldButtons: Set<Button>
        var pressAction: PressAction?
        var blocksImpulses: Bool
        var locksPointer: Bool
    }

    private let mappings: [Mapping]
    private let policy: ButtonMappingPolicy
    private var pressedButtons = Set<Button>()
    private var pressedAt = [Button: UInt64]()
    private var session: Session?
    private var activeCaptures = [ActiveCapture]()
    /// Prefixes already consumed by a completed mapping remain available as
    /// modifiers, while their physical releases still belong to this engine.
    private var retainedHeldButtons = Set<Button>()
    /// Buttons whose buffered down event has already been replayed after a
    /// failed match. Keep ownership until release so the stream stays balanced.
    private var passthroughButtons = Set<Button>()

    init(
        mappings: [Mapping],
        policy: ButtonMappingPolicy = .default
    ) {
        let normalizedMappings = mappings
            .map { mapping in
                var mapping = mapping
                mapping.normalizeAsStructured()
                return mapping
            }
            .filter(\.valid)
            .reduce(into: [Mapping]()) { merged, mapping in
                guard let trigger = mapping.trigger,
                      let index = merged.firstIndex(where: {
                          $0.trigger?.isEquivalent(to: trigger) == true
                      }) else {
                    merged.append(mapping)
                    return
                }
                merged[index].mergeOutcomes(from: mapping)
            }
        self.mappings = normalizedMappings.filter(Self.hasConfiguredAction)
        self.policy = policy
    }

    var state: State {
        if !activeCaptures.isEmpty {
            return .committed
        }
        guard let session else {
            return retainedHeldButtons.isEmpty ? .idle : .committed
        }
        if session.commitment != nil {
            return .committed
        }
        if session.resolution != nil {
            return .tracking
        }
        return .waitingForChord
    }

    /// Whether this engine still owns input that must be routed back to it.
    ///
    /// `passthroughButtons` are deliberately included even though `state` can
    /// be `.idle`: their down events have already been replayed, so their up
    /// events must follow the same transformer route to keep the click stream
    /// balanced.
    var hasActiveInteraction: Bool {
        session != nil || !activeCaptures.isEmpty || !retainedHeldButtons.isEmpty || !passthroughButtons.isEmpty
    }

    func ownsInteraction(containing button: Button) -> Bool {
        session?.capturedButtons.contains(button) == true ||
            activeCaptures.contains { $0.remainingButtons.contains(button) } ||
            retainedHeldButtons.contains(button) ||
            passthroughButtons.contains(button)
    }

    func ownsInteraction(overlapping button: Button) -> Bool {
        let containsOverlappingButton: (Set<Button>) -> Bool = { buttons in
            buttons.contains { $0.canRepresentSamePhysicalInput(as: button) }
        }

        return session.map { containsOverlappingButton($0.capturedButtons) } == true ||
            activeCaptures.contains { containsOverlappingButton($0.remainingButtons) } ||
            containsOverlappingButton(retainedHeldButtons) ||
            containsOverlappingButton(passthroughButtons)
    }

    /// Motion is still fed to the recognizer while the visible pointer is anchored.
    var locksPointer: Bool {
        policy.lockPointer &&
            (activeCaptures.contains(where: \.locksPointer) || session.map(locksPointer(in:)) == true)
    }

    private func locksPointer(in session: Session) -> Bool {
        if let resolution = session.resolution {
            return hasSwipeAction(resolution.candidate.mapping)
        }
        return session.candidates.contains { hasSwipeAction($0.mapping) }
    }

    private func hasSwipeAction(_ mapping: Mapping) -> Bool {
        guard configuredPressAction(mapping.outcomes?.press) == nil,
              let swipe = mapping.outcomes?.swipe else {
            return false
        }
        return [swipe.up, swipe.down, swipe.left, swipe.right].contains { Self.isConfigured($0) }
    }

    var nextDeadline: UInt64? {
        guard let session, session.commitment == nil else {
            return nil
        }

        if let resolution = session.resolution {
            guard configuredAction(resolution.candidate.mapping.outcomes?.longPress) != nil else {
                return nil
            }
            return resolution.activatedAt &+ policy.longPressNanoseconds
        }

        guard !session.candidates.isEmpty else {
            return nil
        }
        return session.startedAt &+ policy.chordWindowNanoseconds
    }

    mutating func buttonDown(
        _ button: Button,
        modifierFlags: CGEventFlags,
        at timestamp: UInt64
    ) -> Output {
        var output = advance(to: timestamp)

        if pressedButtons.contains(button) {
            if passthroughButtons.contains(button) {
                output.consumesEvent = true
                output.forwardsCapturedEvent = true
            } else if activeCaptures.contains(where: { $0.remainingButtons.contains(button) }) ||
                retainedHeldButtons.contains(button) ||
                session?.capturedButtons.contains(button) == true {
                output.consumesEvent = true
            }
            return output
        }

        pressedButtons.insert(button)
        pressedAt[button] = timestamp

        if activeCaptures.contains(where: { $0.remainingButtons.contains(button) }) {
            output.consumesEvent = true
            return output
        }

        // A released modifier can be pressed again before the previous input
        // is released. Keep its new physical stream in the same interaction.
        if activeCaptures.contains(where: { $0.heldButtons.contains(button) }) {
            retainedHeldButtons.insert(button)
            output.consumesEvent = true
            return output
        }

        if var session {
            if session.capturedButtons.contains(button) {
                output.consumesEvent = true
                return output
            }

            let genericFlags = ModifierState.generic(from: modifierFlags)
            let orderedCandidates = buttonCandidates(containing: button, modifierFlags: genericFlags)
            let takesOverHeldPrefix = session.commitment == nil && orderedCandidates.contains { candidate in
                let heldButtons = Set(candidate.trigger.whileHeld ?? [])
                return !heldButtons.isEmpty &&
                    !heldButtons.isDisjoint(with: session.capturedButtons) &&
                    heldButtons.isSubset(of: session.capturedButtons.union(retainedHeldButtons))
            }
            if takesOverHeldPrefix {
                session = .init(
                    startedAt: timestamp,
                    candidates: orderedCandidates,
                    capturesHeldPrefix: hasHeldPrefix(button, modifierFlags: genericFlags),
                    capturedButtons: session.capturedButtons.union([button]),
                    heldPrefixButtons: session.heldPrefixButtons
                )
                self.session = session
                output.consumesEvent = true
                output.buffersEvent = true
                output.recognitionPriority = recognitionPriority(of: orderedCandidates)
                output.recognitionChord = orderedCandidates.max(by: candidateIsLessSpecific)?.trigger.chordButtons
                output.append(resolveIfPossible(at: timestamp, force: false))
                return output
            }

            if session.resolution == nil,
               session.candidates.contains(where: { $0.trigger.chordButtons.contains(button) }) {
                session.capturedButtons.insert(button)
                self.session = session
                output.consumesEvent = true
                output.buffersEvent = true
                output.recognitionPriority = recognitionPriority(of: session.candidates)
                output.recognitionChord = session.candidates.max(by: candidateIsLessSpecific)?.trigger.chordButtons
                output.append(resolveIfPossible(at: timestamp, force: false))
                return output
            }

            if session.commitment == nil,
               extendsHeldPrefix(
                   with: button,
                   capturedButtons: session.capturedButtons,
                   modifierFlags: genericFlags
               ) {
                session.capturedButtons.insert(button)
                session.heldPrefixButtons.insert(button)
                self.session = session
                output.consumesEvent = true
                output.buffersEvent = true
                output.recognitionPriority = heldPrefixRecognitionPriority(
                    adding: button,
                    to: session.capturedButtons,
                    modifierFlags: genericFlags
                )
            }
            return output
        }

        let genericFlags = ModifierState.generic(from: modifierFlags)
        let candidates = buttonCandidates(containing: button, modifierFlags: genericFlags)
        let capturesHeldPrefix = hasHeldPrefix(button, modifierFlags: genericFlags)
        guard !candidates.isEmpty || capturesHeldPrefix else {
            return output
        }

        // Keep unrelated clicks in their own recognition lane so a pending
        // single-button action cannot prevent reuse of these held modifiers.
        if !retainedHeldButtons.isEmpty {
            let reusesHeldPrefix = candidates.contains {
                !retainedHeldButtons.isDisjoint(with: $0.trigger.whileHeld ?? [])
            }
            let extendsRetainedPrefix = mappings.contains {
                $0.trigger?.modifierFlags == genericFlags &&
                    $0.trigger?.whileHeld?.contains(button) == true &&
                    !retainedHeldButtons.isDisjoint(with: $0.trigger?.whileHeld ?? [])
            }
            guard reusesHeldPrefix || extendsRetainedPrefix else {
                return output
            }
        }

        session = .init(
            startedAt: timestamp,
            candidates: candidates,
            capturesHeldPrefix: capturesHeldPrefix,
            capturedButtons: [button],
            heldPrefixButtons: capturesHeldPrefix ? [button] : []
        )
        output.consumesEvent = true
        output.buffersEvent = true
        output.recognitionPriority = recognitionPriority(of: candidates) ??
            heldPrefixRecognitionPriority(
                adding: button,
                to: [],
                modifierFlags: genericFlags
            )
        output.recognitionChord = candidates.max(by: candidateIsLessSpecific)?.trigger.chordButtons
        output.append(resolveIfPossible(at: timestamp, force: false))
        return output
    }

    /// Tries aliases for one physical control without letting an inapplicable,
    /// more-specific alias hide a less-specific configured mapping.
    mutating func buttonDown(
        firstMatching buttons: [Button],
        modifierFlags: CGEventFlags,
        at timestamp: UInt64
    ) -> (button: Button?, output: Output) {
        let advancedOutput = advance(to: timestamp)
        let advancedEngine = self

        for button in buttons {
            var candidateEngine = advancedEngine
            let eventOutput = candidateEngine.buttonDown(
                button,
                modifierFlags: modifierFlags,
                at: timestamp
            )
            guard eventOutput.consumesEvent else {
                continue
            }

            self = candidateEngine
            var output = advancedOutput
            output.append(eventOutput)
            return (button, output)
        }

        return (nil, advancedOutput)
    }

    mutating func buttonUp(
        _ button: Button,
        modifierFlags _: CGEventFlags,
        at timestamp: UInt64
    ) -> Output {
        var output = advance(to: timestamp)
        defer {
            pressedButtons.remove(button)
            pressedAt[button] = nil
        }

        if passthroughButtons.remove(button) != nil {
            output.consumesEvent = true
            output.forwardsCapturedEvent = true
            return output
        }

        let releasesRetainedHeldButton = retainedHeldButtons.remove(button) != nil
        output.consumesEvent = output.consumesEvent || releasesRetainedHeldButton

        if let release = releaseActiveCapture(containing: button) {
            output.append(release)
            return output
        }

        guard var session, session.involvedButtons.contains(button) else {
            return output
        }

        output.consumesEvent = true
        output.buffersEvent = !releasesRetainedHeldButton

        if let resolution = session.resolution,
           !resolution.candidate.trigger.statefulButtons.contains(button) {
            session.capturedButtons.remove(button)
            session.heldPrefixButtons.remove(button)
            self.session = session
            return output
        }

        if session.resolution == nil {
            output.append(resolveIfPossible(at: timestamp, force: true, releasingButton: button))
            guard let updatedSession = self.session else {
                if let release = releaseActiveCapture(containing: button) {
                    output.append(release)
                }
                return output
            }
            session = updatedSession
        }

        if session.commitment == nil {
            if let action = configuredAction(session.resolution?.candidate.mapping.outcomes?.shortPress) {
                output.actions.append(action)
                session.commitment = .statefulAction
                output.discardsBufferedEvents = true
            } else {
                output.append(abandon(session, releasingButton: button))
                return output
            }
        }

        commit(session, blocksImpulses: false)
        if let release = releaseActiveCapture(containing: button) {
            output.append(release)
        }

        return output
    }

    mutating func buttonUp(
        firstMatching buttons: [Button],
        modifierFlags: CGEventFlags,
        at timestamp: UInt64
    ) -> (button: Button?, output: Output) {
        let advancedOutput = advance(to: timestamp)
        let advancedEngine = self

        for button in buttons {
            var candidateEngine = advancedEngine
            let eventOutput = candidateEngine.buttonUp(
                button,
                modifierFlags: modifierFlags,
                at: timestamp
            )
            guard eventOutput.consumesEvent else {
                continue
            }

            self = candidateEngine
            var output = advancedOutput
            output.append(eventOutput)
            return (button, output)
        }

        return (nil, advancedOutput)
    }

    mutating func pointerMoved(
        for button: Button? = nil,
        deltaX: Double,
        deltaY: Double,
        at timestamp: UInt64
    ) -> Output {
        var output = advance(to: timestamp)

        if let button, passthroughButtons.contains(button) {
            output.consumesEvent = true
            output.forwardsCapturedEvent = true
            return output
        }

        if let button,
           let active = activeCaptures.first(where: { $0.remainingButtons.contains(button) }) {
            output.consumesEvent = true
            switch active.pressAction?.behavior {
            case .repeat, .hold:
                output.pointerHandling = .forwardAsMovement
            case .remap:
                if let target = active.pressAction?.action.remappedMouseButton {
                    output.pointerHandling = .remap(to: target)
                }
            case .perform, nil:
                break
            }
            return output
        }

        if let button, retainedHeldButtons.contains(button), session?.involvedButtons.contains(button) != true {
            output.consumesEvent = true
            return output
        }

        guard var session else {
            return output
        }

        if let button, !session.involvedButtons.contains(button) {
            return output
        }

        output.consumesEvent = true
        output.buffersEvent = button.map { !retainedHeldButtons.contains($0) } ?? true
        guard session.commitment == nil else {
            return output
        }

        session.deltaX += deltaX
        session.deltaY += deltaY
        self.session = session

        guard session.resolution != nil,
              let direction = swipeDirection(deltaX: session.deltaX, deltaY: session.deltaY),
              let action = configuredAction(swipeAction(in: session, direction: direction)) else {
            return output
        }

        output.actions.append(action)
        output.discardsBufferedEvents = true
        session.commitment = .statefulAction
        commit(session)
        return output
    }

    mutating func wheel(
        _ direction: Mapping.ScrollDirection,
        modifierFlags: CGEventFlags,
        at timestamp: UInt64
    ) -> Output {
        var output = advance(to: timestamp)
        let flags = ModifierState.generic(from: modifierFlags)
        let availableButtons = availableButtonsForImpulse

        let candidate = mappings.enumerated()
            .compactMap { index, mapping -> Candidate? in
                guard let trigger = mapping.trigger,
                      case let .wheel(candidateDirection) = trigger.input,
                      candidateDirection == direction,
                      trigger.modifierFlags == flags,
                      Set(trigger.whileHeld ?? []).isSubset(of: availableButtons),
                      configuredAction(mapping.action) != nil else {
                    return nil
                }
                return .init(index: index, mapping: mapping, trigger: trigger)
            }
            .max { lhs, rhs in
                let lhsSpecificity = lhs.trigger.whileHeld?.count ?? 0
                let rhsSpecificity = rhs.trigger.whileHeld?.count ?? 0
                if lhsSpecificity == rhsSpecificity {
                    return lhs.index < rhs.index
                }
                return lhsSpecificity < rhsSpecificity
            }

        guard let candidate, let action = configuredAction(candidate.mapping.action) else {
            return output
        }

        output.consumesEvent = true
        output.actions.append(action)
        output.wheelMappingIndex = candidate.index
        output.recognitionPriority = recognitionPriority(of: candidate)

        let heldButtons = Set(candidate.trigger.whileHeld ?? [])
        if var session, !heldButtons.isDisjoint(with: session.involvedButtons) {
            session.commitment = .impulse
            commit(
                session,
                blocksImpulses: false,
                additionalHeldButtons: heldButtons,
                locksPointer: false
            )
            output.discardsBufferedEvents = true
        }

        return output
    }

    mutating func advance(to timestamp: UInt64) -> Output {
        var output = Output()
        guard let session, session.commitment == nil else {
            return output
        }

        if session.resolution == nil,
           !session.candidates.isEmpty,
           timestamp >= session.startedAt &+ policy.chordWindowNanoseconds {
            output.append(resolveIfPossible(at: timestamp, force: true))
        }

        guard var updatedSession = self.session,
              updatedSession.commitment == nil,
              let resolution = updatedSession.resolution,
              timestamp >= resolution.activatedAt &+ policy.longPressNanoseconds,
              let action = configuredAction(resolution.candidate.mapping.outcomes?.longPress) else {
            return output
        }

        output.actions.append(action)
        output.discardsBufferedEvents = true
        updatedSession.commitment = .statefulAction
        commit(updatedSession, locksPointer: false)
        return output
    }

    mutating func reset() -> Output {
        let shouldReplay = session != nil && session?.commitment == nil
        let lifecycleEvents = activeCaptures.compactMap { active -> LifecycleEvent? in
            guard let pressAction = active.pressAction else {
                return nil
            }
            return .ended(pressAction, buttons: active.buttons)
        }
        session = nil
        activeCaptures.removeAll()
        retainedHeldButtons.removeAll()
        passthroughButtons.removeAll()
        pressedButtons.removeAll()
        pressedAt.removeAll()
        return .init(lifecycleEvents: lifecycleEvents, replaysBufferedEvents: shouldReplay)
    }

    /// Cancels an interaction after a higher-priority recognizer claims the
    /// same physical button stream, such as Gesture Button recognizing a drag.
    mutating func cancelInteractions(
        containing button: Button,
        replayingBufferedEvents: Bool = false
    ) -> Output {
        var canceled = retainedHeldButtons.remove(button) != nil
        var canceledPendingSession = false
        var lifecycleEvents = [LifecycleEvent]()

        if let session, session.involvedButtons.contains(button) {
            if replayingBufferedEvents {
                self.session = nil
            } else {
                // Discarding a pending interaction consumes its physical
                // prefix too. Keep the other buttons until their releases.
                commit(session)
            }
            canceled = true
            canceledPendingSession = true
        }

        for index in activeCaptures.indices.reversed()
            where activeCaptures[index].buttons.contains(button) ||
            activeCaptures[index].remainingButtons.contains(button) {
            var active = activeCaptures[index]
            active.locksPointer = false
            if active.buttons.contains(button), let pressAction = active.pressAction {
                lifecycleEvents.append(.ended(pressAction, buttons: active.buttons))
                active.pressAction = nil
            }

            active.remainingButtons.remove(button)
            if retainHeldButtons(from: active) {
                activeCaptures.remove(at: index)
            } else {
                activeCaptures[index] = active
            }
            canceled = true
        }

        guard canceled else {
            return .init()
        }

        pressedButtons.remove(button)
        pressedAt[button] = nil
        passthroughButtons.remove(button)
        return .init(
            consumesEvent: true,
            lifecycleEvents: lifecycleEvents,
            replaysBufferedEvents: canceledPendingSession && replayingBufferedEvents,
            discardsBufferedEvents: canceledPendingSession && !replayingBufferedEvents
        )
    }

    private var availableButtonsForImpulse: Set<Button> {
        let capturedButtons = activeCaptures.reduce(into: Set<Button>()) {
            if $1.blocksImpulses {
                $0.formUnion($1.remainingButtons)
            }
        }
        return pressedButtons.subtracting(capturedButtons)
    }

    private func buttonCandidates(containing button: Button, modifierFlags: CGEventFlags) -> [Candidate] {
        mappings.enumerated().compactMap { index, mapping in
            guard let trigger = mapping.trigger,
                  case .button = trigger.input,
                  trigger.chordButtons.contains(button),
                  trigger.modifierFlags == modifierFlags,
                  Set(trigger.whileHeld ?? []).isSubset(of: pressedButtons),
                  trigger.statefulButtons.isDisjoint(with: activelyCapturedButtons) else {
                return nil
            }
            return .init(index: index, mapping: mapping, trigger: trigger)
        }
    }

    private func recognitionPriority(of candidate: Candidate) -> Int {
        candidate.trigger.specificityScore * (mappings.count + 1) + candidate.index
    }

    private func recognitionPriority(of candidates: [Candidate]) -> Int? {
        candidates.map(recognitionPriority(of:)).max()
    }

    private func heldPrefixRecognitionPriority(
        adding button: Button,
        to capturedButtons: Set<Button>,
        modifierFlags: CGEventFlags
    ) -> Int? {
        mappings.enumerated()
            .compactMap { index, mapping -> Int? in
                guard let trigger = mapping.trigger,
                      trigger.modifierFlags == modifierFlags,
                      let whileHeld = trigger.whileHeld,
                      trigger.statefulButtons.isDisjoint(with: activelyCapturedButtons) else {
                    return nil
                }
                let heldButtons = Set(whileHeld)
                guard heldButtons.contains(button),
                      capturedButtons.isSubset(of: heldButtons) else {
                    return nil
                }
                return trigger.specificityScore * (mappings.count + 1) + index
            }
            .max()
    }

    private func hasHeldPrefix(_ button: Button, modifierFlags: CGEventFlags) -> Bool {
        mappings.contains { mapping in
            guard let trigger = mapping.trigger,
                  trigger.modifierFlags == modifierFlags,
                  trigger.statefulButtons.isDisjoint(with: activelyCapturedButtons) else {
                return false
            }
            return trigger.whileHeld?.contains(button) == true
        }
    }

    private func extendsHeldPrefix(
        with button: Button,
        capturedButtons: Set<Button>,
        modifierFlags: CGEventFlags
    ) -> Bool {
        mappings.contains { mapping in
            guard let trigger = mapping.trigger,
                  trigger.modifierFlags == modifierFlags,
                  let whileHeld = trigger.whileHeld,
                  trigger.statefulButtons.isDisjoint(with: activelyCapturedButtons) else {
                return false
            }
            let heldButtons = Set(whileHeld)
            return heldButtons.contains(button) && capturedButtons.isSubset(of: heldButtons)
        }
    }

    private mutating func resolveIfPossible(
        at timestamp: UInt64,
        force: Bool,
        releasingButton: Button? = nil
    ) -> Output {
        guard var session, session.resolution == nil else {
            return .init()
        }

        let completed = session.candidates.filter { candidate in
            candidate.trigger.chordButtons.isSubset(of: pressedButtons) &&
                chordIsWithinWindow(candidate.trigger.chordButtons) &&
                Set(candidate.trigger.whileHeld ?? []).isSubset(of: pressedButtons)
        }

        guard let best = completed.max(by: candidateIsLessSpecific) else {
            if force {
                if !session.capturesHeldPrefix {
                    return abandon(session, releasingButton: releasingButton)
                }
                // The prefix can still be used by a later ordered or wheel
                // mapping, but these simultaneous candidates have expired.
                session.candidates.removeAll()
                self.session = session
            }
            return .init()
        }

        let longerChord = session.candidates
            .filter { candidate in
                !force && candidateIsLessSpecific(best, candidate) &&
                    best.trigger.chordButtons.isStrictSubset(of: candidate.trigger.chordButtons) &&
                    !candidate.trigger.chordButtons.isSubset(of: pressedButtons)
            }
            .max(by: candidateIsLessSpecific)
        if let longerChord {
            return .init(
                recognitionPriority: recognitionPriority(of: longerChord),
                recognitionChord: longerChord.trigger.chordButtons,
                recognitionFallback: .init(
                    buttons: best.trigger.chordButtons,
                    priority: recognitionPriority(of: best)
                )
            )
        }

        let activatedAt = best.trigger.chordButtons.compactMap { pressedAt[$0] }.max() ?? timestamp
        session.resolution = .init(candidate: best, activatedAt: activatedAt)
        if let pressAction = configuredPressAction(best.mapping.outcomes?.press) {
            session.commitment = .statefulAction
            let buttons = best.trigger.statefulButtons
            self.session = session
            commit(session, pressAction: pressAction)
            return .init(
                lifecycleEvents: [.began(pressAction, buttons: buttons)],
                discardsBufferedEvents: true,
                recognitionPriority: recognitionPriority(of: best),
                recognitionChord: best.trigger.chordButtons,
                recognitionComplete: true
            )
        }
        if let direction = swipeDirection(deltaX: session.deltaX, deltaY: session.deltaY),
           let action = configuredAction(swipeAction(in: session, direction: direction)) {
            session.commitment = .statefulAction
            commit(session)
            return .init(
                actions: [action],
                discardsBufferedEvents: true,
                recognitionPriority: recognitionPriority(of: best),
                recognitionChord: best.trigger.chordButtons,
                recognitionComplete: true
            )
        }
        self.session = session
        return .init(
            recognitionPriority: recognitionPriority(of: best),
            recognitionChord: best.trigger.chordButtons,
            recognitionComplete: true
        )
    }

    private func candidateIsLessSpecific(_ lhs: Candidate, _ rhs: Candidate) -> Bool {
        let lhsSpecificity = lhs.trigger.specificityScore
        let rhsSpecificity = rhs.trigger.specificityScore
        if lhsSpecificity == rhsSpecificity {
            return lhs.index < rhs.index
        }
        return lhsSpecificity < rhsSpecificity
    }

    private func chordIsWithinWindow(_ buttons: Set<Button>) -> Bool {
        let timestamps = buttons.compactMap { pressedAt[$0] }
        guard timestamps.count == buttons.count,
              let first = timestamps.min(),
              let last = timestamps.max() else {
            return false
        }
        return last &- first <= policy.chordWindowNanoseconds
    }

    private func swipeDirection(deltaX: Double, deltaY: Double) -> SwipeDirection? {
        let absX = abs(deltaX)
        let absY = abs(deltaY)
        let magnitude = sqrt(deltaX * deltaX + deltaY * deltaY)
        guard magnitude >= policy.swipeThreshold else {
            return nil
        }

        if absX > absY {
            guard absY < policy.swipeDeadZone else {
                return nil
            }
            return deltaX > 0 ? .right : .left
        }

        guard absX < policy.swipeDeadZone else {
            return nil
        }
        return deltaY > 0 ? .down : .up
    }

    private func swipeAction(in session: Session, direction: SwipeDirection) -> Action? {
        guard let swipe = session.resolution?.candidate.mapping.outcomes?.swipe else {
            return nil
        }
        switch direction {
        case .up:
            return swipe.up
        case .down:
            return swipe.down
        case .left:
            return swipe.left
        case .right:
            return swipe.right
        }
    }

    private func configuredAction(_ action: Action?) -> Action? {
        Self.isConfigured(action) ? action : nil
    }

    private static func hasConfiguredAction(_ mapping: Mapping) -> Bool {
        guard let trigger = mapping.trigger else {
            return false
        }

        switch trigger.input {
        case .wheel:
            return isConfigured(mapping.action)
        case .button:
            let outcomes = mapping.outcomes
            return isConfigured(outcomes?.press?.action) ||
                isConfigured(outcomes?.shortPress) ||
                isConfigured(outcomes?.longPress) ||
                isConfigured(outcomes?.swipe?.up) ||
                isConfigured(outcomes?.swipe?.down) ||
                isConfigured(outcomes?.swipe?.left) ||
                isConfigured(outcomes?.swipe?.right)
        }
    }

    private static func isConfigured(_ action: Action?) -> Bool {
        guard let action else {
            return false
        }
        if case .arg0(.auto) = action {
            return false
        }
        return true
    }

    private func configuredPressAction(_ pressAction: PressAction?) -> PressAction? {
        guard let pressAction, configuredAction(pressAction.action) != nil else {
            return nil
        }
        return pressAction
    }

    private var activelyCapturedButtons: Set<Button> {
        activeCaptures.reduce(into: passthroughButtons) {
            $0.formUnion($1.remainingButtons)
        }
    }

    private mutating func abandon(_ session: Session, releasingButton: Button? = nil) -> Output {
        var remainingButtons = session.capturedButtons.intersection(pressedButtons)
        if let releasingButton {
            remainingButtons.remove(releasingButton)
        }
        passthroughButtons.formUnion(remainingButtons)
        self.session = nil
        return .init(replaysBufferedEvents: true)
    }

    private mutating func releaseActiveCapture(containing button: Button) -> Output? {
        guard let index = activeCaptures.firstIndex(where: { $0.remainingButtons.contains(button) }) else {
            return nil
        }

        var active = activeCaptures[index]
        var output = Output(consumesEvent: true)
        if active.buttons.contains(button), let pressAction = active.pressAction {
            output.lifecycleEvents.append(.ended(pressAction, buttons: active.buttons))
            active.pressAction = nil
        }
        active.remainingButtons.remove(button)
        if retainHeldButtons(from: active) {
            activeCaptures.remove(at: index)
        } else {
            activeCaptures[index] = active
        }
        return output
    }

    private mutating func retainHeldButtons(from active: ActiveCapture) -> Bool {
        guard active.pressAction == nil, active.remainingButtons.isSubset(of: active.heldButtons) else {
            return false
        }
        retainedHeldButtons.formUnion(active.remainingButtons)
        return true
    }

    private mutating func commit(
        _ session: Session,
        pressAction: PressAction? = nil,
        blocksImpulses: Bool = true,
        additionalHeldButtons: Set<Button> = [],
        locksPointer: Bool? = nil
    ) {
        let trigger = session.resolution?.candidate.trigger
        let buttons = (trigger?.statefulButtons ?? session.capturedButtons).union(additionalHeldButtons)
        let heldButtons = session.heldPrefixButtons
            .union(trigger?.whileHeld ?? [])
            .union(additionalHeldButtons)
            .subtracting((trigger?.chordButtons ?? []).subtracting(additionalHeldButtons))
        let active = ActiveCapture(
            buttons: buttons,
            remainingButtons: buttons.union(session.capturedButtons).intersection(pressedButtons),
            heldButtons: heldButtons,
            pressAction: pressAction,
            blocksImpulses: blocksImpulses,
            locksPointer: locksPointer ?? self.locksPointer(in: session)
        )
        retainedHeldButtons.subtract(active.remainingButtons)
        if !retainHeldButtons(from: active) {
            activeCaptures.append(active)
        }
        self.session = nil
    }
}
