// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation

/// Volatile controls for the original G304/G305 LIGHTSPEED (WPID 4074).
/// No flash operations. Factory firmware may reject even a read of sector 0.
/// Read the actual active profile instead, including a read-only ROM profile.
public struct GamingMouse {
    public enum Failure: Error, Equatable {
        case unsupported, unavailable, stale, invalid, needsHostConsent, unconfirmed, recoveryNeeded
    }

    public enum Mode: UInt8, Sendable {
        case onboard = 1
        case host = 2
    }

    public struct Profile: Equatable, Sendable {
        public let isFactory: Bool
        public let levels: [Int]
        public let defaultIndex: Int
        public let activeIndex: Int
        public let buttons: [[UInt8]]
        public let reportRate: Int

        init?(sector: [UInt8], header: [UInt8], buttons: [UInt8], index: UInt8, supportedDPI: [Int]) {
            guard sector.count == 2, sector[0] <= 1, sector[1] == 1,
                  header.count == 16, buttons.count == 24,
                  [1, 2, 4, 8].contains(header[0]) else {
                return nil
            }
            var stages = [Int]()
            for offset in stride(from: 3, through: 11, by: 2) {
                let value = Int(header[offset]) | (Int(header[offset + 1]) << 8)
                if value == 0 { break }
                guard supportedDPI.contains(value) else {
                    return nil
                }
                stages.append(value)
            }
            guard stages.indices.contains(Int(index)), stages.indices.contains(Int(header[1])) else {
                return nil
            }
            levels = stages
            isFactory = sector[0] == 1
            defaultIndex = Int(header[1])
            activeIndex = Int(index)
            reportRate = 1000 / Int(header[0])
            self.buttons = stride(from: 0, to: 24, by: 4).map { Array(buttons[$0 ..< $0 + 4]) }
        }
    }

    public struct State: Equatable, Sendable {
        public let name: String
        public let mode: Mode
        public let dpi: Int
        public let supportedDPI: [Int]
        public let rate: Int
        public let supportedRates: [Int]
        public let battery: Int?
        public let profile: Profile?
        /// Never expose, persist or log the four-byte unit ID.
        fileprivate let unit: [UInt8]

        /// Verify the live unit without disclosing its identifier or relying on a cached receiver route.
        public func isCurrentDevice(on transport: HIDPPTransport) -> Bool {
            guard unit.contains(where: { $0 != 0 }), unit.contains(where: { $0 != 0xFF }) else {
                return false
            }
            return (try? GamingMouse.readUnit(transport)) == unit
        }

        /// One bounded DPI-only repair. Use the very same transport to check the
        /// live unit immediately before the single write and after readback.
        /// Never change modes, select profiles or schedule a later retry here.
        public func reconcileDPI(_ target: Int, on transport: HIDPPTransport) -> Bool {
            let transport = transport.withoutBusyRetries()
            guard supportedDPI.contains(target), isCurrentDevice(on: transport),
                  let index = transport.featureIndex(for: .adjustableDPI) else {
                return false
            }
            let sensor = AdjustableDPI(transport: transport, featureIndex: index, supportedDPI: supportedDPI)
            guard let current = sensor.currentDPI(), isCurrentDevice(on: transport) else {
                return false
            }
            if current == target {
                return true
            }
            _ = sensor.setDPIExactly(target) { true }
            return sensor.currentDPI() == target && isCurrentDevice(on: transport)
        }

        fileprivate func matches(_ other: Self) -> Bool {
            unit == other.unit && name == other.name && mode == other.mode &&
                dpi == other.dpi && rate == other.rate && profile == other.profile &&
                supportedDPI == other.supportedDPI && supportedRates == other.supportedRates
        }

        public func needsHostMode(dpi: Int, rate: Int) -> Bool {
            mode == .onboard && (rate != self.rate || (dpi != self.dpi && profile?.levels.contains(dpi) != true))
        }
    }

