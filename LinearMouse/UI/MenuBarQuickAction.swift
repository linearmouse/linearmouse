// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AppKit
import Defaults

extension Defaults.Keys {
    static let menuBarQuickAction = Key<MenuBarQuickAction>("menuBarQuickAction", default: .none)
    static let menuBarQuickActionTrigger = Key<MenuBarQuickAction.Trigger>(
        "menuBarQuickActionTrigger",
        default: .leftClick
    )
    static let menuBarQuickActionTarget = Key<MenuBarQuickAction.Target>(
        "menuBarQuickActionTarget",
        default: .activeDevice
    )
}

enum MenuBarQuickAction: String, Codable, Defaults.Serializable {
    case none
    case toggleVerticalScrollingDirection
    case openSettings
    case configureCurrentApp
    case reloadConfiguration

    enum Trigger: String, Codable, Defaults.Serializable {
        case leftClick
        case rightClick
    }

    enum Target: String, Codable, Defaults.Serializable {
        case activeDevice
        case allMice
        case allTrackpads
    }

    func resolved(for event: NSEvent?, trigger: Trigger) -> Self {
        let click: Trigger
        switch event?.type {
        case .leftMouseUp:
            click = event?.modifierFlags.contains(.control) == true ? .rightClick : .leftClick
        case .rightMouseUp:
            click = .rightClick
        default:
            // Keep the menu accessible from the keyboard and assistive technologies.
            return .none
        }
        return click == trigger ? self : .none
    }

    static func toggleVerticalScrollingForSelectedTarget() -> Bool {
        let manager = DeviceManager.shared
        let devices: [DeviceMatcher]
        let others: [DeviceMatcher]
        switch Defaults[.menuBarQuickActionTarget] {
        case .activeDevice:
            guard let device = manager.lastActiveDeviceRef?.value, !device.isRemoved else {
                return false
            }
            devices = DeviceMatcher.candidates(of: device)
            guard devices.first?.categoryOnlyValue == nil else {
                return false
            }
            others = manager.devices.filter { $0 !== device }.flatMap(DeviceMatcher.candidates(of:))
        case .allMice:
            devices = [DeviceMatcher(category: .mouse)]
            others = []
        case .allTrackpads:
            devices = [DeviceMatcher(category: .trackpad)]
            others = []
        }

        let state = ConfigurationState.shared
        guard let updated = togglingVerticalScrolling(
            in: state.configuration, for: devices, otherDevices: others
        ) else {
            return false
        }
        state.configuration = updated
        return true
    }

    /// Return nil when Settings cannot edit this target without changing another rule.
    static func togglingVerticalScrolling(
        in configuration: Configuration,
        for devices: [DeviceMatcher],
        otherDevices: [DeviceMatcher] = []
    ) -> Configuration? {
        guard let device = devices.first else {
            return nil
        }
        let category = device.categoryOnlyValue
        let deviceDefault = Scheme(if: [.init(device: device.condition)])
        if category == nil {
            guard deviceDefault.isDeviceSpecific,
                  !LogitechHIDPPDeviceMetadataProvider.isKnownReceiver(
                      vendorID: device.vendorID,
                      productID: device.productID
                  ),
                  !otherDevices.contains(where: device.condition.isSatisfied(by:)) else {
                return nil
            }
        }

        var context = Scheme.MatchContext()
        context.devices = devices
        let schemes = configuration.schemes
        let lastDefault = schemes.lastIndex { $0.scrolling.reverse.vertical != nil && $0.isActive(in: context) }
        let reversed = lastDefault.flatMap { schemes[$0].scrolling.reverse.vertical } ?? false
        let start = lastDefault ?? schemes.startIndex

        // Keep applicable app, display and device exceptions after a category default.
        func isException(_ scheme: Scheme) -> Bool {
            !scheme.isActive(in: context) && scheme.if?.contains {
                if let category {
                    return $0.device?.category.map { $0.contains(category) } ?? true
                }
                return Scheme.If(device: $0.device).isSatisfied(in: context)
            } == true
        }

        // Use the same edit target as Settings. Never split a shared or shadowed rule.
        var updated = configuration
        let target: Int
        switch schemes.schemeIndex(
            ofDeviceMatcher: device,
            ofApp: nil,
            ofProcessPath: nil,
            ofProcessName: nil,
            ofDisplay: nil
        ) {
        case let .at(index):
            let conditions = schemes[index].if
            guard conditions == deviceDefault.if || conditions == [.init(device: device)],
                  index >= start else {
                return nil
            }
            target = index
        case let .insertAt(index):
            guard index >= start, index != lastDefault else {
                return nil
            }
            target = schemes[start..<index].firstIndex(where: isException) ?? index
            // Moving ahead of a default could leave future edits to other fields shadowed.
            guard !schemes[target..<index].contains(where: { $0.isActive(in: context) }) else {
                return nil
            }
            updated.schemes.insert(deviceDefault, at: target)
        }
        guard !schemes[..<target].contains(where: {
            $0.scrolling.reverse.vertical != nil && isException($0)
        }) else {
            return nil
        }
        updated.schemes[target].scrolling.reverse.vertical = !reversed
        return updated
    }
}
