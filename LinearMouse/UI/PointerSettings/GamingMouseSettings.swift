// MIT License
// Copyright (c) 2021-2026 LinearMouse

import HIDPP
import SwiftUI

struct GamingMouseSettings: View {
    enum Prompt: String, Identifiable {
        case host, onboard, delete
        var id: String { rawValue }
    }

    @ObservedObject var state: GamingMouseSettingsState
    let close: () -> Void
    let openButtons: (() -> Void)?

    @State private var prompt: Prompt?
    @State private var isEditingName = false
    @State private var page = 0
    private let dpiActivity = Timer.publish(every: 0.3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Divider()
            if let snapshot = state.snapshot {
                deviceSummary(snapshot)
                Picker("", selection: $page) {
                    Text(gamingText("Pointer & presets")).tag(0)
                    Text(gamingText("Buttons")).tag(1)
                    Text(gamingText("Shortcuts")).tag(2)
                }
                .labelsHidden()
                .pickerStyle(SegmentedPickerStyle())
                if page == 1 {
                    buttons(snapshot)
                } else if page == 2 {
                    shortcutsView
                } else {
                    controls(snapshot)
                }
            } else {
                unavailable
            }
            Spacer(minLength: 0)
            if state.selectionWarning, page != 0 {
                Text(gamingText("Select the same mouse and app again before editing shortcuts."))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if state.snapshot != nil, state.configuredDPI != nil {
                Text(gamingText("Applying or restoring a profile also updates Hardware DPI for this mouse."))
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(22)
        .frame(width: 642, height: 570)
        .onAppear { state.refresh() }
        .onReceive(dpiActivity) { _ in state.syncDPIActivity() }
        .alert(item: $prompt, content: alert)
        .sheet(isPresented: $isEditingName) {
            GamingMousePresetEditor(state: state) { isEditingName = false }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: state.snapshot?.name ?? "G304 / G305 LIGHTSPEED")
                    .font(.system(size: 21, weight: .semibold))
                if let snapshot = state.snapshot {
                    Text(modeDescription(snapshot))
                        .foregroundColor(.secondary)
                        .font(.system(size: 12))
                }
            }
            Spacer()
            if state.busy {
                Text(gamingText("Reading mouse…")).foregroundColor(.secondary)
            } else if state.confirmingDPI {
                Text(gamingText("Confirming DPI…")).foregroundColor(.secondary)
            }
            Button(gamingText("Refresh")) {
                state.refresh()
            }
            .disabled(state.busy)
        }
    }

    private func modeDescription(_ snapshot: GamingMouse.State) -> String {
        if snapshot.mode == .host {
            return gamingText("Computer control · temporary settings")
        }
        if snapshot.profile?.isFactory == true {
            return gamingText("Onboard control · factory profile")
        }
        return gamingText("Onboard control · mouse profile")
    }

