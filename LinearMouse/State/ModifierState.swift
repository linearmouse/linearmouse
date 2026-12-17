// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AppKit
import Carbon
import Foundation

final class ModifierState {
    static let shared = ModifierState()

    static let genericFlags: CGEventFlags = [
        .maskCommand,
        .maskShift,
        .maskAlternate,
        .maskControl
    ]

    static let sideSpecificFlags = CGEventFlags(rawValue: UInt64(
        NX_DEVICELCTLKEYMASK |
            NX_DEVICERCTLKEYMASK |
            NX_DEVICELSHIFTKEYMASK |
            NX_DEVICERSHIFTKEYMASK |
            NX_DEVICELALTKEYMASK |
            NX_DEVICERALTKEYMASK |
            NX_DEVICELCMDKEYMASK |
            NX_DEVICERCMDKEYMASK
    ))

    static let relevantFlags = genericFlags.union(sideSpecificFlags)

    private let lock = NSLock()
    private var currentFlagsStorage: CGEventFlags

    private init() {
        currentFlagsStorage = Self.normalize(CGEventSource.flagsState(.combinedSessionState))
    }

    init(initialFlags: CGEventFlags) {
        currentFlagsStorage = Self.normalize(initialFlags)
    }

    var currentFlags: CGEventFlags {
        lock.lock()
        defer { lock.unlock() }
        return currentFlagsStorage
    }

    func update(with event: CGEvent) {
        guard event.type == .flagsChanged,
              !event.isLinearMouseSyntheticEvent else {
            return
        }

        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        guard let mask = Self.modifierMask(forKeyCode: keyCode) else {
            return
        }

        // Update only the modifier family of the key that changed. Synthetic
        // hotkeys (e.g. switching desktops while a modifier is held) emit
        // flagsChanged events with only their own flags set; replacing the
        // whole state here would lose the physically held modifier.
        let updated = Self.normalize(event.flags).intersection(mask)

        lock.lock()
        currentFlagsStorage = currentFlagsStorage.subtracting(mask).union(updated)
        lock.unlock()
    }

    func resample() {
        lock.lock()
        currentFlagsStorage = Self.normalize(CGEventSource.flagsState(.combinedSessionState))
        lock.unlock()
    }

    private static func modifierMask(forKeyCode keyCode: CGKeyCode) -> CGEventFlags? {
        func flag(_ mask: Int32) -> CGEventFlags {
            CGEventFlags(rawValue: UInt64(mask))
        }

        switch Int(keyCode) {
        case kVK_Shift:
            return [.maskShift, flag(NX_DEVICELSHIFTKEYMASK)]
        case kVK_RightShift:
            return [.maskShift, flag(NX_DEVICERSHIFTKEYMASK)]
        case kVK_Control:
            return [.maskControl, flag(NX_DEVICELCTLKEYMASK)]
        case kVK_RightControl:
            return [.maskControl, flag(NX_DEVICERCTLKEYMASK)]
        case kVK_Option:
            return [.maskAlternate, flag(NX_DEVICELALTKEYMASK)]
        case kVK_RightOption:
            return [.maskAlternate, flag(NX_DEVICERALTKEYMASK)]
        case kVK_Command:
            return [.maskCommand, flag(NX_DEVICELCMDKEYMASK)]
        case kVK_RightCommand:
            return [.maskCommand, flag(NX_DEVICERCMDKEYMASK)]
        default:
            return nil
        }
    }

    static func normalize(_ flags: CGEventFlags) -> CGEventFlags {
        flags.intersection(relevantFlags)
    }

    static func generic(from flags: CGEventFlags) -> CGEventFlags {
        normalize(flags).intersection(genericFlags)
    }

    static func sideSpecific(from flags: CGEventFlags) -> CGEventFlags {
        normalize(flags).intersection(sideSpecificFlags)
    }
}
