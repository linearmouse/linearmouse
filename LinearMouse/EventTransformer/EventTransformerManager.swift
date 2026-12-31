// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Combine
import Defaults
import Foundation
import LRUCache
import os.log

class EventTransformerManager {
    static let shared = EventTransformerManager()
    static let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "EventTransformerManager")

    @Default(.bypassEventsFromOtherApplications) var bypassEventsFromOtherApplications

    private final class TransformerRoute {
        let id = UUID()
        let transformer: EventTransformer
        let autoScroll: AutoScrollTransformer?
        let autoScrollConfiguration: AutoScrollConfiguration?

        init(
            transformer: EventTransformer,
            autoScroll: AutoScrollTransformer?,
            autoScrollConfiguration: AutoScrollConfiguration?
        ) {
            self.transformer = transformer
            self.autoScroll = autoScroll
            self.autoScrollConfiguration = autoScrollConfiguration
        }
    }

    private struct AutoScrollConfiguration: Equatable {
        var trigger: Scheme.Buttons.Mapping
        var modes: [Scheme.Buttons.AutoScroll.Mode]
        var toggleActivation: Scheme.Buttons.AutoScroll.ToggleActivation
        var reverse: Bool
        var longPressDuration: TimeInterval

        init?(_ autoScroll: Scheme.Buttons.AutoScroll?, longPress: Scheme.Buttons.LongPress) {
            guard let autoScroll,
                  autoScroll.enabled ?? false,
                  let trigger = autoScroll.trigger,
                  trigger.valid else {
                return nil
            }

            self.trigger = trigger
            modes = autoScroll.normalizedModes
            toggleActivation = autoScroll.normalizedToggleActivation
            reverse = autoScroll.reverse ?? false
            longPressDuration = longPress.effectiveTimeInterval
        }
    }

    private var eventTransformerCache = LRUCache<CacheKey, TransformerRoute>(countLimit: 16)
    private var activeRoute: TransformerRoute?
    private var retiredRoutes = [UUID: TransformerRoute]()
    private var sharedAutoScrollTransformer: AutoScrollTransformer?

    /// A stateful transformer remains alive until the interaction it claimed
    /// has fully drained. It is injected into the newest matching route so the
    /// rest of the Scheme can switch immediately without losing the release.
    private struct ActiveInteraction {
        var route: TransformerRoute
        var transformer: EventTransformer
        var selection: RouteSelection
        /// Physical buttons whose down event was routed through `route` after
        /// this owner was established. Keep the route until their matching up
        /// events use the same preprocessing, even when the owner itself did
        /// not claim them.
        var pinnedMouseButtons = Set<CGMouseButton>()
    }

    private enum MouseButtonTransition {
        case pressed(CGMouseButton)
        case released(CGMouseButton)
    }

    private enum InteractionKey: Hashable {
        case device(Int32)
        case unidentified
    }

    private var activeInteractions = [InteractionKey: ActiveInteraction]()
    /// Persistently toggled pointer-to-scroll transformers, tracked per physical
    /// device independently of unfinished button-stream leases so new button
    /// streams use the current Scheme's mappings and recognizers.
    private var toggledPointerRedirects = [InteractionKey: PointerRedirectsToScrollTriggerTransformer]()
    /// Switching Spaces can select a different app route during one wheel stroke.
    /// Share its cooldown by physical device rather than by app/display configuration.
    private var scrollThrottles = [InteractionKey: ScrollActionThrottle]()
    private var scrollGestures = [InteractionKey: ScrollGestureOwnership]()

    private struct RouteSelection {
        var device: Device?
        var deviceID: Int32?
        var process: ProcessIdentity?
        var display: String?

        init(
            device: Device?,
            deviceID: Int32? = nil,
            process: ProcessIdentity?,
            display: String?
        ) {
            self.device = device
            self.deviceID = deviceID ?? device?.id
            self.process = process
            self.display = display
        }

        var interactionKey: InteractionKey {
            deviceID.map { .device($0) } ?? .unidentified
        }

        func mergingDevice(from previous: Self?) -> Self {
            guard device == nil, deviceID == nil, let previous,
                  previous.device != nil || previous.deviceID != nil else {
                return self
            }

            return .init(
                device: previous.device,
                deviceID: previous.deviceID,
                process: process,
                display: display
            )
        }
    }

    struct CacheKey: Hashable {
        var deviceID: Int32?
        var deviceMatcher: DeviceMatcher?
        var process: ProcessIdentity?
        var screen: String?

        init(
            deviceID: Int32? = nil,
            deviceMatcher: DeviceMatcher?,
            process: ProcessIdentity?,
            screen: String?
        ) {
            self.deviceID = deviceID
            self.deviceMatcher = deviceMatcher
            self.process = process
            self.screen = screen
        }
    }

    private var subscriptions = Set<AnyCancellable>()
    private var configuration = Configuration()
    private var hasConfigurationSnapshot = false
    private var configuredMotionRequirements: PointerMotionRequirements = []
    private(set) var usesProcessConditions = false
    var onPointerMotionRequirementsChanged: ((PointerMotionRequirements) -> Void)?
    private var publishedMotionRequirements: PointerMotionRequirements = []

    var pointerMotionRequirements: PointerMotionRequirements {
        if !activeInteractions.isEmpty
            || !toggledPointerRedirects.isEmpty
            || sharedAutoScrollTransformer?.needsPointerMotion == true {
            return .all
        }
        return configuredMotionRequirements
    }

    private func publishPointerMotionRequirements() {
        let requirements = pointerMotionRequirements
        guard requirements != publishedMotionRequirements else {
            return
        }
        publishedMotionRequirements = requirements
        onPointerMotionRequirementsChanged?(requirements)
    }

    private let warpPointer: (CGPoint) -> Void
    private let postEvent: (CGEvent, CGEventTapLocation) -> Void
    private let deviceIDForEvent: ((CGEvent) -> Int32?)?

    init(
        warpPointer: @escaping (CGPoint) -> Void = { CGWarpMouseCursorPosition($0) },
        postEvent: @escaping (CGEvent, CGEventTapLocation) -> Void = { $0.post(tap: $1) },
        deviceIDForEvent: ((CGEvent) -> Int32?)? = nil
    ) {
        self.warpPointer = warpPointer
        self.postEvent = postEvent
        self.deviceIDForEvent = deviceIDForEvent
        ConfigurationState.shared
            .$configuration
            .removeDuplicates()
            .sink { [weak self] configuration in
                guard let self else {
                    return
                }

                let update = {
                    let diff = ConfigurationDiff(
                        previous: self.hasConfigurationSnapshot ? self.configuration : nil,
                        current: configuration
                    )
                    if diff.affectsFocusFollowsMouse {
                        FocusFollowsMouseController.shared.configure(configuration)
                    }
                    self.configuration = configuration
                    self.hasConfigurationSnapshot = true
                    self.usesProcessConditions = configuration.usesProcessConditions
                    self.configuredMotionRequirements = .init(configuration: configuration)
                    if diff.affectsEventTransformers {
                        self.invalidateConfigurationState()
                    }
                    self.publishPointerMotionRequirements()
                }
                if EventThread.shared.performAndWait(update) == nil {
                    update()
                }
            }
            .store(in: &subscriptions)
    }

    /// Called from `EventThread.onWillStop` on the event thread.
    func resetForRestart() {
        forceResetState()
    }

    func clearToggledPointerRedirect(forDeviceID deviceID: Int32) {
        let cleanup: () -> Void = { [weak self] in
            self?.clearToggledPointerRedirectOnCurrentThread(forDeviceID: deviceID)
        }
        if EventThread.shared.isCurrent || !EventThread.shared.perform(cleanup) {
            cleanup()
        }
    }

    private func clearToggledPointerRedirectOnCurrentThread(forDeviceID deviceID: Int32) {
        var didChange = false
        let deviceKey = InteractionKey.device(deviceID)

        for key in [deviceKey, .unidentified] {
            if let redirectTrigger = toggledPointerRedirects.removeValue(forKey: key) {
                redirectTrigger.deactivate()
                didChange = true
            }
        }

        for key in [deviceKey, .unidentified] {
            guard let interaction = activeInteractions[key] else {
                continue
            }
            if let redirectTrigger = interaction.transformer as? PointerRedirectsToScrollTriggerTransformer {
                redirectTrigger.deactivate()
                activeInteractions[key] = nil
                deactivateRetiredRouteIfIdle(interaction.route)
                didChange = true
            } else if key == deviceKey,
                      let routeRedirect = pointerRedirectsToScrollTrigger(in: interaction.route.transformer),
                      routeRedirect.isToggledActive || routeRedirect.hasActiveInteraction {
                routeRedirect.deactivate()
                didChange = true
            }
        }

        if didChange {
            publishPointerMotionRequirements()
        }
    }

    private static let sourceBundleIdentifierBypassSet: Set<String> = [
        "cc.ffitch.shottr",
        "com.superultra.Homerow"
    ]

    static func shouldBypassSourceApplication(_ bundleIdentifier: String) -> Bool {
        sourceBundleIdentifierBypassSet.contains(bundleIdentifier)
    }

    func resolve(
        withCGEvent cgEvent: CGEvent,
        withSourcePid sourcePid: pid_t?,
        withTargetPid targetPid: pid_t?,
        withMouseLocationPid mouseLocationPid: pid_t?,
        withDisplay display: String?
    ) -> EventTransformerResolution {
        if EventThread.shared.isCurrent {
            return resolveOnCurrentThread(
                withCGEvent: cgEvent,
                withSourcePid: sourcePid,
                withTargetPid: targetPid,
                withMouseLocationPid: mouseLocationPid,
                withDisplay: display
            )
        }

        if let resolution = EventThread.shared.performAndWait({
            self.resolveOnCurrentThread(
                withCGEvent: cgEvent,
                withSourcePid: sourcePid,
                withTargetPid: targetPid,
                withMouseLocationPid: mouseLocationPid,
                withDisplay: display
            )
        }) {
            return resolution
        }

        return resolveOnCurrentThread(
            withCGEvent: cgEvent,
            withSourcePid: sourcePid,
            withTargetPid: targetPid,
            withMouseLocationPid: mouseLocationPid,
            withDisplay: display
        )
    }

    func get(
        withCGEvent cgEvent: CGEvent,
        withSourcePid sourcePid: pid_t?,
        withTargetPid targetPid: pid_t?,
        withMouseLocationPid mouseLocationPid: pid_t?,
        withDisplay display: String?
    ) -> EventTransformer {
        resolve(
            withCGEvent: cgEvent,
            withSourcePid: sourcePid,
            withTargetPid: targetPid,
            withMouseLocationPid: mouseLocationPid,
            withDisplay: display
        )
        .transformer
    }

    private func resolveOnCurrentThread(
        withCGEvent cgEvent: CGEvent,
        withSourcePid sourcePid: pid_t?,
        withTargetPid targetPid: pid_t?,
        withMouseLocationPid mouseLocationPid: pid_t?,
        withDisplay display: String?
    ) -> EventTransformerResolution {
        let device = DeviceManager.shared.deviceFromCGEvent(cgEvent)
        let pid = mouseLocationPid ?? targetPid
        let selection = RouteSelection(
            device: device,
            deviceID: device?.id ?? deviceIDForEvent?(cgEvent),
            process: pid?.processIdentity,
            display: display
        )

        let activeInteraction = activeInteraction(
            for: selection,
            allowsUnidentifiedOwnerForIdentifiedSelection: isInteractionContinuation(cgEvent)
        )
        let effectiveSelection = selection.mergingDevice(from: activeInteraction?.1.selection)
        let toggledRedirect = toggledPointerRedirect(
            for: effectiveSelection,
            allowsUnidentifiedOwnerForIdentifiedSelection: true
        )
        let mouseButtonTransition = mouseButtonTransition(for: cgEvent)

        if sourcePid != nil, bypassEventsFromOtherApplications, !cgEvent.isLinearMouseSyntheticEvent {
            if let (_, interaction) = activeInteraction,
               interactionOwnsContinuation(cgEvent, interaction: interaction) {
                // The owner must still receive its release even when the event
                // source would normally bypass LinearMouse. Use its original
                // route for this exceptional event so its preprocessing stays
                // identical to the accepted press.
                return drainingResolution(
                    transformer: pinnedButtonTransformer(
                        for: interaction,
                        toggledRedirect: toggledRedirect?.1
                    ),
                    interaction: interaction,
                    selection: effectiveSelection,
                    mouseButtonTransition: mouseButtonTransition
                )
            }
            os_log(
                "Return noop transformer because this event is sent by %{public}s",
                log: Self.log,
                type: .info,
                sourcePid?.bundleIdentifier ?? "(unknown)"
            )
            return .init(transformer: [], context: .init(device: nil))
        }
        if let sourceBundleIdentifier = sourcePid?.bundleIdentifier,
           Self.shouldBypassSourceApplication(sourceBundleIdentifier) {
            if let (_, interaction) = activeInteraction,
               interactionOwnsContinuation(cgEvent, interaction: interaction) {
                return drainingResolution(
                    transformer: pinnedButtonTransformer(
                        for: interaction,
                        toggledRedirect: toggledRedirect?.1
                    ),
                    interaction: interaction,
                    selection: effectiveSelection,
                    mouseButtonTransition: mouseButtonTransition
                )
            }
            os_log(
                "Return noop transformer because the source application %{public}s is in the bypass set",
                log: Self.log,
                type: .info,
                sourceBundleIdentifier
            )
            return .init(transformer: [], context: .init(device: nil))
        }

        let route = getRoute(
            withDevice: effectiveSelection.device,
            withDeviceID: effectiveSelection.deviceID,
            withProcess: effectiveSelection.process,
            withDisplay: effectiveSelection.display,
            updateActiveRoute: true
        )
        if let (_, interaction) = activeInteraction {
            if isMouseButtonInteractionEvent(cgEvent) {
                // Keep one physical button stream on one preprocessing route.
                // The latest route is already active for unrelated input, but
                // changing button-swap policy between a down and its up would
                // give the stateful owner (and the target app) different logical
                // button identities. Newly pressed, unclaimed buttons are pinned
                // here as well so their pass-through down/up pair stays balanced.
                return drainingResolution(
                    transformer: pinnedButtonTransformer(
                        for: interaction,
                        toggledRedirect: toggledRedirect?.1
                    ),
                    interaction: interaction,
                    selection: effectiveSelection,
                    mouseButtonTransition: mouseButtonTransition
                )
            }
            let activeRedirect = toggledRedirect?.1
                ?? activePointerRedirectsToScrollTrigger(in: interaction.route.transformer)
            if !hasActiveInteraction(in: interaction.transformer) {
                // Only manager-owned pass-through buttons remain. Keep their
                // mouse stream pinned, but do not let the now-idle old mapping
                // recognizer claim unrelated input from the latest Scheme.
                var resolved = transformerWithoutInteractionTrackers(in: route)
                if let activeRedirect {
                    resolved = transformer(
                        in: resolved,
                        withToggledPointerRedirect: activeRedirect
                    )
                }
                return drainingResolution(
                    transformer: resolved,
                    interaction: interaction,
                    selection: effectiveSelection
                )
            }
            var resolved = transformer(
                in: route,
                replacingInteractionTrackersWith: interaction.transformer
            )
            if let activeRedirect,
               !sameTransformer(activeRedirect, interaction.transformer) {
                resolved = transformer(
                    in: resolved,
                    withToggledPointerRedirect: activeRedirect
                )
            }
            return drainingResolution(
                transformer: resolved,
                interaction: interaction,
                selection: effectiveSelection
            )
        }
        let resolvedTransformer: EventTransformer = if let (_, activeToggle) = toggledRedirect {
            transformer(in: route.transformer, withToggledPointerRedirect: activeToggle)
        } else {
            route.transformer
        }
        return resolution(
            for: route,
            transformer: resolvedTransformer,
            selection: selection,
            toggledRedirectKey: toggledRedirect?.0,
            toggledRedirect: toggledRedirect?.1,
            mouseButtonTransition: mouseButtonTransition
        )
    }

    private func resolution(
        for route: TransformerRoute,
        transformer: EventTransformer,
        selection: RouteSelection,
        toggledRedirectKey: InteractionKey? = nil,
        toggledRedirect: PointerRedirectsToScrollTriggerTransformer? = nil,
        mouseButtonTransition: MouseButtonTransition? = nil
    ) -> EventTransformerResolution {
        // Do not strongly retain `transformer` or `toggledRedirect` here: a
        // pending hold-mode press stores the deferred sink, which retains this
        // completion and would otherwise form a retain cycle.
        EventTransformerResolution(
            transformer: transformer,
            context: .init(device: selection.device)
        ) { [weak self, weak route, weak toggledRedirect] in
            guard let route else {
                return
            }
            self?.didProcessRoute(
                on: route,
                selection: selection,
                interactionKey: selection.interactionKey,
                toggledRedirectKey: toggledRedirectKey,
                toggledRedirect: toggledRedirect,
                mouseButtonTransition: mouseButtonTransition
            )
        }
    }

    private func drainingResolution(
        transformer: EventTransformer,
        interaction: ActiveInteraction,
        selection: RouteSelection,
        mouseButtonTransition: MouseButtonTransition? = nil
    ) -> EventTransformerResolution {
        // The continuation may be retained by a transformer until a timer fires.
        // It must not retain that transformer or its route, or a pending event
        // would form a cycle. Look up its current lease, including device adoption.
        let routeID = interaction.route.id
        return EventTransformerResolution(
            transformer: transformer,
            context: .init(device: selection.device)
        ) { [weak self] in
            guard let self,
                  let (key, current) = activeInteraction(
                      for: selection,
                      allowsUnidentifiedOwnerForIdentifiedSelection: true
                  ),
                  current.route.id == routeID else {
                return
            }
            didProcessOwnedInteraction(
                current,
                selection: selection,
                interactionKey: key,
                mouseButtonTransition: mouseButtonTransition
            )
        }
    }

    private func didProcessRoute(
        on route: TransformerRoute,
        selection: RouteSelection,
        interactionKey: InteractionKey,
        toggledRedirectKey: InteractionKey? = nil,
        toggledRedirect: PointerRedirectsToScrollTriggerTransformer? = nil,
        mouseButtonTransition: MouseButtonTransition? = nil
    ) {
        defer { publishPointerMotionRequirements() }
        if let toggledRedirectKey, let toggledRedirect {
            syncToggledPointerRedirect(
                toggledRedirect,
                fromKey: toggledRedirectKey,
                selection: selection
            )
        }
        // A delayed down/up can return here after the initial resolution has
        // already established an owner. Update its lease instead of replacing
        // it and losing the other physical buttons pinned to that route.
        if let (key, interaction) = activeInteraction(for: selection), interaction.route === route {
            didProcessOwnedInteraction(
                interaction,
                selection: selection,
                interactionKey: key,
                mouseButtonTransition: mouseButtonTransition
            )
            return
        }
        let activeTransformer: EventTransformer? = if let toggledRedirect, toggledRedirect.hasActiveInteraction {
            toggledRedirect
        } else {
            firstActiveInteractionTransformer(in: route.transformer)
        }
        guard let transformer = activeTransformer else {
            return
        }
        if let redirectTrigger = transformer as? PointerRedirectsToScrollTriggerTransformer {
            removeToggledPointerRedirect(matching: redirectTrigger)
        }
        var pinnedMouseButtons = Set<CGMouseButton>()
        if case let .pressed(button) = mouseButtonTransition {
            pinnedMouseButtons.insert(button)
        }
        activeInteractions[interactionKey] = .init(
            route: route,
            transformer: transformer,
            selection: selection,
            pinnedMouseButtons: pinnedMouseButtons
        )
    }

    private func didProcessOwnedInteraction(
        _ interaction: ActiveInteraction,
        selection: RouteSelection,
        interactionKey: InteractionKey,
        mouseButtonTransition: MouseButtonTransition? = nil
    ) {
        defer { publishPointerMotionRequirements() }
        guard let current = activeInteractions[interactionKey],
              sameTransformer(current.transformer, interaction.transformer) else {
            return
        }

        var updated = current
        switch mouseButtonTransition {
        case let .pressed(button):
            updated.pinnedMouseButtons.insert(button)
        case let .released(button):
            updated.pinnedMouseButtons.remove(button)
        case nil:
            break
        }

        updated.selection = selection
        let updatedKey = selection.interactionKey

        if let redirectTrigger = interaction.transformer as? PointerRedirectsToScrollTriggerTransformer {
            if redirectTrigger.isToggledActive {
                removeToggledPointerRedirect(matching: redirectTrigger)
                toggledPointerRedirects[updatedKey] = redirectTrigger
            } else if !redirectTrigger.hasActiveInteraction {
                removeToggledPointerRedirect(matching: redirectTrigger)
            }
        } else if let (toggledKey, activeToggle) = toggledPointerRedirect(
            for: selection,
            allowsUnidentifiedOwnerForIdentifiedSelection: true
        ) {
            // Keep an injected scroll trigger routed alongside an active mapping
            // interaction until the trigger button releases.
            syncToggledPointerRedirect(
                activeToggle,
                fromKey: toggledKey,
                selection: selection,
                preserveWhileHeld: true
            )
        } else if let routeRedirect = pointerRedirectsToScrollTrigger(in: interaction.route.transformer),
                  routeRedirect.isToggledActive {
            removeToggledPointerRedirect(matching: routeRedirect)
            toggledPointerRedirects[updatedKey] = routeRedirect
        }

        guard hasActiveInteraction(in: interaction.transformer) || !updated.pinnedMouseButtons.isEmpty else {
            activeInteractions[interactionKey] = nil
            deactivateRetiredRouteIfIdle(interaction.route)
            return
        }

        if interactionKey == .unidentified,
           updatedKey != .unidentified,
           activeInteractions[updatedKey] == nil {
            activeInteractions[interactionKey] = nil
            activeInteractions[updatedKey] = updated
        } else {
            activeInteractions[interactionKey] = updated
        }
    }

    private func toggledPointerRedirect(
        for selection: RouteSelection,
        allowsUnidentifiedOwnerForIdentifiedSelection: Bool = false
    ) -> (InteractionKey, PointerRedirectsToScrollTriggerTransformer)? {
        let interactionKey = selection.interactionKey
        if let transformer = toggledPointerRedirects[interactionKey] {
            return (interactionKey, transformer)
        }

        if allowsUnidentifiedOwnerForIdentifiedSelection,
           interactionKey != .unidentified,
           let transformer = toggledPointerRedirects[.unidentified] {
            return (.unidentified, transformer)
        }

        guard interactionKey == .unidentified,
              toggledPointerRedirects.count == 1,
              let entry = toggledPointerRedirects.first else {
            return nil
        }
        return entry
    }

    private func syncToggledPointerRedirect(
        _ redirectTrigger: PointerRedirectsToScrollTriggerTransformer,
        fromKey key: InteractionKey,
        selection: RouteSelection,
        preserveWhileHeld: Bool = false
    ) {
        guard let current = toggledPointerRedirects[key], current === redirectTrigger else {
            return
        }

        guard redirectTrigger.isToggledActive || (preserveWhileHeld && redirectTrigger.hasActiveInteraction) else {
            toggledPointerRedirects[key] = nil
            return
        }

        let updatedKey = selection.interactionKey
        if key == .unidentified,
           updatedKey != .unidentified,
           toggledPointerRedirects[updatedKey] == nil {
            toggledPointerRedirects[key] = nil
            toggledPointerRedirects[updatedKey] = redirectTrigger
        }
    }

    private func removeToggledPointerRedirect(matching redirectTrigger: PointerRedirectsToScrollTriggerTransformer) {
        for (key, candidate) in toggledPointerRedirects where candidate === redirectTrigger {
            toggledPointerRedirects[key] = nil
        }
    }

    private func pointerRedirectsToScrollTrigger(
        in transformer: EventTransformer
    ) -> PointerRedirectsToScrollTriggerTransformer? {
        if let redirectTrigger = transformer as? PointerRedirectsToScrollTriggerTransformer {
            return redirectTrigger
        }
        if let transformers = transformer as? [EventTransformer] {
            for child in transformers {
                if let found = pointerRedirectsToScrollTrigger(in: child) {
                    return found
                }
            }
        }
        return nil
    }

    private func activePointerRedirectsToScrollTrigger(
        in transformer: EventTransformer
    ) -> PointerRedirectsToScrollTriggerTransformer? {
        guard let redirectTrigger = pointerRedirectsToScrollTrigger(in: transformer),
              redirectTrigger.isToggledActive || redirectTrigger.hasActiveInteraction else {
            return nil
        }
        return redirectTrigger
    }

    private func retirePointerRedirectsToScrollTriggers(in transformer: EventTransformer) {
        if let redirectTrigger = transformer as? PointerRedirectsToScrollTriggerTransformer {
            redirectTrigger.retireForConfigurationChange()
            return
        }
        if let transformers = transformer as? [EventTransformer] {
            for child in transformers {
                retirePointerRedirectsToScrollTriggers(in: child)
            }
        }
    }

    private func pinnedButtonTransformer(
        for interaction: ActiveInteraction,
        toggledRedirect: PointerRedirectsToScrollTriggerTransformer? = nil
    ) -> EventTransformer {
        if let redirectTrigger = interaction.transformer as? PointerRedirectsToScrollTriggerTransformer {
            return transformer(in: interaction.route.transformer, withToggledPointerRedirect: redirectTrigger)
        }
        if let toggledRedirect {
            return transformer(in: interaction.route.transformer, withToggledPointerRedirect: toggledRedirect)
        }
        return interaction.route.transformer
    }

    private func transformer(
        in base: EventTransformer,
        withToggledPointerRedirect toggledRedirect: PointerRedirectsToScrollTriggerTransformer
    ) -> EventTransformer {
        guard let transformers = base as? [EventTransformer] else {
            if sameTransformer(base, toggledRedirect) {
                return base
            }
            return [toggledRedirect, base]
        }

        if transformers.contains(where: { sameTransformer($0, toggledRedirect) }) {
            return base
        }

        var result = [EventTransformer]()
        var inserted = false
        for transformer in transformers {
            if transformer is PointerRedirectsToScrollTriggerTransformer {
                if !inserted {
                    result.append(toggledRedirect)
                    inserted = true
                }
                continue
            }
            result.append(transformer)
        }

        if !inserted {
            let insertionIndex = result.firstIndex {
                $0 is ButtonMappingTransformer
                    || $0 is ButtonMappingScrollRecordingTransformer
            } ?? result.endIndex
            result.insert(toggledRedirect, at: insertionIndex)
        }
        return result
    }

    private func activeInteraction(
        for selection: RouteSelection,
        allowsUnidentifiedOwnerForIdentifiedSelection: Bool = false
    ) -> (InteractionKey, ActiveInteraction)? {
        let interactionKey = selection.interactionKey
        if let interaction = activeInteractions[interactionKey] {
            return (interactionKey, interaction)
        }

        // Device metadata can be absent on a release or appear only after the
        // press. Prefer the unidentified lease in the latter case. In the
        // former, fall back only when exactly one device owns an interaction,
        // avoiding cross-routing when two mice are active simultaneously.
        if allowsUnidentifiedOwnerForIdentifiedSelection,
           interactionKey != .unidentified,
           let interaction = activeInteractions[.unidentified] {
            return (.unidentified, interaction)
        }

        guard interactionKey == .unidentified,
              activeInteractions.count == 1,
              let entry = activeInteractions.first else {
            return nil
        }
        return entry
    }

    private func isMouseButtonInteractionEvent(_ event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown,
             .leftMouseUp, .rightMouseUp, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private func isInteractionContinuation(_ event: CGEvent) -> Bool {
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    private func interactionOwnsContinuation(
        _ event: CGEvent,
        interaction: ActiveInteraction
    ) -> Bool {
        guard isInteractionContinuation(event),
              let button = MouseEventView(event).mouseButton else {
            return false
        }
        return interaction.pinnedMouseButtons.contains(button)
    }

    private func mouseButtonTransition(for event: CGEvent) -> MouseButtonTransition? {
        guard let button = MouseEventView(event).mouseButton else {
            return nil
        }

        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .pressed(button)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return .released(button)
        default:
            return nil
        }
    }

    private func firstActiveInteractionTransformer(in transformer: EventTransformer) -> EventTransformer? {
        if let tracker = transformer as? EventTransformerInteractionTracking, tracker.hasActiveInteraction {
            return transformer
        }
        if let transformers = transformer as? [EventTransformer] {
            for transformer in transformers {
                if let active = firstActiveInteractionTransformer(in: transformer) {
                    return active
                }
            }
        }
        return nil
    }

    private func activeInteractionTransformers(in transformer: EventTransformer) -> [EventTransformer] {
        if let tracker = transformer as? EventTransformerInteractionTracking,
           tracker.hasActiveInteraction {
            return [transformer]
        }

        return (transformer as? [EventTransformer])?.flatMap {
            activeInteractionTransformers(in: $0)
        } ?? []
    }

    private func sameTransformer(_ lhs: EventTransformer, _ rhs: EventTransformer) -> Bool {
        (lhs as AnyObject) === (rhs as AnyObject)
    }

    private func transformer(
        in route: TransformerRoute,
        replacingInteractionTrackersWith owner: EventTransformer
    ) -> EventTransformer {
        guard let transformers = route.transformer as? [EventTransformer] else {
            return owner
        }

        if transformers.contains(where: { sameTransformer($0, owner) }) {
            return route.transformer
        }

        var result = [EventTransformer]()
        var insertedOwner = false
        for transformer in transformers {
            if transformer is EventTransformerInteractionTracking {
                if !insertedOwner {
                    result.append(owner)
                    insertedOwner = true
                }
                continue
            }
            result.append(transformer)
        }

        if !insertedOwner {
            let insertionIndex = result.firstIndex { $0 is ButtonMappingScrollRecordingTransformer }
                ?? result.endIndex
            result.insert(owner, at: insertionIndex)
        }
        return result
    }

    private func hasActiveInteraction(in transformer: EventTransformer) -> Bool {
        if let tracker = transformer as? EventTransformerInteractionTracking,
           tracker.hasActiveInteraction {
            return true
        }

        return (transformer as? [EventTransformer])?.contains {
            hasActiveInteraction(in: $0)
        } == true
    }

    func get(withDevice device: Device?, withPid pid: pid_t?, withDisplay display: String?) -> EventTransformer {
        get(withDevice: device, withProcess: pid?.processIdentity, withDisplay: display)
    }

    func get(
        withDevice device: Device?,
        withProcess process: ProcessIdentity?,
        withDisplay display: String?
    ) -> EventTransformer {
        if EventThread.shared.isCurrent {
            return getOnCurrentThread(withDevice: device, withProcess: process, withDisplay: display)
        }

        if let transformer = EventThread.shared.performAndWait({
            self.getOnCurrentThread(withDevice: device, withProcess: process, withDisplay: display)
        }) {
            return transformer
        }

        return getOnCurrentThread(withDevice: device, withProcess: process, withDisplay: display)
    }

    private func getOnCurrentThread(
        withDevice device: Device?,
        withProcess process: ProcessIdentity?,
        withDisplay display: String?
    ) -> EventTransformer {
        getRoute(
            withDevice: device,
            withProcess: process,
            withDisplay: display,
            updateActiveRoute: false
        ).transformer
    }

    func handleLogitechControlEvent(_ context: LogitechEventContext) -> LogitechControlEventHandlingResult {
        if EventThread.shared.isCurrent {
            return handleLogitechControlEventOnCurrentThread(context)
        }

        if let result = EventThread.shared.performAndWait({
            self.handleLogitechControlEventOnCurrentThread(context)
        }) {
            return result
        }

        return handleLogitechControlEventOnCurrentThread(context)
    }

    /// Abandons a diverted Logitech control stream that cannot deliver its
    /// physical release, such as when a receiver reconnect forces its monitor
    /// to restart. Cancellation must not resolve a pending short press.
    @discardableResult
    func cancelLogitechControlInteraction(_ context: LogitechEventContext) -> Bool {
        if EventThread.shared.isCurrent {
            return cancelLogitechControlInteractionOnCurrentThread(context)
        }

        if let canceled = EventThread.shared.performAndWait({
            self.cancelLogitechControlInteractionOnCurrentThread(context)
        }) {
            return canceled
        }

        return cancelLogitechControlInteractionOnCurrentThread(context)
    }

    private func cancelLogitechControlInteractionOnCurrentThread(_ context: LogitechEventContext) -> Bool {
        let pid = usesProcessConditions ? context.pid : nil
        let selection = RouteSelection(
            device: context.device,
            process: pid?.processIdentity,
            display: context.display
        )
        var canceled = sharedAutoScrollTransformer?.cancelLogitechControlInteraction(context) == true

        guard let (interactionKey, interaction) = activeInteraction(
                  for: selection,
                  allowsUnidentifiedOwnerForIdentifiedSelection: true
              ),
              let canceler = interaction.transformer as? LogitechControlInteractionCanceling else {
            return canceled
        }

        if canceler.cancelLogitechControlInteraction(context) {
            canceled = true
            didProcessOwnedInteraction(
                interaction,
                selection: selection.mergingDevice(from: interaction.selection),
                interactionKey: interactionKey
            )
        }
        return canceled
    }

    private func handleLogitechControlEventOnCurrentThread(
        _ context: LogitechEventContext
    ) -> LogitechControlEventHandlingResult {
        let pid = usesProcessConditions ? context.pid : nil
        let selection = RouteSelection(
            device: context.device,
            process: pid?.processIdentity,
            display: context.display
        )
        let interaction = activeInteraction(
            for: selection,
            allowsUnidentifiedOwnerForIdentifiedSelection: true
        )
        let effectiveSelection = selection.mergingDevice(from: interaction?.1.selection)
        if let (interactionKey, activeInteraction) = interaction {
            if !context.isPressed {
                let ownerResult = (activeInteraction.transformer as? LogitechControlEventHandling)?
                    .handleLogitechControlEvent(context) ?? .notHandled
                didProcessOwnedInteraction(
                    activeInteraction,
                    selection: effectiveSelection,
                    interactionKey: interactionKey
                )
                if ownerResult != .notHandled {
                    return ownerResult
                }

                // The release belonged to another high-priority feature (most
                // notably Auto Scroll) while this device also had a mapping
                // interaction in flight. Do not offer an unmatched release to
                // a fresh stateful recognizer.
                let route = getRoute(
                    withDevice: effectiveSelection.device,
                    withProcess: effectiveSelection.process,
                    withDisplay: effectiveSelection.display,
                    updateActiveRoute: true
                )
                return (transformerWithoutInteractionTrackers(in: route) as? LogitechControlEventHandling)?
                    .handleLogitechControlEvent(context) ?? .notHandled
            }

            let route = getRoute(
                withDevice: effectiveSelection.device,
                withProcess: effectiveSelection.process,
                withDisplay: effectiveSelection.display,
                updateActiveRoute: true
            )
            let result = (transformer(
                in: route,
                replacingInteractionTrackersWith: activeInteraction.transformer
            ) as? LogitechControlEventHandling)?.handleLogitechControlEvent(context) ?? .notHandled
            didProcessOwnedInteraction(
                activeInteraction,
                selection: effectiveSelection,
                interactionKey: interactionKey
            )
            return result
        }

        let route = getRoute(
            withDevice: effectiveSelection.device,
            withDeviceID: effectiveSelection.deviceID,
            withProcess: effectiveSelection.process,
            withDisplay: effectiveSelection.display,
            updateActiveRoute: true
        )
        let result = (route.transformer as? LogitechControlEventHandling)?
            .handleLogitechControlEvent(context) ?? .notHandled
        didProcessRoute(
            on: route,
            selection: effectiveSelection,
            interactionKey: effectiveSelection.interactionKey
        )
        return result
    }

    private func transformerWithoutInteractionTrackers(in route: TransformerRoute) -> EventTransformer {
        guard let transformers = route.transformer as? [EventTransformer] else {
            return route.transformer is EventTransformerInteractionTracking ? [] : route.transformer
        }
        return transformers.filter { !($0 is EventTransformerInteractionTracking) }
    }

    private func getRoute(
        withDevice device: Device?,
        withDeviceID deviceID: Int32? = nil,
        withProcess process: ProcessIdentity?,
        withDisplay display: String?,
        updateActiveRoute: Bool
    ) -> TransformerRoute {
        let previousRoute = activeRoute
        if updateActiveRoute {
            activeRoute = nil
        }
        defer {
            if updateActiveRoute, previousRoute?.id != activeRoute?.id {
                transition(from: previousRoute, to: activeRoute)
            }
        }

        let cacheKey = CacheKey(
            deviceID: deviceID ?? device?.id,
            deviceMatcher: device.map { DeviceMatcher(activeOf: $0) },
            process: process,
            screen: display
        )
        if let route = eventTransformerCache.value(forKey: cacheKey),
           hasCurrentAutoScroll(route) || isRouteOwned(route) || hasActiveInteraction(in: route.transformer) {
            if updateActiveRoute {
                activeRoute = route
            }
            return route
        }

        let scheme = configuration.matchScheme(
            withDevice: device,
            withProcess: process,
            withDisplay: display
        )

        // TODO: Patch EventTransformer instead of rebuilding it

        os_log(
            "Initialize EventTransformer with scheme: %{public}@ (device=%{public}@, pid=%{public}@, screen=%{public}@)",
            log: Self.log,
            type: .info,
            String(describing: scheme),
            String(describing: device),
            String(describing: process?.pid),
            String(describing: display)
        )

        let scrollKey = device.map { InteractionKey.device($0.id) } ?? .unidentified
        let scrollGesture = scrollGestures[scrollKey] ?? ScrollGestureOwnership()
        scrollGestures[scrollKey] = scrollGesture
        var eventTransformer: [EventTransformer] = [ScrollGestureTransformer(ownership: scrollGesture)]

        if let reverse = scheme.scrolling.$reverse {
            let vertical = reverse.vertical ?? false
            let horizontal = reverse.horizontal ?? false

            if vertical || horizontal {
                eventTransformer.append(ReverseScrollingTransformer(vertically: vertical, horizontally: horizontal))
            }
        }

        let smoothed = Scheme.Scrolling.Bidirectional(
            vertical: scheme.scrolling.smoothed.vertical?.isEnabled == true ? scheme.scrolling.smoothed.vertical : nil,
            horizontal: scheme.scrolling.smoothed.horizontal?.isEnabled == true ? scheme.scrolling.smoothed
                .horizontal : nil
        )
        let hasSmoothedScrolling = smoothed.vertical != nil || smoothed.horizontal != nil
        let buttonMappings = (scheme.buttons.mappings ?? []).map { mapping in
            var mapping = mapping
            mapping.normalizeAsStructured()
            return mapping
        }
        let gestureTransformer: GestureButtonTransformer? = if let gesture = scheme.buttons.$gesture,
                                                               gesture.enabled ?? false,
                                                               let trigger = gesture.trigger,
                                                               trigger.button != nil {
            GestureButtonTransformer(
                trigger: trigger,
                threshold: Double(gesture.threshold ?? 50),
                deadZone: Double(gesture.deadZone ?? 40),
                cooldownMs: gesture.cooldownMs ?? 500,
                actions: gesture.actions
            )
        } else {
            nil
        }
        let autoScrollConfiguration = AutoScrollConfiguration(
            scheme.buttons.$autoScroll,
            longPress: scheme.buttons.longPress
        )
        let autoScrollTransformer = autoScrollTransformer(for: autoScrollConfiguration)

        if scheme.buttons.switchPrimaryButtonAndSecondaryButtons == true {
            eventTransformer.append(SwitchPrimaryAndSecondaryButtonsTransformer())
        }

        // Auto Scroll owns its configured trigger before every other button
        // recognizer, regardless of which other button features are enabled.
        if let autoScrollTransformer {
            eventTransformer.append(autoScrollTransformer)
        }

        // A redirects-to-scroll trigger is consumed before button mappings
        // so the same button does not also click or run a mapping. In hold
        // mode, a quick click is replayed through the mappings instead.
        if scheme.pointer.redirectsToScroll == true,
           let trigger = scheme.pointer.redirectsToScrollTrigger,
           let transformer = PointerRedirectsToScrollTriggerTransformer(
               trigger: trigger,
               mode: scheme.pointer.redirectsToScrollTriggerMode ?? .hold,
               warpPointer: warpPointer,
               eventSink: { [postEvent] in postEvent($0, .cgSessionEventTap) },
               redirect: redirectPointerToScroll
           ) {
            eventTransformer.append(transformer)
        }

        // Action mapping reads physical movement before page-scroll normalization.
        // Otherwise smoothing/distance settings change shortcut trigger frequency.
        if !buttonMappings.isEmpty {
            let scrollRecognizer = ScrollActionRecognizer(
                throttle: scrollThrottle(for: device), gesture: scrollGesture
            )
            eventTransformer.append(ButtonMappingTransformer(
                mappings: buttonMappings,
                universalBackForward: scheme.buttons.universalBackForward,
                policy: .configured(by: scheme.buttons.swipe, longPress: scheme.buttons.longPress),
                scrollRecognizer: scrollRecognizer,
                gestureTransformer: gestureTransformer,
                warpPointer: warpPointer,
                eventSink: { [postEvent] in postEvent($0, .cgSessionEventTap) },
                syntheticClickEventSink: { [postEvent] in postEvent($0, .cghidEventTap) }
            ))
        }

        if device != nil {
            let highResolutionWheelNormalizer = LogitechHighResolutionWheelNormalizer(
                verticalMode: highResolutionWheelNormalizerMode(
                    distance: scheme.scrolling.distance.vertical,
                    smoothed: smoothed.vertical
                ),
                horizontalMode: highResolutionWheelNormalizerMode(
                    distance: scheme.scrolling.distance.horizontal,
                    smoothed: smoothed.horizontal
                )
            )
            if highResolutionWheelNormalizer.normalizesAnyAxis {
                eventTransformer.append(highResolutionWheelNormalizer)
            }
        }

        // Record the normalized/reversed physical wheel before configured
        // modifier actions or smoothing can consume or reshape it.
        eventTransformer.append(ButtonMappingScrollRecordingTransformer())

        if hasSmoothedScrolling {
            let smoothing = SmoothedScrollingTransformer(
                smoothed: smoothed
            ) { [postEvent] in postEvent($0, .cgSessionEventTap) }
            if let modifiers = scheme.scrolling.$modifiers {
                // Zoom counts high-resolution detents itself only when the vertical
                // wheel was left unnormalized; normalized events are already per detent.
                let readsHighResolutionUnits = highResolutionWheelNormalizerMode(
                    distance: scheme.scrolling.distance.vertical,
                    smoothed: smoothed.vertical
                ) == .passthrough
                eventTransformer.append(ModifierActionsTransformer(
                    modifiers: modifiers,
                    smoothing: smoothing,
                    scrollGesture: scrollGesture
                ) { readsHighResolutionUnits ? $0.device?.highResolutionWheelNormalizationMultiplier : nil })
            } else {
                eventTransformer.append(smoothing)
            }
        }

        if let distance = scheme.scrolling.distance.horizontal {
            if smoothed.horizontal == nil {
                eventTransformer.append(LinearScrollingHorizontalTransformer(
                    distance: distance
                ))
            }
        }

        if let distance = scheme.scrolling.distance.vertical {
            if smoothed.vertical == nil {
                eventTransformer.append(LinearScrollingVerticalTransformer(
                    distance: distance
                ))
            }
        }

        let acceleration = Scheme.Scrolling.Bidirectional<Decimal>(
            vertical: smoothed.vertical == nil ? scheme.scrolling.acceleration.vertical : nil,
            horizontal: smoothed.horizontal == nil ? scheme.scrolling.acceleration.horizontal : nil
        )
        let speed = Scheme.Scrolling.Bidirectional<Decimal>(
            vertical: smoothed.vertical == nil ? scheme.scrolling.speed.vertical : nil,
            horizontal: smoothed.horizontal == nil ? scheme.scrolling.speed.horizontal : nil
        )

        if acceleration.vertical ?? 1 != 1 || acceleration.horizontal ?? 1 != 1 ||
            speed.vertical ?? 0 != 0 || speed.horizontal ?? 0 != 0 {
            eventTransformer
                .append(ScrollingAccelerationSpeedAdjustmentTransformer(
                    acceleration: acceleration,
                    speed: speed
                ))
        }

        if let timeout = scheme.buttons.clickDebouncing.timeout, timeout > 0 {
            let mode = scheme.buttons.clickDebouncing.mode ?? .legacy
            let resetTimerOnMouseUp = scheme.buttons.clickDebouncing.resetTimerOnMouseUp ?? false
            let buttons = mode == .libinput
                ? Scheme.Buttons.ClickDebouncing.standardButtons
                : scheme.buttons.clickDebouncing.buttons ?? []

            for button in buttons {
                switch mode {
                case .legacy:
                    eventTransformer.append(ClickDebouncingTransformer(
                        for: button,
                        timeout: TimeInterval(timeout) / 1000,
                        resetTimerOnMouseUp: resetTimerOnMouseUp
                    ))
                case .libinput:
                    eventTransformer.append(LibinputClickDebouncingTransformer(
                        for: button
                    ) { [postEvent] in postEvent($0, .cgSessionEventTap) })
                }
            }
        }

        if let modifiers = scheme.scrolling.$modifiers,
           !hasSmoothedScrolling {
            // Earlier stages already turn high-resolution wheel input into
            // one event per detent, or into pixel events for pixel distances.
            eventTransformer.append(ModifierActionsTransformer(
                modifiers: modifiers,
                scrollGesture: scrollGesture
            ))
        }

        if buttonMappings.isEmpty, let gestureTransformer {
            eventTransformer.append(gestureTransformer)
        }

        if let universalBackForward = scheme.buttons.universalBackForward,
           universalBackForward != .none {
            eventTransformer.append(UniversalBackForwardTransformer(universalBackForward: universalBackForward))
        }

        if let redirectsToScroll = scheme.pointer.redirectsToScroll, redirectsToScroll,
           scheme.pointer.redirectsToScrollTrigger == nil {
            eventTransformer.append(PointerRedirectsToScrollTransformer(redirect: redirectPointerToScroll))
        }

        let route = TransformerRoute(
            transformer: eventTransformer,
            autoScroll: autoScrollTransformer,
            autoScrollConfiguration: autoScrollConfiguration
        )
        // Recognition can finish on a timer without another physical event.
        // Release its motion demand then as well, without retaining the route.
        for case let mapping as ButtonMappingTransformer in eventTransformer {
            mapping.onInteractionStateChanged = { [weak self, weak route] in
                guard let self, let route else {
                    return
                }
                let selection = RouteSelection(device: device, process: process, display: display)
                didProcessRoute(on: route, selection: selection, interactionKey: selection.interactionKey)
            }
        }
        eventTransformerCache.setValue(route, forKey: cacheKey)
        if updateActiveRoute {
            activeRoute = route
        }

        return route
    }

    private var redirectPointerToScroll: (CGEvent) -> Void {
        { [warpPointer, postEvent] event in
            PointerRedirectsToScrollTransformer.redirectToScroll(
                event,
                warpPointer: warpPointer
            ) { postEvent($0, .cghidEventTap) }
        }
    }

    private func highResolutionWheelNormalizerMode(
        distance: Scheme.Scrolling.Distance?,
        smoothed: Scheme.Scrolling.Smoothed?
    ) -> LogitechHighResolutionWheelNormalizer.AxisMode {
        if smoothed != nil {
            return .passthrough
        }

        switch distance {
        case .some(.line), .some(.pixel):
            return .passthrough
        case .some(.auto), nil:
            return .lowResolution
        }
    }

    /// A cached route can hold an Auto Scroll transformer that is no longer the
    /// shared one: another route with a different configuration replaced it, or
    /// the route was built during a session that has since ended. Events routed
    /// there would miss the active session or use stale settings.
    private func hasCurrentAutoScroll(_ route: TransformerRoute) -> Bool {
        if let sharedAutoScrollTransformer, sharedAutoScrollTransformer.isAutoscrollActive {
            return route.autoScroll === sharedAutoScrollTransformer
        }

        guard let configuration = route.autoScrollConfiguration else {
            return route.autoScroll == nil
        }

        guard let autoScroll = route.autoScroll, autoScroll === sharedAutoScrollTransformer else {
            return false
        }

        return matches(autoScroll, configuration)
    }

    private func matches(_ transformer: AutoScrollTransformer, _ configuration: AutoScrollConfiguration) -> Bool {
        transformer.matchesConfiguration(
            trigger: configuration.trigger,
            modes: configuration.modes,
            toggleActivation: configuration.toggleActivation,
            reverse: configuration.reverse,
            longPressDuration: configuration.longPressDuration
        )
    }

    private func autoScrollTransformer(for configuration: AutoScrollConfiguration?) -> AutoScrollTransformer? {
        if let sharedAutoScrollTransformer, sharedAutoScrollTransformer.isAutoscrollActive {
            return sharedAutoScrollTransformer
        }

        guard let configuration else {
            sharedAutoScrollTransformer?.deactivate()
            sharedAutoScrollTransformer = nil
            return nil
        }

        if let sharedAutoScrollTransformer, matches(sharedAutoScrollTransformer, configuration) {
            return sharedAutoScrollTransformer
        }

        sharedAutoScrollTransformer?.deactivate()
        sharedAutoScrollTransformer = nil
        let transformer = AutoScrollTransformer(
            trigger: configuration.trigger,
            modes: configuration.modes,
            toggleActivation: configuration.toggleActivation,
            reverse: configuration.reverse,
            longPressDuration: configuration.longPressDuration,
            scrollTargetResolver: AutoScrollScrollTarget.resolve
        ) { [postEvent] in postEvent($0, .cgSessionEventTap) }
        transformer.onPointerMotionRequirementChanged = { [weak self] in
            self?.publishPointerMotionRequirements()
        }
        sharedAutoScrollTransformer = transformer
        return transformer
    }

    private func transition(from previous: TransformerRoute?, to current: TransformerRoute?) {
        let preservedAutoScrollTransformer = sharedAutoScrollTransformer?.isAutoscrollActive == true
            ? sharedAutoScrollTransformer
            : nil

        if let previous {
            if isRouteOwned(previous) || hasActiveInteraction(in: previous.transformer) {
                retiredRoutes[previous.id] = previous
                deactivate(
                    previous.transformer,
                    excluding: preservedAutoScrollTransformer,
                    interactionTransformers: preservedInteractionTransformers(in: previous)
                )
            } else {
                deactivate(
                    previous.transformer,
                    excluding: preservedAutoScrollTransformer,
                    interactionTransformers: Array(toggledPointerRedirects.values)
                )
            }
        }

        if let current {
            retiredRoutes[current.id] = nil
        }
        reactivate(current?.transformer, excluding: preservedAutoScrollTransformer)
    }

    private func isRouteOwned(_ route: TransformerRoute) -> Bool {
        activeInteractions.values.contains { $0.route.id == route.id }
    }

    private func preservedInteractionTransformers(in route: TransformerRoute) -> [EventTransformer] {
        let owned = activeInteractions.values
            .filter { $0.route.id == route.id }
            .map(\.transformer)
        return owned + activeInteractionTransformers(in: route.transformer) + Array(toggledPointerRedirects.values)
    }

    private func deactivateRetiredRouteIfIdle(_ route: TransformerRoute) {
        guard retiredRoutes[route.id] != nil,
              !isRouteOwned(route),
              !hasActiveInteraction(in: route.transformer) else {
            return
        }

        retiredRoutes[route.id] = nil
        let preservedAutoScrollTransformer = sharedAutoScrollTransformer?.isAutoscrollActive == true
            ? sharedAutoScrollTransformer
            : nil
        deactivate(
            route.transformer,
            excluding: preservedAutoScrollTransformer,
            interactionTransformers: Array(toggledPointerRedirects.values)
        )
    }

    private func invalidateConfigurationState() {
        resetScrollState()
        for (key, redirectTrigger) in toggledPointerRedirects {
            redirectTrigger.retireForConfigurationChange()
            if !redirectTrigger.hasActiveInteraction {
                toggledPointerRedirects[key] = nil
            }
        }
        for (key, interaction) in activeInteractions {
            retirePointerRedirectsToScrollTriggers(in: interaction.route.transformer)
            if let redirectTrigger = interaction.transformer as? PointerRedirectsToScrollTriggerTransformer {
                redirectTrigger.retireForConfigurationChange()
                if !redirectTrigger.hasActiveInteraction, interaction.pinnedMouseButtons.isEmpty {
                    activeInteractions[key] = nil
                }
            }
        }
        if let activeRoute {
            retirePointerRedirectsToScrollTriggers(in: activeRoute.transformer)
        }
        for route in retiredRoutes.values {
            retirePointerRedirectsToScrollTriggers(in: route.transformer)
        }
        let oldAutoScroll = sharedAutoScrollTransformer
        let preservedAutoScrollTransformer = oldAutoScroll?.isAutoscrollActive == true
            ? oldAutoScroll
            : nil

        if let activeRoute {
            if isRouteOwned(activeRoute) || hasActiveInteraction(in: activeRoute.transformer) {
                retiredRoutes[activeRoute.id] = activeRoute
                deactivate(
                    activeRoute.transformer,
                    excluding: oldAutoScroll,
                    interactionTransformers: preservedInteractionTransformers(in: activeRoute)
                )
            } else {
                deactivate(activeRoute.transformer, excluding: oldAutoScroll)
            }
        }

        let inactiveRetiredRoutes = retiredRoutes.values.filter {
            !isRouteOwned($0) && !hasActiveInteraction(in: $0.transformer)
        }
        for route in inactiveRetiredRoutes {
            deactivate(route.transformer, excluding: oldAutoScroll)
            retiredRoutes[route.id] = nil
        }

        activeRoute = nil
        eventTransformerCache.removeAllValues()

        if preservedAutoScrollTransformer == nil {
            sharedAutoScrollTransformer = nil
            oldAutoScroll?.deactivate()
        }
    }

    private func scrollThrottle(for device: Device?) -> ScrollActionThrottle {
        let key = device.map { InteractionKey.device($0.id) } ?? .unidentified
        if let throttle = scrollThrottles[key] {
            return throttle
        }
        let throttle = ScrollActionThrottle()
        scrollThrottles[key] = throttle
        return throttle
    }

    private func resetScrollState() {
        for throttle in scrollThrottles.values {
            throttle.reset()
        }
        scrollThrottles.removeAll()
        for gesture in scrollGestures.values {
            gesture.release()
        }
        scrollGestures.removeAll()
    }

    private func forceResetState() {
        resetScrollState()
        let oldAutoScroll = sharedAutoScrollTransformer
        var routesByID = [UUID: TransformerRoute]()
        if let activeRoute {
            routesByID[activeRoute.id] = activeRoute
        }
        for interaction in activeInteractions.values {
            routesByID[interaction.route.id] = interaction.route
        }
        for route in retiredRoutes.values {
            routesByID[route.id] = route
        }
        for route in routesByID.values {
            deactivate(route.transformer, excluding: oldAutoScroll)
        }

        sharedAutoScrollTransformer = nil
        for redirectTrigger in toggledPointerRedirects.values {
            redirectTrigger.deactivate()
        }
        toggledPointerRedirects.removeAll()
        activeInteractions.removeAll()
        activeRoute = nil
        eventTransformerCache.removeAllValues()
        retiredRoutes.removeAll()
        oldAutoScroll?.deactivate()
        publishPointerMotionRequirements()
    }

    private func deactivate(
        _ transformer: EventTransformer?,
        excluding preservedAutoScrollTransformer: AutoScrollTransformer?,
        interactionTransformers: [EventTransformer] = []
    ) {
        guard let transformer else {
            return
        }

        if let transformers = transformer as? [EventTransformer] {
            for transformer in transformers {
                if let preservedAutoScrollTransformer,
                   let autoScrollTransformer = transformer as? AutoScrollTransformer,
                   autoScrollTransformer === preservedAutoScrollTransformer {
                    continue
                }
                if interactionTransformers.contains(where: { sameTransformer($0, transformer) }) {
                    continue
                }

                (transformer as? Deactivatable)?.deactivate()
            }
            return
        }

        if let preservedAutoScrollTransformer,
           let autoScrollTransformer = transformer as? AutoScrollTransformer,
           autoScrollTransformer === preservedAutoScrollTransformer {
            return
        }
        if interactionTransformers.contains(where: { sameTransformer($0, transformer) }) {
            return
        }

        (transformer as? Deactivatable)?.deactivate()
    }

    private func reactivate(
        _ transformer: EventTransformer?,
        excluding preservedAutoScrollTransformer: AutoScrollTransformer?
    ) {
        guard let transformer else {
            return
        }

        if let transformers = transformer as? [EventTransformer] {
            for transformer in transformers {
                if let preservedAutoScrollTransformer,
                   let autoScrollTransformer = transformer as? AutoScrollTransformer,
                   autoScrollTransformer === preservedAutoScrollTransformer {
                    continue
                }

                (transformer as? Deactivatable)?.reactivate()
            }
            return
        }

        if let preservedAutoScrollTransformer,
           let autoScrollTransformer = transformer as? AutoScrollTransformer,
           autoScrollTransformer === preservedAutoScrollTransformer {
            return
        }

        (transformer as? Deactivatable)?.reactivate()
    }
}

