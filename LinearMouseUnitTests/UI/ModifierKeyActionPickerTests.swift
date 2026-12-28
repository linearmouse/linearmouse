// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import SwiftUI
import XCTest

final class ModifierKeyActionPickerTests: XCTestCase {
    func testNilActionBindingDisplaysDefaultAction() {
        let binding = makeActionBinding(action: nil)

        XCTAssertEqual(binding.kind.wrappedValue, Scheme.Scrolling.Modifiers.Action.Kind.defaultAction)
    }

    func testSelectingDefaultActionStoresAutoAction() {
        var action: Scheme.Scrolling.Modifiers.Action?
        let binding = makeActionBinding(action: action) { action = $0 }

        binding.kind.wrappedValue = .defaultAction

        XCTAssertEqual(action, .auto)
    }

    func testSelectingNoActionStoresPreventDefaultAction() {
        var action: Scheme.Scrolling.Modifiers.Action?
        let binding = makeActionBinding(action: action) { action = $0 }

        binding.kind.wrappedValue = .noAction

        XCTAssertEqual(action, .preventDefault)
    }

    func testChangeSpeedFactorBindingRoundsToNearestHalfAboveOne() {
        var action: Scheme.Scrolling.Modifiers.Action? = .changeSpeed(scale: 1)
        let binding = makeActionBinding(action: action) { action = $0 }

        binding.speedFactor.wrappedValue = 2.74

        XCTAssertEqual(action, .changeSpeed(scale: 2.5))
    }

    func testIgnoreWithoutModifierKeyIsListedOnlyWhileConfigured() {
        func actionTypes(
            offersIgnore: Bool,
            action: Scheme.Scrolling.Modifiers.Action?
        ) -> [Scheme.Scrolling.Modifiers.Action.Kind] {
            ScrollingSettings.ModifierKeysSection.ModifierKeyActionPicker(
                label: "No modifier",
                offersIgnore: offersIgnore,
                action: makeActionBinding(action: action)
            )
            .actionTypes
        }

        XCTAssertFalse(actionTypes(offersIgnore: false, action: nil).contains(.ignore))
        XCTAssertFalse(actionTypes(offersIgnore: false, action: .pinchZoom).contains(.ignore))
        XCTAssertTrue(actionTypes(offersIgnore: false, action: .ignore).contains(.ignore))
        XCTAssertTrue(actionTypes(offersIgnore: true, action: nil).contains(.ignore))
    }

    private func makeActionBinding(
        action: Scheme.Scrolling.Modifiers.Action?,
        setter: @escaping (Scheme.Scrolling.Modifiers.Action?) -> Void = { _ in }
    ) -> Binding<Scheme.Scrolling.Modifiers.Action?> {
        Binding(
            get: { action },
            set: setter
        )
    }
}
