// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation

enum EventDeviceButtonPhase {
    case pressed
    case dragged
    case released
}

/// Publishes device routing from the main thread to the event thread without
/// exposing either manager's mutable device dictionary.
final class EventDeviceSnapshot<Device: AnyObject> {
    private struct WeakDevice {
        weak var device: Device?
    }

    private let lock = NSLock()
    private var devices = [UInt64: Device]()
    private weak var lastActiveDevice: Device?
    /// Drag events can carry no HID sender, so remember which device pressed each button.
    private var pressedDevices = [Int64: WeakDevice]()

    func replaceDevices(_ devices: [UInt64: Device]) {
        let retiredDevices = lock.withLock {
            let previousDevices = self.devices
            self.devices = devices
            if !pressedDevices.isEmpty {
                let liveDeviceIDs = Set(devices.values.map(ObjectIdentifier.init))
                pressedDevices = pressedDevices.filter { _, entry in
                    guard let device = entry.device else {
                        return false
                    }
                    return liveDeviceIDs.contains(ObjectIdentifier(device))
                }
            }
            return previousDevices
        }

        // Device teardown can reenter routing. Release retired devices only
        // after unlocking, even when this snapshot held their last reference.
        withExtendedLifetime(retiredDevices) {}
    }

    func setLastActiveDevice(_ device: Device?) {
        lock.withLock {
            lastActiveDevice = device
        }
    }

    /// Focus changes must never borrow the last active device for unidentified input.
    func identifiedDevice(for senderID: UInt64) -> Device? {
        lock.withLock { devices[senderID] }
    }

    func device(for senderID: UInt64?) -> Device? {
        lock.withLock {
            if let senderID, let device = devices[senderID] {
                return device
            }

            // Retain the result while holding the lock so replacement cannot
            // destroy a device between the lookup and the caller's retain.
            return lastActiveDevice
        }
    }

    func resetPressedDevices() {
        lock.withLock {
            pressedDevices.removeAll()
        }
    }

    /// Keeps a press, drag, and release on the device that pressed the button.
    /// Otherwise a drag can borrow the last active device when the pressing
    /// device (such as a trackpad) omits HID sender metadata on drag events.
    func device(
        for senderID: UInt64?,
        button: Int64,
        phase: EventDeviceButtonPhase,
        mutatingPressedDevices: Bool = true
    ) -> Device? {
        lock.withLock {
            let identified = senderID.flatMap { devices[$0] }
            let entry = pressedDevices[button]
            let owner = entry?.device

            if mutatingPressedDevices, entry != nil, owner == nil {
                pressedDevices[button] = nil
            }

            if let identified {
                switch phase {
                case .pressed:
                    if mutatingPressedDevices {
                        pressedDevices[button] = WeakDevice(device: identified)
                    }

                case .dragged:
                    break

                case .released:
                    if mutatingPressedDevices, owner === identified {
                        pressedDevices[button] = nil
                    }
                }
                return identified
            }

            // Unknown non-nil senders neither borrow nor clobber another device's active button.
            guard senderID == nil else {
                return lastActiveDevice
            }

            switch phase {
            case .pressed:
                if mutatingPressedDevices, owner != nil {
                    pressedDevices[button] = nil
                }
                return lastActiveDevice

            case .dragged:
                return owner ?? lastActiveDevice

            case .released:
                if mutatingPressedDevices, owner != nil {
                    pressedDevices[button] = nil
                }
                return owner ?? lastActiveDevice
            }
        }
    }
}
