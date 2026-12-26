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
    }

    private static let queue = DispatchQueue(label: "linearmouse.gaming-mouse", qos: .userInitiated)
    let locationID: Int?

    func perform(_ action: Action, completion: @escaping (Result<GamingMouse.State, Error>) -> Void) {
        Self.queue.async {
            let result = Result { try run(action) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func run(_ action: Action) throws -> GamingMouse.State {
        let location = try resolveReceiver()
        guard let channel = LogitechReceiverChannel.open(locationID: location),
              channel.vendorID == HIDPPConstants.vendorID,
              channel.productID == Self.receiverID,
              channel.locationID == location,
              let transport = HIDPPTransport(
                  device: channel,
                  deviceIndex: 1,
                  requestTimeout: 0.85,
                  deadline: Date().addingTimeInterval(10)
              ) else {
            throw GamingMouse.Failure.unavailable
        }
        let mouse = try GamingMouse(transport: transport)
        switch action {
        case .refresh:
            return try mouse.read()
        case let .apply(expected, dpi, rate, allow):
            return try mouse.apply(dpi: dpi, hertz: rate, to: expected, allowHostMode: allow)
        case let .onboard(expected):
            return try mouse.returnToOnboard(from: expected)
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
