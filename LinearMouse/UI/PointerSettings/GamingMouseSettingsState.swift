// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Combine
import Foundation
import HIDPP

/// Only an existing device-wide Hardware DPI setting follows a verified change.
/// Re-resolve its condition at completion so a concurrent edit wins.
struct GamingMouseDPITarget: Equatable {
    struct Superseded: Error {
        let readback: Int
    }

    let matcher: DeviceMatcher
    let dpi: Int

    static func resolve(in schemes: [Scheme], for candidates: [DeviceMatcher]) -> Self? {
        guard let index = index(in: schemes, for: candidates),
              let matcher = schemes[index].if?.first?.device, let dpi = schemes[index].pointer.hardwareDPI
        else {
            return nil
        }
        return Self(matcher: matcher, dpi: dpi)
    }

    private static func index(in schemes: [Scheme], for candidates: [DeviceMatcher]) -> Int? {
        schemes.logitechHardwareSchemeIndices(for: candidates).first { schemes[$0].pointer.hardwareDPI != nil }
    }

    static func confirm(
        _ dpi: Int, in schemes: inout [Scheme], for candidates: [DeviceMatcher], expecting target: Self?
    ) throws {
        guard target == resolve(in: schemes, for: candidates) else {
            throw Superseded(readback: dpi)
        }
        guard let target, target.dpi != dpi, let index = index(in: schemes, for: candidates) else {
            return
        }
        schemes[index].pointer.hardwareDPI = dpi
    }
}

final class GamingMouseSettingsState: ObservableObject, Identifiable {
    private let connection: GamingMouseConnection
    private var context: Scheme.MatchContext
    private weak var device: Device?
    @Published var selectionWarning = false
    @Published private(set) var snapshot: GamingMouse.State?
    @Published private(set) var busy = false
    @Published private(set) var confirmingDPI = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published var draft = GamingMousePreset(dpi: 800, rate: 1000, favorites: [])
    @Published private(set) var presets: GamingMousePresets

    init(device: Device, defaults: UserDefaults = .standard) {
        self.device = device
        context = SchemeState.shared.matchContext(for: device)
        connection = GamingMouseConnection(locationID: device.pointerDevice.locationID)
        presets = GamingMousePresets(defaults: defaults)
    }

    private var receiver: Device? {
        guard let device, !device.isRemoved,
              device.pointerDevice.locationID == connection.locationID else {
            return nil
        }
        return device
    }

    private var connectedDevice: Device? {
        guard let receiver, DeviceMatcher.candidates(of: receiver) == context.devices else {
            return nil
        }
        return receiver
    }

    /// Discovery can add the logical device after the sheet opens. Only a new
    /// hardware read may adopt it; a draft is always bound to its original snapshot.
    static func canRefresh(_ original: [DeviceMatcher], with current: [DeviceMatcher]) -> Bool {
        guard let physical = original.last, physical == current.last,
              physical.vendorID == 0x046D, physical.productID == GamingMouseConnection.receiverID else {
            return false
        }
        return current.count == 1 || (current.count == 2 && current.first?.productID == 0x4074)
    }

    /// Read only the session flag, never the hardware, while this sheet is visible.
    func syncDPIActivity() {
        let running = receiver?.logitechSession.isDPIApplyRunning == true
        if confirmingDPI != running { confirmingDPI = running }
    }

    private var canWrite: Bool {
        !busy && !confirmingDPI && receiver?.logitechSession.isDPIApplyRunning == false
    }

    var canReturnToOnboard: Bool {
        snapshot?.mode == .host && canWrite
    }

    var shortcuts: Scheme.Buttons? {
        guard connectedDevice != nil else {
            return nil
        }
        return ConfigurationState.shared.configuration.matchScheme(in: context).buttons
    }

    var configuredDPI: GamingMouseDPITarget? {
        GamingMouseDPITarget.resolve(in: ConfigurationState.shared.configuration.schemes, for: context.devices)
    }

    var canEditShortcuts: Bool {
        guard let device = connectedDevice, DeviceState.shared.currentDeviceRef?.value === device else {
            return false
        }
        let selection = SchemeState.shared.matchContext(for: device)
        return Self.canEdit(context, with: DeviceState.shared.currentDeviceMatcher, selection: selection)
    }

    static func canEdit(
        _ target: Scheme.MatchContext, with matcher: DeviceMatcher?, selection: Scheme.MatchContext
    ) -> Bool {
        guard let matcher, matcher.vendorID != nil, matcher.productID != nil,
              let first = target.device else {
            return false
        }
        return matcher.condition.isSatisfied(by: first) && target.devices == selection.devices
            && target.app == selection.app && target.display == selection.display
            && target.processName == selection.processName && target.processPath == selection.processPath
    }

    var hasChanges: Bool {
        guard let snapshot else {
            return false
        }
        return snapshot.rate != draft.rate || snapshot.dpi != draft.dpi
    }

