// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Defaults
import SwiftUI

struct MenuBarQuickActionSettings: View {
    @Default(.menuBarQuickAction) private var action
    @Default(.menuBarQuickActionTrigger) private var trigger
    @Default(.menuBarQuickActionTarget) private var target

    var body: some View {
        Picker(selection: $action.animation()) {
            Text("None").tag(MenuBarQuickAction.none)
            Text("Toggle vertical scrolling direction").tag(MenuBarQuickAction.toggleVerticalScrollingDirection)
            Text("Open Settings").tag(MenuBarQuickAction.openSettings)
            Text("Configure for the current app").tag(MenuBarQuickAction.configureCurrentApp)
            Text("Reload Config").tag(MenuBarQuickAction.reloadConfiguration)
        } label: {
            withDescription {
                Text("Menu bar quick action")
                if action == .toggleVerticalScrollingDirection {
                    Text("Changes the selected target’s default direction when possible. Otherwise, the menu opens.")
                }
            }
        }
        .modifier(PickerViewModifier())

        if action == .toggleVerticalScrollingDirection {
            Picker("Target device", selection: $target) {
                Text("Active device").tag(MenuBarQuickAction.Target.activeDevice)
                Text("All Mice").tag(MenuBarQuickAction.Target.allMice)
                Text("All Trackpads").tag(MenuBarQuickAction.Target.allTrackpads)
            }
            .modifier(PickerViewModifier())
        }

        if action != .none {
            Picker(selection: $trigger) {
                Text("Primary click").tag(MenuBarQuickAction.Trigger.leftClick)
                Text("Secondary click").tag(MenuBarQuickAction.Trigger.rightClick)
            } label: {
                withDescription {
                    Text("Trigger button")
                    Text("The other button opens the menu.")
                }
            }
            .modifier(PickerViewModifier())
        }
    }
}
