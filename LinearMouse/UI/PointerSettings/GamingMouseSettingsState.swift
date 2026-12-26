// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Combine
import Foundation
import HIDPP

final class GamingMouseSettingsState: ObservableObject, Identifiable {
    private let connection: GamingMouseConnection
    @Published private(set) var snapshot: GamingMouse.State?
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    @Published private(set) var notice: String?
    @Published var draft = GamingMousePreset(dpi: 800, rate: 1000, favorites: [])
    @Published private(set) var presets: GamingMousePresets

    init(locationID: Int?, defaults: UserDefaults = .standard) {
        connection = GamingMouseConnection(locationID: locationID)
        presets = GamingMousePresets(defaults: defaults)
    }

    var hasChanges: Bool {
        guard let snapshot else {
            return false
        }
        return snapshot.rate != draft.rate || snapshot.dpi != draft.dpi
    }

    var canApply: Bool {
        guard !busy, let snapshot, hasChanges, draft.isCompatible(with: snapshot) else {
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
        guard let snapshot, snapshot.mode == .host, !busy else {
            return
        }
        submit(.onboard(snapshot))
    }

    func save() {
        guard presets.save(draft) else {
            return
        }
        draft = selectedPreset ?? draft
        notice = gamingText("Saved on this Mac. The mouse has not been changed.")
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
        guard let value = presets.items.first(where: { $0.id == id }),
              let snapshot, value.isCompatible(with: snapshot) else {
            return
        }
        draft = value
        notice = gamingText("Preset loaded. Click Apply to change the mouse.")
    }

    private func submit(_ action: GamingMouseConnection.Action) {
        guard !busy else {
            return
        }
        busy = true
        error = nil
        notice = nil
        connection.perform(action) { [weak self] result in
            guard let self else {
                return
            }
            busy = false
            switch result {
            case let .success(value):
                snapshot = value
                switch action {
                case .refresh:
                    draft = GamingMousePreset(snapshot: value)
                case .onboard:
                    draft = GamingMousePreset(snapshot: value)
                    notice = gamingText("Onboard profile restored. The mouse confirmed the values above.")
                case .apply:
                    notice = gamingText("The mouse confirmed both settings.")
                }
            case let .failure(failure):
                snapshot = nil
                error = Self.message(for: failure)
            }
        }
    }

    static func message(for error: Error) -> String {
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
