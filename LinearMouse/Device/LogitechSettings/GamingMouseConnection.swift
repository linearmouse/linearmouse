// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation
import HIDPP
import IOKit.hid

/// The UI remembers the selected physical receiver even if moving the trackpad
/// changes the active device. Resolve the receiver again before each transaction.
struct GamingMouseConnection {
    static let receiverID = 0xC53F

    enum Action {
        case refresh
        case apply(GamingMouse.State, dpi: Int, rate: Int, allowHostMode: Bool)
        case onboard(GamingMouse.State)

        var writesHardware: Bool {
            if case .refresh = self {
                return false
            }
            return true
        }
    }

    let locationID: Int?

    /// Device-less access is for the opt-in read-only integration test.
    func read() throws -> GamingMouse.State {
        try run(.refresh) { true }
    }

    func perform(
        _ action: Action,
        on device: Device,
        managedDPI: Bool,
        recoveryDPI: @escaping () -> Int?,
        completion: @escaping (Result<GamingMouse.State, Error>) -> Void
    ) {
        let session = device.logitechSession
        let cancelled = {
            DispatchQueue.main.async { completion(.failure(GamingMouse.Failure.stale)) }
        }
        guard !device.isRemoved, let locationID, device.pointerDevice.locationID == locationID else {
            cancelled()
            return
        }
        guard action.writesHardware else {
            session.runBoundedOrdinaryHardwareRead(deadline: Date().addingTimeInterval(10)) { admitted in
                let result = Result { try run(action) { admitted() && !device.isRemoved } }
                DispatchQueue.main.async { completion(result) }
            } onCancelled: {
                cancelled()
            }
            return
        }

        // Don't supersede an apply/restore or take over a pending restoration.
        guard !session.isDPIApplyRunning, !session.needsDPIRestoreRetry,
              managedDPI == session.hasInitialSensorDPIState else {
            cancelled()
            return
        }
        // Set and consume this only on the serial device queue. The UI receives
        // the original failure and can recheck the configured target on main.
        var pendingRepair: PendingDPIRepair?
        session.runCompositeDPIOperation { token in
            let admitted = { !device.isRemoved && session.allowsConfiguredDPIOperation(for: token) }
            let lease = session.dpiTargetLease(receiverSlot: 1) { route, slot in
                device.logitechHardwareTargetKey(for: route, receiverSlot: slot)
            }
            guard let lease, admitted(), session.updateSensorDPI(nil, for: lease, managed: managedDPI) else {
                throw GamingMouse.Failure.stale
            }
            let value = try run(
                action,
                onRecoveryNeeded: { previous, transport in
                    if managedDPI {
                        pendingRepair = PendingDPIRepair(previous: previous, transport: transport, lease: lease)
                    }
                },
                shouldContinue: admitted
            )
            guard session.updateSensorDPI(value.dpi, for: lease, managed: managedDPI) else {
                throw GamingMouse.Failure.stale
            }
            return value
        } completion: { result in
            completion(result ?? .failure(GamingMouse.Failure.stale))
        } afterFailure: { error in
            guard case GamingMouse.Failure.recoveryNeeded = error, managedDPI, !device.isRemoved,
                  session.sensorDPI == nil, let dpi = recoveryDPI() else {
                return
            }
            session.perform {
                // This transport retains the original channel, deadline and cancellation
                // gate. A newer owner cancels it instead of inheriting an unbound retry.
                guard let repair = pendingRepair, repair.previous.reconcileDPI(dpi, on: repair.transport) else {
                    return
                }
                _ = session.updateSensorDPI(dpi, for: repair.lease, managed: true)
            }
        }
    }

    private struct PendingDPIRepair {
        let previous: GamingMouse.State
        let transport: HIDPPTransport
        let lease: LogitechDeviceSession.TargetLease
    }

    private func run(
        _ action: Action,
        onRecoveryNeeded: (GamingMouse.State, HIDPPTransport) -> Void = { _, _ in },
        shouldContinue: @escaping () -> Bool
    ) throws -> GamingMouse.State {
        let location = try resolveReceiver()
        guard shouldContinue(), let channel = LogitechReceiverChannel.open(locationID: location),
              channel.vendorID == HIDPPConstants.vendorID,
              channel.productID == Self.receiverID,
              channel.locationID == location else {
            throw GamingMouse.Failure.unavailable
        }

        func transport(budget: TimeInterval) -> HIDPPTransport? {
            HIDPPTransport(
                device: channel,
                deviceIndex: 1,
                requestTimeout: 0.85,
                deadline: Date().addingTimeInterval(budget),
                shouldContinue: shouldContinue
            )
        }
        guard let initial = transport(budget: 10) else {
            throw GamingMouse.Failure.unavailable
        }
        let mouse = try GamingMouse(transport: initial) { transport(budget: 4) }
        do {
            switch action {
            case .refresh:
                return try mouse.read()
            case let .apply(expected, dpi, rate, allow):
                return try mouse.apply(dpi: dpi, hertz: rate, to: expected, allowHostMode: allow)
            case let .onboard(expected):
                return try mouse.returnToOnboard(from: expected)
            }
        } catch GamingMouse.Failure.recoveryNeeded {
            let previous: GamingMouse.State
            switch action {
            case .refresh:
                throw GamingMouse.Failure.recoveryNeeded
            case let .apply(expected, _, _, _), let .onboard(expected):
                previous = expected
            }
            if shouldContinue(), let probe = transport(budget: 2) {
                onRecoveryNeeded(previous, probe)
            }
            throw GamingMouse.Failure.recoveryNeeded
        }
    }

    private func resolveReceiver() throws -> Int {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        var matching: [String: Any] = [
            kIOHIDVendorIDKey: HIDPPConstants.vendorID,
            kIOHIDProductIDKey: Self.receiverID,
            kIOHIDPrimaryUsagePageKey: 0xFF00,
            kIOHIDPrimaryUsageKey: 1,
            kIOHIDTransportKey: "USB"
        ]
        if let locationID { matching[kIOHIDLocationIDKey] = locationID }
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)
        guard let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>,
              devices.count == 1, let device = devices.first,
              let number = IOHIDDeviceGetProperty(device, kIOHIDLocationIDKey as CFString) as? NSNumber
        else {
            throw GamingMouse.Failure.unavailable
        }
        return number.intValue
    }
}
