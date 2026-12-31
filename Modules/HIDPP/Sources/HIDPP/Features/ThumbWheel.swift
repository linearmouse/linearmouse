// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation

/// The side wheel only reports its fine resolution while it is diverted. A
/// diverted wheel sends HID++ notifications instead of native scroll events.
public struct ThumbWheel: HIDPPFeature {
    public static let featureID = HIDPPFeatureID.thumbWheel

    private enum Constants {
        static let getInfoFunction: UInt8 = 0x00
        static let getStatusFunction: UInt8 = 0x01
        static let setReportingFunction: UInt8 = 0x02
        static let invertedBit: UInt8 = 0x01
    }

    public struct Info: Equatable, Sendable {
        /// Steps per turn in native and diverted mode.
        public let nativeResolution: Int
        public let divertedResolution: Int
        public let positiveRotationScrollsRight: Bool

        public init(nativeResolution: Int, divertedResolution: Int, positiveRotationScrollsRight: Bool) {
            self.nativeResolution = nativeResolution
            self.divertedResolution = divertedResolution
            self.positiveRotationScrollsRight = positiveRotationScrollsRight
        }
    }

    private let transport: HIDPPTransport
    private let featureIndex: UInt8

    public init(transport: HIDPPTransport, featureIndex: UInt8) {
        self.transport = transport
        self.featureIndex = featureIndex
    }

    public func info() -> Info? {
        guard let payload = transport.request(
                  featureIndex: featureIndex,
                  function: Constants.getInfoFunction,
                  parameters: []
              )?.payload,
              payload.count >= 5
        else {
            return nil
        }

        let info = Info(
            nativeResolution: Int(payload[0]) << 8 | Int(payload[1]),
            divertedResolution: Int(payload[2]) << 8 | Int(payload[3]),
            positiveRotationScrollsRight: payload[4] != 0
        )
        guard info.nativeResolution > 0, info.divertedResolution > 0 else {
            return nil
        }
        return info
    }

    public func setDiverted(_ diverted: Bool) -> Bool {
        guard let status = transport.request(
                  featureIndex: featureIndex,
                  function: Constants.getStatusFunction,
                  parameters: []
              )?.payload,
              status.count >= 2
        else {
            return false
        }

        return transport.request(
            featureIndex: featureIndex,
            function: Constants.setReportingFunction,
            parameters: [diverted ? 1 : 0, status[1] & Constants.invertedBit]
        ) != nil
    }

    /// Reads the signed rotation from a diverted wheel notification.
    public func rotation(from report: [UInt8], deviceIndices: Set<UInt8>) -> Int? {
        guard report.count >= 6,
              [HIDPPConstants.shortReportID, HIDPPConstants.longReportID].contains(report[0]),
              deviceIndices.contains(report[1]),
              report[2] == featureIndex,
              report[3] == 0
        else {
            return nil
        }

        return Int(Int16(bitPattern: UInt16(report[4]) << 8 | UInt16(report[5])))
    }
}