    private func deviceSummary(_ snapshot: GamingMouse.State) -> some View {
        HStack(spacing: 16) {
            metric(gamingText("Current DPI"), String(snapshot.dpi))
            Divider()
            metric(gamingText("Polling rate"), "\(snapshot.rate) " + gamingText("Hz"))
            Divider()
            metric(gamingText("Battery"), snapshot.battery.map { formattedPercent($0) } ?? "—")
        }
        .frame(height: 43)
        .padding(.vertical, 12)
        .padding(.horizontal, 16)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
        .opacity(state.busy ? 0.55 : 1)
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 12)).foregroundColor(.secondary)
            Text(verbatim: value).font(.system(size: 19, weight: .medium, design: .rounded))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var unavailable: some View {
        VStack(spacing: 12) {
            Spacer()
            Text(state.error ?? gamingText("Reading mouse…"))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 400)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func controls(_ snapshot: GamingMouse.State) -> some View {
        VStack(alignment: .leading, spacing: 13) {
            presets(snapshot)
            Divider()
            HStack(spacing: 12) {
                Text(verbatim: "DPI").frame(width: 113, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { Double(snapshot.supportedDPI.firstIndex(of: state.draft.dpi) ?? 0) },
                        set: {
                            let index = Int($0.rounded())
                            if snapshot.supportedDPI.indices.contains(index) {
                                state.draft.dpi = snapshot.supportedDPI[index]
                            }
                        }
                    ),
                    in: 0 ... Double(max(1, snapshot.supportedDPI.count - 1))
                )
                .disabled(snapshot.supportedDPI.count < 2)
                .accessibility(label: Text(verbatim: "DPI"))
                .accessibility(value: Text(verbatim: String(state.draft.dpi)))
                Text(verbatim: String(state.draft.dpi))
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .frame(width: 51, alignment: .trailing)
                Stepper("", onIncrement: { step(1, snapshot) }, onDecrement: { step(-1, snapshot) })
                    .labelsHidden()
            }
            favorites
            HStack(spacing: 12) {
                Text(gamingText("Polling rate")).frame(width: 113, alignment: .leading)
                Picker("", selection: $state.draft.rate) {
                    ForEach(snapshot.supportedRates, id: \.self) { value in
                        Text(verbatim: "\(value) " + gamingText("Hz")).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(SegmentedPickerStyle())
                .accessibility(label: Text(gamingText("Polling rate")))
            }
            guidance(snapshot)
        }
        .disabled(state.busy)
    }

    private func step(_ delta: Int, _ snapshot: GamingMouse.State) {
        guard let current = snapshot.supportedDPI.firstIndex(of: state.draft.dpi),
              snapshot.supportedDPI.indices.contains(current + delta) else {
            return
        }
        state.draft.dpi = snapshot.supportedDPI[current + delta]
    }

    private var favorites: some View {
        HStack(spacing: 6) {
            Text(gamingText("Quick DPI")).frame(width: 119, alignment: .leading)
            ForEach(state.draft.favorites, id: \.self) { value in
                Button(String(value)) { state.draft.dpi = value }
                    .foregroundColor(state.draft.dpi == value ? .accentColor : .primary)
            }
            Spacer()
            if state.draft.favorites.contains(state.draft.dpi) {
                Button(gamingText("Remove DPI")) { state.draft.toggleFavorite() }
            } else {
                Button(gamingText("Add DPI")) { state.draft.toggleFavorite() }
                    .disabled(state.draft.favorites.count >= 5)
            }
        }
    }

    private func presets(_ snapshot: GamingMouse.State) -> some View {
        HStack(spacing: 9) {
            Text(gamingText("Mac preset")).frame(width: 116, alignment: .leading)
            Picker("", selection: Binding(
                get: { state.selectedPreset?.id },
                set: { id in
                    if let id { state.load(id: id) } else { state.newPreset() }
                }
            )) {
                Text(gamingText("New preset")).tag(UUID?.none)
                ForEach(state.presets.items) { item in
                    let problem = item.incompatibility(with: snapshot)
                    Text(verbatim: item.name + (problem.map { " — " + $0.reason } ?? ""))
                        .tag(Optional(item.id))
                        .disabled(problem != nil)
                }
            }
            .labelsHidden()
            .accessibility(label: Text(gamingText("Mac preset")))
            if state.presets.isReadable {
                Button(gamingText("Save…")) { isEditingName = true }
                Button(gamingText("Delete…")) { prompt = .delete }
                    .disabled(state.selectedPreset == nil)
            } else {
                Button(gamingText("Reload presets"), action: state.reloadPresets)
            }
        }
    }

    private func guidance(_ snapshot: GamingMouse.State) -> some View {
        let text: String
        if !state.presets.isReadable {
            text = gamingText("Presets changed or could not be read. Reload before saving.")
        } else if snapshot.mode == .onboard, snapshot.profile == nil {
            text = gamingText("The active profile could not be read. Changes are disabled.")
        } else if state.hasChanges, snapshot.needsHostMode(dpi: state.draft.dpi, rate: state.draft.rate) {
            text =
                gamingText(
                    "Applying these settings requires temporary computer control. The mouse profile stays intact."
                )
        } else if let notice = state.notice {
            text = notice
        } else {
            text =
                gamingText("Quick DPI values are stored in Mac presets. They do not reprogram the physical DPI button.")
        }
        return Text(text)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func buttons(_ snapshot: GamingMouse.State) -> some View {
        let labels = ["Left", "Right", "Wheel click", "Rear side", "Front side", "DPI button"]
        return VStack(alignment: .leading, spacing: 10) {
            if let profile = snapshot.profile {
                ForEach(0 ..< labels.count, id: \.self) { index in
                    HStack {
                        Text(gamingText(labels[index])).frame(width: 165, alignment: .leading)
                        Text(buttonName(profile.buttons[index])).foregroundColor(.secondary)
                    }
                }
                Divider()
            }
            Text(gamingText("These are hardware assignments. LinearMouse applies shortcuts and gestures separately."))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let openButtons {
                Button(gamingText("Edit LinearMouse shortcuts…"), action: openButtons)
            }
        }
        .disabled(state.busy)
    }

    private var shortcutsView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(gamingText("LinearMouse · button clicks")).font(.headline)
            if let configuredButtons = state.shortcuts {
                let rows = Self.shortcutRows(configuredButtons)
                if rows.isEmpty {
                    Text(gamingText("No click shortcuts for this device.")).foregroundColor(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(rows.indices, id: \.self) { index in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(verbatim: rows[index].input).frame(width: 190, alignment: .leading)
                                    Text(verbatim: rows[index].output).foregroundColor(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            } else {
                Text(gamingText("Cannot read the LinearMouse configuration.")).foregroundColor(.secondary)
            }
            if let openButtons {
                Button(gamingText("Edit LinearMouse shortcuts…"), action: openButtons)
            }
        }
        .disabled(state.busy)
    }

    static func shortcutRows(_ buttons: Scheme.Buttons) -> [(input: String, output: String)] {
        var rows = [(String, String)]()
        if buttons.universalBackForward == .both || buttons.universalBackForward == .backOnly {
            rows.append((gamingText("Rear side"), gamingText("Back")))
        }
        if buttons.universalBackForward == .both || buttons.universalBackForward == .forwardOnly {
            rows.append((gamingText("Front side"), gamingText("Forward")))
        }
        let labels = ["Left", "Right", "Wheel click", "Rear side", "Front side"]
        for mapping in buttons.mappings ?? [] {
            guard let trigger = mapping.effectiveTrigger,
                  case let .button(.mouse(index)) = trigger.input,
                  labels.indices.contains(index),
                  trigger.whileHeld?.isEmpty != false, trigger.simultaneous?.isEmpty != false,
                  let action = mapping.outcomes?.shortPress ?? mapping.outcomes?.press?.action ?? mapping.action
            else {
                continue
            }
            let flags = trigger.modifierFlags
            let prefix = [
                (flags.contains(.maskControl), "⌃"), (flags.contains(.maskAlternate), "⌥"),
                (flags.contains(.maskShift), "⇧"), (flags.contains(.maskCommand), "⌘")
            ]
            .compactMap { $0.0 ? $0.1 : nil }
            .joined()
            let name = gamingText(labels[index])
            rows.append((prefix.isEmpty ? name : prefix + " + " + name, action.description))
        }
        return rows
    }

    private func buttonName(_ bytes: [UInt8]) -> String {
        let actions: [[UInt8]: String] = [
            [128, 1, 0, 1]: "Primary click", [128, 1, 0, 2]: "Secondary click",
            [128, 1, 0, 4]: "Middle click", [128, 1, 0, 8]: "Back", [128, 1, 0, 16]: "Forward",
            [144, 5, 0, 0]: "Cycle DPI", [144, 7, 0, 0]: "DPI shift", [255, 255, 255, 255]: "Disabled"
        ]
        return gamingText(actions[bytes] ?? "Custom action")
    }

    private var footer: some View {
        VStack(spacing: 13) {
            Divider()
            HStack(spacing: 10) {
                if state.snapshot?.mode == .host {
                    Button(gamingText("Return to onboard profile…")) { prompt = .onboard }
                        .disabled(!state.canReturnToOnboard)
                }
                Spacer()
                Button(gamingText("Close"), action: close)
                if let snapshot = state.snapshot, page == 0 {
                    Button(gamingText("Apply")) {
                        if snapshot.needsHostMode(dpi: state.draft.dpi, rate: state.draft.rate) {
                            prompt = .host
                        } else {
                            state.apply(allowHostMode: false)
                        }
                    }
                    .disabled(!state.canApply)
                }
            }
            .disabled(state.busy)
        }
    }

    private func alert(_ kind: Prompt) -> Alert {
        switch kind {
        case .host:
            return Alert(
                title: Text(gamingText("Use computer control?")),
                message: Text(
                    gamingText(
                        "The DPI button may behave differently. Returning to the onboard profile or power cycling the mouse can reset temporary values. No flash memory is written."
                    )
                ),
                primaryButton: .default(Text(gamingText("Switch and apply"))) { state.apply(allowHostMode: true) },
                secondaryButton: .cancel(Text(gamingText("Cancel")))
            )
        case .onboard:
            return Alert(
                title: Text(gamingText("Load the onboard mouse profile?")),
                message: Text(
                    gamingText("Temporary DPI and polling rate will be replaced. Mac presets will stay saved.")
                ),
                primaryButton: .default(Text(gamingText("Load profile"))) { state.onboard() },
                secondaryButton: .cancel(Text(gamingText("Cancel")))
            )
        case .delete:
            return Alert(
                title: Text(gamingText("Delete this Mac preset?")),
                message: Text(verbatim: state.selectedPreset?.name ?? ""),
                primaryButton: .destructive(Text(gamingText("Delete"))) { state.delete() },
                secondaryButton: .cancel(Text(gamingText("Cancel")))
            )
        }
    }
}

private struct GamingMousePresetEditor: View {
    @ObservedObject var state: GamingMouseSettingsState
    let done: () -> Void
    @State private var name = ""
    @State private var detachedDraft = false

    private var edited: GamingMousePreset {
        var copy = state.draft
        copy.name = name
        return copy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(gamingText("Save preset on this Mac")).font(.headline)
            TextField(gamingText("Unique name, up to 40 characters"), text: $name)
                .textFieldStyle(RoundedBorderTextFieldStyle())
            Text(verbatim: "\(edited.dpi) DPI  ·  \(edited.rate) " + gamingText("Hz"))
                .foregroundColor(.secondary)
            if !state.presets.isReadable {
                Text(gamingText("Presets changed or could not be read. Reload before saving."))
                    .fixedSize(horizontal: false, vertical: true)
                Button(gamingText("Reload presets")) {
                    let previous = state.draft.id
                    state.reloadPresets()
                    detachedDraft = detachedDraft || previous != state.draft.id
                }
            } else if detachedDraft {
                Text(gamingText("This preset changed. Save your draft under a new name."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(gamingText("Cancel"), action: done)
                Button(gamingText("Save")) {
                    if state.save(edited) { done() }
                }
                .disabled(!state.presets.canSave(edited))
            }
        }
        .padding(22)
        .frame(width: 360)
        .onAppear { name = state.draft.name }
    }
}
