// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation
import SwiftUI

extension ScrollingSettings.ModifierKeysSection {
    struct ModifierKeyActionPicker: View {
        var label: LocalizedStringKey
        /// Whether there is a modifier key to ignore.
        var offersIgnore = true
        @Binding var action: Scheme.Scrolling.Modifiers.Action?

        var actionTypes: [ActionType] {
            // The configuration file can set it anyway, and the picker must show it.
            ActionType.allCases.filter { $0 != .ignore || offersIgnore || action?.kind == .ignore }
        }

        var body: some View {
            Picker(label, selection: $action.kind) {
                ForEach(actionTypes) { type in
                    type.label.tag(type)
                    if type == .defaultAction || type == .noAction {
                        Divider()
                    }
                }
            }
            .modifier(PickerViewModifier())

            if case .some(.changeSpeed) = action {
                HStack(spacing: 5) {
                    Slider(
                        value: $action.speedFactor,
                        in: 0.05 ... 10.00
                    )
                    .labelsHidden()
                    Text(verbatim: String(format: "%0.2f ×", $action.speedFactor.wrappedValue))
                        .frame(width: 60, alignment: .trailing)
                }
            }
        }
    }
}

extension ScrollingSettings.ModifierKeysSection.ModifierKeyActionPicker {
    typealias ActionType = Scheme.Scrolling.Modifiers.Action.Kind
}
