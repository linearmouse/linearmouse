// MIT License
// Copyright (c) 2021-2027 LinearMouse

import SwiftUI

struct LongPressSettingsSection: View {
    @ObservedObject private var state = ButtonsSettingsState.shared

    private static let durationFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    var body: some View {
        Section {
            HStack(alignment: .firstTextBaseline) {
                Slider(
                    value: $state.longPressDuration,
                    in: Scheme.Buttons.LongPress.durationRange,
                    step: 50
                ) {
                    Text("Long press duration")
                }
                DeferredNumberField(
                    value: $state.longPressDuration,
                    formatter: Self.durationFormatter,
                    range: Scheme.Buttons.LongPress.durationRange
                )
                .frame(width: 72)
                .accessibility(label: Text("Long press duration"))
                Text("ms")
                    .foregroundColor(.secondary)
            }

            Button("Reset") {
                state.resetLongPressSettings()
            }
            .disabled(!state.hasLongPressSettingsOverride)
        } header: {
            Text("Long Press Settings")
        }
        .modifier(SectionViewModifier())
    }
}