final class ButtonMappingScrollRecordingTransformer: EventTransformer {
    var handlesPointerMotion: Bool {
        false
    }

    private let highResolutionWheelMultiplier: (EventTransformerContext) -> Int?
    private let now: () -> UInt64
    private let movement = ScrollMovementAccumulator()
    private var sessionID: UUID?
    private var modifierFlags: CGEventFlags?
    private var multiplier: Int?

    init(
        highResolutionWheelMultiplier: @escaping (EventTransformerContext) -> Int? = {
            $0.device?.highResolutionWheelNormalizationMultiplier
        },
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.highResolutionWheelMultiplier = highResolutionWheelMultiplier
        self.now = now
    }

    func transform(_ event: CGEvent, in context: EventTransformerContext) -> CGEvent? {
        guard SettingsState.shared.recording,
              let recordingSessionID = SettingsState.shared.buttonMappingRecordingSessionID,
              event.type == .scrollWheel,
              !event.isLinearMouseSyntheticEvent,
              let scroll = Self.scrollDirection(of: event) else {
            return event
        }

        let multiplier = highResolutionWheelMultiplier(context)
        if sessionID != recordingSessionID || modifierFlags != event.flags || self.multiplier != multiplier {
            movement.discard()
        }
        sessionID = recordingSessionID
        modifierFlags = event.flags
        self.multiplier = multiplier

        if let multiplier, multiplier > 1, scroll == .up || scroll == .down {
            let view = ScrollWheelEventView(event)
            if let input = ScrollInput.read(from: view, highResolutionMultiplier: multiplier, axis: .vertical),
               input.units == .detents {
                // Match by-lines scrolling: require half a detent before recording,
                // then a full detent between subsequent recognitions.
                guard movement.consume(input, mapping: 0, roundToNearestStep: true, at: now()) > 0 else {
                    return nil
                }
            } else {
                movement.discard()
            }
        } else {
            movement.discard()
        }

        let modifierFlags = event.flags
        DispatchQueue.main.async {
            guard SettingsState.shared.isCurrentButtonMappingRecordingSession(recordingSessionID) else {
                return
            }

            SettingsState.shared.recordedButtonMappingEvent = .init(
                recordingSessionID: recordingSessionID,
                button: nil,
                scroll: scroll,
                modifierFlags: modifierFlags
            )
        }

        return nil
    }

    private static func scrollDirection(of event: CGEvent) -> Scheme.Buttons.Mapping.ScrollDirection? {
        let view = ScrollWheelEventView(event)
        if view.deltaYSignum < 0 {
            return .down
        }
        if view.deltaYSignum > 0 {
            return .up
        }
        if view.deltaXSignum < 0 {
            return .right
        }
        if view.deltaXSignum > 0 {
            return .left
        }
        return nil
    }
}