    var canApply: Bool {
        guard canWrite, let snapshot, hasChanges, draft.isCompatible(with: snapshot) else {
            return false
        }
        return snapshot.mode == .host || snapshot.profile != nil
    }

    var selectedPreset: GamingMousePreset? {
        presets.items.first { $0.id == draft.id }
    }

    func refresh() {
        submit(.refresh)
    }

    func apply(allowHostMode: Bool) {
        guard let snapshot, canApply else {
            return
        }
        submit(.apply(snapshot, dpi: draft.dpi, rate: draft.rate, allowHostMode: allowHostMode))
    }

    func onboard() {
        guard let snapshot, canReturnToOnboard else {
            return
        }
        submit(.onboard(snapshot))
    }

    func save(_ edited: GamingMousePreset) -> Bool {
        guard presets.save(edited) else {
            return false
        }
        draft = presets.items.first { $0.id == edited.id } ?? edited
        notice = gamingText("Saved on this Mac. The mouse has not been changed.")
        return true
    }

    func reloadPresets() {
        let previousID = draft.id
        draft = presets.reload(keeping: draft)
        notice = draft.id != previousID ? gamingText("This preset changed. Save your draft under a new name.") : nil
    }

    func delete() {
        guard presets.remove(id: draft.id), let snapshot else {
            return
        }
        draft = GamingMousePreset(snapshot: snapshot)
        notice = gamingText("Preset removed from this Mac.")
    }

    func newPreset() {
        draft = GamingMousePreset(dpi: draft.dpi, rate: draft.rate, favorites: draft.favorites)
        notice = nil
    }

    func load(id: UUID) {
        guard let snapshot, let value = presets.items.first(where: { $0.id == id }) else {
            return
        }
        if let problem = value.incompatibility(with: snapshot) {
            notice = problem.reason
            return
        }
        draft = value
        notice = gamingText("Preset loaded. Click Apply to change the mouse.")
    }

    private func submit(_ action: GamingMouseConnection.Action) {
        guard !busy else {
            return
        }
        guard let device = receiver else {
            snapshot = nil
            error = Self.message(for: GamingMouse.Failure.stale)
            return
        }
        let candidates = DeviceMatcher.candidates(of: device)
        guard action.writesHardware ? candidates == context.devices
            : Self.canRefresh(context.devices, with: candidates) else {
            snapshot = nil
            error = Self.message(for: GamingMouse.Failure.stale)
            return
        }
        let configuration = ConfigurationState.shared
        let target = configuredDPI
        busy = true
        error = nil
        notice = nil
        selectionWarning = false
        connection.perform(action, on: device, managedDPI: target != nil, reconcileDPI: { [self] in
            guard let target, configuredDPI == target, connectedDevice === device,
                  !device.logitechSession.isDPIApplyRunning else {
                return
            }
            DeviceManager.shared.updateLogitechDeviceSettings(for: device)
        }) { [self] result in
            busy = false
            do {
                let value = try result.get()
                guard receiver === device, DeviceMatcher.candidates(of: device) == candidates else {
                    throw GamingMouse.Failure.stale
                }
                if action.writesHardware {
                    var schemes = configuration.configuration.schemes
                    try GamingMouseDPITarget.confirm(value.dpi, in: &schemes, for: context.devices, expecting: target)
                    if schemes != configuration.configuration.schemes {
                        configuration.configuration.schemes = schemes
                    }
                }
                snapshot = value
                switch action {
                case .refresh:
                    context.devices = candidates
                    draft = GamingMousePreset(snapshot: value)
                case .onboard:
                    draft = GamingMousePreset(snapshot: value)
                    notice = gamingText("Onboard profile restored. The mouse confirmed the values above.")
                case .apply:
                    notice = gamingText("The mouse confirmed both settings.")
                }
            } catch {
                snapshot = nil
                self.error = Self.message(for: error)
            }
        }
    }

    static func message(for error: Error) -> String {
        if let change = error as? GamingMouseDPITarget.Superseded {
            return String(
                format: gamingText(
                    "The mouse reported %ld DPI before a newer setting took priority. Refresh to check."
                ),
                change.readback
            )
        }
        switch error as? GamingMouse.Failure {
        case .unsupported:
            return gamingText("This panel requires an original G304 or G305 LIGHTSPEED (4074).")
        case .stale:
            return gamingText("The mouse or its settings changed. Refresh before applying.")
        case .invalid:
            return gamingText("The selected values are not supported by this mouse.")
        case .needsHostConsent:
            return gamingText("These values require computer control. Refresh and try again.")
        case .unconfirmed:
            return gamingText("The change did not take effect. Previous settings were restored. Click Refresh.")
        case .recoveryNeeded:
            return gamingText(
                "Could not verify the mouse. Refresh, or turn the mouse off and on to reload its onboard profile."
            )
        case .unavailable, nil:
            return gamingText(
                "Connect one LIGHTSPEED receiver, wake the mouse and click Refresh. Close other hardware editors first."
            )
        }
    }
}

func gamingText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "GamingMouse", bundle: .main, value: key, comment: "")
}
