// MIT License
// Copyright (c) 2021-2026 LinearMouse

/// HID++ 0x8060 uses milliseconds per report, not hertz. Bit n advertises
/// an interval of n+1 milliseconds. Only expose rates with an exact integer Hz.
public struct ReportRate: HIDPPFeature {
    public static let featureID = HIDPPFeatureID.reportRate

    private let transport: HIDPPTransport
    private let featureIndex: UInt8

    public init(transport: HIDPPTransport, featureIndex: UInt8) {
        self.transport = transport
        self.featureIndex = featureIndex
    }

    public func supportedRates() -> [Int] {
        guard let mask = transport.request(featureIndex: featureIndex, function: 0, parameters: [])?.payload.first
        else {
            return []
        }

        return (1 ... 8).reversed().compactMap { interval in
            guard mask & (1 << (interval - 1)) != 0, 1000.isMultiple(of: interval) else {
                return nil
            }
            return 1000 / interval
        }
    }

    public func currentRate() -> Int? {
        guard let interval = transport.request(featureIndex: featureIndex, function: 1, parameters: [])?.payload.first,
              (1 ... 8).contains(interval), 1000.isMultiple(of: Int(interval)) else {
            return nil
        }
        return 1000 / Int(interval)
    }

    /// The caller owns mode selection. An acknowledgment alone is not proof of a change.
    func setRate(_ hertz: Int) -> Bool {
        guard supportedRates().contains(hertz),
              transport.requestOnce(
                  featureIndex: featureIndex, function: 2, parameters: [UInt8(1000 / hertz)]
              ) != nil else {
            return false
        }
        return currentRate() == hertz
    }
}
