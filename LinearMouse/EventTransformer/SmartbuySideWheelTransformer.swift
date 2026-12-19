// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Carbon
import Foundation

/// Smartbuy mice such as the SBM775D report side-wheel rotation as keyboard
/// arrow keys plus a display brightness key instead of horizontal scrolling.
/// Consume the device's keyboard stream and translate the arrows to horizontal
/// scroll events so the brightness hotkey never reaches the system.
final class SmartbuySideWheelTransformer: EventTransformer {
    typealias SenderIDProvider = (CGEvent) -> UInt64?
    typealias FlagsProvider = () -> CGEventFlags

    static let supportedVendorID = 0x32C2

    private let senderID: UInt64
    private let senderIDProvider: SenderIDProvider
    private let flagsProvider: FlagsProvider

    init(
        senderID: UInt64,
        senderIDProvider: @escaping SenderIDProvider = SmartbuySideWheelTransformer.hidSenderID,
        flagsProvider: @escaping FlagsProvider = SmartbuySideWheelTransformer.physicalModifierFlags
    ) {
        self.senderID = senderID
        self.senderIDProvider = senderIDProvider
        self.flagsProvider = flagsProvider
    }

    static func supports(_ device: Device) -> Bool {
        device.usesSmartbuySideWheelKeyboardQuirk
            && device.pointerDevice.registryID != nil
    }

    private static func hidSenderID(of event: CGEvent) -> UInt64? {
        guard let hidEvent = CGEventCopyIOHIDEvent(event) else {
            return nil
        }
        return IOHIDEventGetSenderID(hidEvent)
    }

    private static func physicalModifierFlags() -> CGEventFlags {
        ModifierState.shared.currentFlags
    }

    var handlesPointerMotion: Bool {
        false
    }

    func transform(_ event: CGEvent, in _: EventTransformerContext) -> CGEvent? {
        guard [.keyDown, .keyUp].contains(event.type),
              !event.isLinearMouseSyntheticEvent,
              senderIDProvider(event) == senderID else {
            return event
        }

        guard event.type == .keyDown else {
            return nil
        }

        let horizontal: Int32
        switch Int(event.getIntegerValueField(.keyboardEventKeycode)) {
        case kVK_LeftArrow:
            horizontal = 1
        case kVK_RightArrow:
            horizontal = -1
        default:
            // Swallow the brightness key emitted alongside the arrow keys.
            return nil
        }

        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: 0,
            wheel2: horizontal,
            wheel3: 0
        ) else {
            return nil
        }

        // Arrow key events come from the mouse's own keyboard collection and
        // can omit modifiers held on the keyboard. Read LinearMouse's tracked
        // physical modifier state so modifier actions keep working, including
        // after synthetic hotkeys reset the system's modifier view.
        scrollEvent.flags = flagsProvider().intersection([
            .maskCommand, .maskShift, .maskControl, .maskAlternate
        ])
        return scrollEvent
    }
}

extension Device {
    var usesSmartbuySideWheelKeyboardQuirk: Bool {
        vendorID == SmartbuySideWheelTransformer.supportedVendorID
            && category == .mouse
    }
}