    private let transport: HIDPPTransport
    private let profileIndex: UInt8
    private let rate: ReportRate
    private let sensor: AdjustableDPI
    private let name: String
    private let unit: [UInt8]
    private let recoveryTransport: () -> HIDPPTransport?

    private static func readUnit(_ transport: HIDPPTransport) throws -> [UInt8] {
        guard transport.receiverSlot == 1,
              let device = transport.featureIndex(for: .deviceInformation),
              let info = transport.request(featureIndex: device, function: 0, parameters: [])?.payload,
              info.count >= 9 else {
            throw Failure.unavailable
        }
        guard info[7] == 0x40, info[8] == 0x74 else {
            throw Failure.unsupported
        }
        return Array(info[1 ... 4])
    }

    /// Only the caller that set the transaction deadline may supply a separate,
    /// bounded recovery window. Both transports must share the same cancellation gate.
    public init(transport: HIDPPTransport, recoveryTransport: (() -> HIDPPTransport?)? = nil) throws {
        self.recoveryTransport = recoveryTransport ?? { transport }
        unit = try Self.readUnit(transport)
        guard let id = transport.featureIndex(for: .deviceName),
              let bytes = transport.request(featureIndex: id, function: 1, parameters: [0])?.payload,
              let profile = transport.featureIndex(for: .onboardProfiles),
              let descriptor = transport.request(featureIndex: profile, function: 0, parameters: [])?.payload,
              let rateIndex = transport.featureIndex(for: .reportRate),
              let sensorIndex = transport.featureIndex(for: .adjustableDPI) else {
            throw Failure.unavailable
        }

        guard let deviceName = String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) else {
            throw Failure.unsupported
        }
        name = deviceName.trimmingCharacters(in: .whitespaces)
        guard ["G304 LIGHTSPEED", "G305 LIGHTSPEED"].contains(name.uppercased()),
              descriptor.starts(with: [1, 3, 1, 1, 1, 6, 6, 0, 255]) else {
            throw Failure.unsupported
        }
        self.transport = transport
        profileIndex = profile
        rate = ReportRate(transport: transport, featureIndex: rateIndex)
        sensor = AdjustableDPI(transport: transport, featureIndex: sensorIndex)
    }

    private func setMode(_ mode: Mode) -> Bool {
        transport.requestOnce(featureIndex: profileIndex, function: 1, parameters: [mode.rawValue]) != nil &&
            readProfile(2)?.first == mode.rawValue
    }

    private func selectStage(_ index: Int) -> Bool {
        guard (0 ..< 5).contains(index) else {
            return false
        }
        return transport.requestOnce(featureIndex: profileIndex, function: 12, parameters: [UInt8(index)]) != nil &&
            readProfile(11)?.first == UInt8(index)
    }

    private func writeLive(dpi: Int, hertz: Int) -> Bool {
        guard let currentRate = rate.currentRate(),
              currentRate == hertz || rate.setRate(hertz),
              let currentDPI = sensor.currentDPI() else {
            return false
        }
        if currentDPI == dpi {
            return true
        }
        let accepted = sensor.setDPIExactly(dpi) { true }
        return accepted != nil && sensor.currentDPI() == dpi
    }

    private func recover(_ previous: State) -> Bool {
        // A dropped acknowledgement does not mean the device ignored the command.
        guard let recovery = recoveryTransport(), let mouse = try? Self(transport: recovery),
              mouse.unit == previous.unit,
              let raw = mouse.readProfile(2)?.first, let mode = Mode(rawValue: raw) else {
            return false
        }
        if previous.mode != mode {
            guard previous.mode == .onboard, mouse.setMode(.onboard) else {
                return false
            }
        }
        if previous.mode == .host {
            guard mouse.writeLive(dpi: previous.dpi, hertz: previous.rate) else {
                return false
            }
        } else if let old = previous.profile, let current = mouse.activeProfile(),
                  old.levels == current.levels, old.activeIndex != current.activeIndex {
            guard mouse.selectStage(old.activeIndex) else {
                return false
            }
        }
        return (try? mouse.read().matches(previous)) == true
    }

    public func apply(dpi: Int, hertz: Int, to expected: State, allowHostMode: Bool) throws -> State {
        let before = try read()
        guard before.matches(expected) else {
            throw Failure.stale
        }
        guard before.supportedDPI.contains(dpi), before.supportedRates.contains(hertz) else {
            throw Failure.invalid
        }
        if before.dpi == dpi, before.rate == hertz {
            return before
        }

        let sent: Bool
        if before.mode == .host {
            sent = writeLive(dpi: dpi, hertz: hertz)
        } else if let profile = before.profile {
            if before.rate == hertz, let index = profile.levels.firstIndex(of: dpi) {
                sent = selectStage(index)
            } else {
                guard allowHostMode else {
                    throw Failure.needsHostConsent
                }
                sent = setMode(.host) && writeLive(dpi: dpi, hertz: hertz)
            }
        } else {
            throw Failure.unavailable
        }

        let mode: Mode = before.needsHostMode(dpi: dpi, rate: hertz) ? .host : before.mode
        guard sent, let after = try? read(), after.mode == mode, after.dpi == dpi, after.rate == hertz
        else {
            throw recover(before) ? Failure.unconfirmed : Failure.recoveryNeeded
        }
        return after
    }

    public func returnToOnboard(from expected: State) throws -> State {
        let before = try read()
        guard before.matches(expected) else {
            throw Failure.stale
        }
        if before.mode == .onboard {
            return before
        }
        guard setMode(.onboard), let result = try? read(), result.mode == .onboard,
              result.profile != nil else {
            throw Failure.recoveryNeeded
        }
        return result
    }

    private func readProfile(_ function: UInt8, _ parameters: [UInt8] = []) -> [UInt8]? {
        transport.request(featureIndex: profileIndex, function: function, parameters: parameters)?.payload
    }

    private func activeProfile() -> Profile? {
        guard let current = readProfile(4), current.count >= 2 else {
            return nil
        }
        let sector = Array(current.prefix(2))
        guard sector[0] <= 1, sector[1] == 1,
              let header = readProfile(5, sector + [0, 0]),
              let first = readProfile(5, sector + [0, 32]),
              let second = readProfile(5, sector + [0, 48]),
              let stage = readProfile(11)?.first else {
            return nil
        }
        return Profile(
            sector: sector,
            header: header,
            buttons: first + second.prefix(8),
            index: stage,
            supportedDPI: sensor.supportedDPI
        )
    }

    public func read() throws -> State {
        let rates = rate.supportedRates().filter { [125, 250, 500, 1000].contains($0) }
        guard let raw = readProfile(2)?.first, let mode = Mode(rawValue: raw),
              let hertz = rate.currentRate(), rates.contains(hertz),
              let dpi = sensor.currentDPI(), sensor.supportedDPI.contains(dpi)
        else {
            throw Failure.unavailable
        }

        let profile = mode == .onboard ? activeProfile() : nil
        // A physical press of the DPI button can race the multi-report profile read.
        if mode == .onboard {
            guard let confirmed = sensor.currentDPI() else {
                throw Failure.unavailable
            }
            guard confirmed == dpi else {
                throw Failure.stale
            }
        }
        var battery: Int?
        if let feature = transport.featureIndex(for: .batteryStatus),
           let level = transport.request(featureIndex: feature, function: 0, parameters: [])?.payload.first,
           level <= 100 {
            battery = Int(level)
        }
        // Recheck after the profile reads, immediately before a caller can act on this snapshot.
        guard try Self.readUnit(transport) == unit else {
            throw Failure.stale
        }
        return State(
            name: name,
            mode: mode,
            dpi: dpi,
            supportedDPI: sensor.supportedDPI,
            rate: hertz,
            supportedRates: rates,
            battery: battery,
            profile: profile,
            unit: unit
        )
    }
}
