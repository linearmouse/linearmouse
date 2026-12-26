// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation
@testable import HIDPP
import XCTest

/// Emulates a format-3 receiver, including the factory-only user-memory quirk.
/// Every unrecognized command fails the test, not just the transaction.
private final class Receiver {
    let device = MockHIDPPDevice()
    var unit: UInt8 = 1
    var product: UInt8 = 0x74
    var mode: UInt8 = 1
    var dpi = 1600
    var interval: UInt8 = 1
    var stage: UInt8 = 2
    var changeStageOnRead = false
    var replaceOnDPIRead = false
    var replaceAfterDPIWrite = false
    var rateMask: UInt8 = 0x8B
    var ignoreRate = false
    var dropStageReply = false
    var rejectOnboard = false
    var unknownHeader = false
    var battery: UInt8 = 90
    var writes = [[UInt8]]()

    init() {
        device.responseProvider = { [weak self] request in
            guard let self else {
                return nil
            }
            let command = Array(request)
            let feature = command[2]
            let function = command[3] >> 4
            let arguments = Array(command.dropFirst(4))
            guard let result = reply(feature, function, arguments) else {
                return nil
            }
            return Data(command.prefix(4) + result + Array(repeating: 0, count: 16 - result.count))
        }
    }

    func mouse() throws -> GamingMouse {
        let transport = try XCTUnwrap(HIDPPTransport(device: device, deviceIndex: 1))
        return try GamingMouse(transport: transport)
    }

    private func reply(_ id: UInt8, _ function: UInt8, _ args: [UInt8]) -> [UInt8]? {
        switch (id, function) {
        case (0, 0):
            let features: [UInt16: UInt8] = [3: 2, 5: 3, 0x8100: 7, 0x8060: 9, 0x2201: 26, 0x1000: 5]
            return [features[UInt16(args[0]) << 8 | UInt16(args[1])] ?? 0]
        case (2, 0):
            return [2, unit, 0, 0, 0, 0, 4, 0x40, product]
        case (3, 1):
            return Array("G304 Lightspeed ".utf8)
        case (5, 0):
            return [battery, 50, 0]
        case (7, 0):
            return [1, 3, 1, 1, 1, 6, 6, 0, 255, 10, 2]
        case (7, 2):
            return [mode]
        case (7, 4):
            return [1, 1]
        case (7, 5):
            XCTAssertEqual(Array(args.prefix(3)), [1, 1, 0])
            switch args[3] {
            case 0:
                return unknownHeader ? [1, 7] : [1, 1, 0, 144, 1, 32, 3, 64, 6, 128, 12, 0, 0]
            case 32:
                return [128, 1, 0, 1, 128, 1, 0, 2, 128, 1, 0, 4, 128, 1, 0, 8]
            case 48:
                return [128, 1, 0, 16, 144, 5, 0, 0]
            default:
                XCTFail("Unexpected profile address")
                return nil
            }
        case (7, 11):
            if changeStageOnRead {
                changeStageOnRead = false
                stage = 3
                dpi = 3200
            }
            return [stage]
        case (7, 12):
            writes.append([id, function, args[0]])
            guard mode == 1, args[0] < 4 else {
                return nil
            }
            stage = args[0]
            dpi = 400 << stage
            if dropStageReply {
                dropStageReply = false
                return nil
            }
            return []
        case (7, 1):
            writes.append([id, function, args[0]])
            if args[0] == 1, rejectOnboard {
                return nil
            }
            mode = args[0]
            dpi = 800
            interval = 1
            stage = 1
            return []
        case (9, 0):
            return [rateMask]
        case (9, 1):
            return [interval]
        case (9, 2):
            writes.append([id, function, args[0]])
            guard mode == 2 else {
                return nil
            }
            if !ignoreRate { interval = args[0] }
            return []
        case (26, 1):
            return [0, 0, 200, 224, 50, 46, 224, 0, 0]
        case (26, 2):
            if replaceOnDPIRead { unit = 2 }
            return [0, UInt8(dpi >> 8), UInt8(dpi & 255), 3, 32]
        case (26, 3):
            writes.append([id, function] + Array(args.prefix(3)))
            guard mode == 2 else {
                return nil
            }
            dpi = Int(args[1]) << 8 | Int(args[2])
            if replaceAfterDPIWrite { unit = 2 }
            return []
        default:
            XCTFail("Unexpected or flash-mutating command: \(id)/\(function)")
            return nil
        }
    }
}

final class GamingMouseTests: XCTestCase {
    func testRejectsAStageChangeDuringOnboardRead() throws {
        let receiver = Receiver()
        let mouse = try receiver.mouse()
        receiver.changeStageOnRead = true
        XCTAssertThrowsError(try mouse.read()) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .stale)
        }
        XCTAssertEqual(try mouse.read().dpi, 3200)
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testRecoveryProbeRejectsReplacementUnavailableAndUnknownUnits() throws {
        let receiver = Receiver()
        let state = try receiver.mouse().read()
        let transport = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1))
        XCTAssertTrue(state.isCurrentDevice(on: transport))
        receiver.unit = 2
        XCTAssertFalse(state.isCurrentDevice(on: transport))
        receiver.unit = 0
        let unknown = try receiver.mouse().read()
        XCTAssertFalse(unknown.isCurrentDevice(on: transport))
        receiver.unit = 1
        let cancelled = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1) { false })
        XCTAssertFalse(state.isCurrentDevice(on: cancelled))
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testDPIRepairRechecksTheUnitAfterProbeAndBeforeWriting() throws {
        let receiver = Receiver()
        receiver.mode = 2
        let state = try receiver.mouse().read()
        let transport = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1))
        XCTAssertTrue(state.isCurrentDevice(on: transport))
        receiver.replaceOnDPIRead = true
        XCTAssertFalse(state.reconcileDPI(800, on: transport))
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testDPIRepairWritesAtMostOnceWithoutChangingRateOrMode() throws {
        let receiver = Receiver()
        receiver.mode = 2
        let state = try receiver.mouse().read()
        let transport = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1))
        XCTAssertFalse(state.reconcileDPI(801, on: transport))
        XCTAssertTrue(state.reconcileDPI(1600, on: transport))
        XCTAssertTrue(receiver.writes.isEmpty)
        XCTAssertTrue(state.reconcileDPI(800, on: transport))
        XCTAssertEqual(receiver.writes, [[26, 3, 0, 3, 32]])
        receiver.replaceAfterDPIWrite = true
        XCTAssertFalse(state.reconcileDPI(1600, on: transport))
        XCTAssertEqual(receiver.writes.count, 2)
    }

    func testDPIRepairNeverRetriesABusyWriteOnAReplacementMouse() throws {
        let receiver = Receiver()
        receiver.mode = 2
        let state = try receiver.mouse().read()
        let transport = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1))
        let reply = try XCTUnwrap(receiver.device.responseProvider)
        var attempts = 0
        receiver.device.responseProvider = { [weak receiver] request in
            if request[2] == 26, request[3] >> 4 == 3 {
                attempts += 1
                if attempts == 1 {
                    receiver?.unit = 2
                    return Data([0x11, 1, 0xFF, request[2], request[3], 0x08, 0])
                }
            }
            return reply(request)
        }
        XCTAssertFalse(state.reconcileDPI(800, on: transport))
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(receiver.writes.isEmpty)
        XCTAssertEqual(receiver.dpi, 1600)
    }

    func testReadsOnlyActiveROMSectorAndDoesNotMutateAnything() throws {
        let receiver = Receiver()
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        XCTAssertEqual(state.name, "G304 Lightspeed")
        XCTAssertEqual(state.mode, .onboard)
        XCTAssertEqual(state.rate, 1000)
        XCTAssertEqual(state.supportedRates, [125, 250, 500, 1000])
        XCTAssertEqual(state.dpi, 1600)
        XCTAssertEqual(state.supportedDPI, Array(stride(from: 200, through: 12_000, by: 50)))
        XCTAssertEqual(state.battery, 90)
        let profile = try XCTUnwrap(state.profile)
        XCTAssertTrue(profile.isFactory)
        XCTAssertEqual(profile.activeIndex, 2)
        XCTAssertEqual(profile.defaultIndex, 1)
        XCTAssertEqual(profile.levels, [400, 800, 1600, 3200])
        XCTAssertEqual(profile.buttons.last, [144, 5, 0, 0])
        XCTAssertEqual(try mouse.apply(dpi: 1600, hertz: 1000, to: state, allowHostMode: false), state)
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testSelectingExistingStageDoesNotSwitchToHostControl() throws {
        let receiver = Receiver()
        let mouse = try receiver.mouse()
        let result = try mouse.apply(dpi: 3200, hertz: 1000, to: mouse.read(), allowHostMode: false)
        XCTAssertEqual(result.profile?.activeIndex, 3)
        XCTAssertEqual(result.dpi, 3200)
        XCTAssertEqual(receiver.writes, [[7, 12, 3]])
    }
}

extension GamingMouseTests {
    func testRequiresConsentAndVerifiesEveryRateWithCustomDPI() throws {
        for hertz in [125, 250, 500, 1000] {
            let receiver = Receiver()
            let mouse = try receiver.mouse()
            let state = try mouse.read()
            XCTAssertThrowsError(try mouse.apply(dpi: 1750, hertz: hertz, to: state, allowHostMode: false)) {
                XCTAssertEqual($0 as? GamingMouse.Failure, .needsHostConsent)
            }
            XCTAssertTrue(receiver.writes.isEmpty)
            let result = try mouse.apply(dpi: 1750, hertz: hertz, to: state, allowHostMode: true)
            XCTAssertEqual(result.mode, .host)
            XCTAssertEqual(result.dpi, 1750)
            XCTAssertEqual(result.rate, hertz)
            XCTAssertEqual(receiver.interval, UInt8(1000 / hertz))
            XCTAssertEqual(try mouse.returnToOnboard(from: result).mode, .onboard)
        }
    }

    func testRejectsWrongOrChangedDeviceStaleValuesAndInvalidInput() throws {
        let receiver = Receiver()
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        for (dpi, rate) in [(201, 500), (1600, 0), (1600, 200), (12_050, 125)] {
            XCTAssertThrowsError(try mouse.apply(dpi: dpi, hertz: rate, to: state, allowHostMode: true))
        }
        receiver.unit = 2
        XCTAssertThrowsError(try receiver.mouse().apply(dpi: 1600, hertz: 500, to: state, allowHostMode: true))
        XCTAssertThrowsError(try mouse.apply(dpi: 1600, hertz: 500, to: state, allowHostMode: true)) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .stale)
        }
        XCTAssertTrue(receiver.writes.isEmpty)
        receiver.unit = 1
        receiver.stage = 3
        receiver.dpi = 3200
        XCTAssertThrowsError(try mouse.apply(dpi: 1600, hertz: 500, to: state, allowHostMode: true))
        receiver.product = 0x75
        XCTAssertThrowsError(try receiver.mouse())
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testFalseAcknowledgmentRestoresOnboardModeAndPreviousStage() throws {
        let receiver = Receiver()
        receiver.ignoreRate = true
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        XCTAssertThrowsError(try mouse.apply(dpi: 1800, hertz: 500, to: state, allowHostMode: true)) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .unconfirmed)
        }
        XCTAssertEqual(try mouse.read(), state)
        XCTAssertEqual(receiver.writes, [[7, 1, 2], [9, 2, 2], [7, 1, 1], [7, 12, 2]])
    }

    func testLostStageReplyDoesNotBlindlyRepeatTheCommand() throws {
        let receiver = Receiver()
        receiver.dropStageReply = true
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        XCTAssertThrowsError(try mouse.apply(dpi: 400, hertz: 1000, to: state, allowHostMode: false))
        XCTAssertEqual(try mouse.read(), state)
        XCTAssertEqual(receiver.writes, [[7, 12, 0], [7, 12, 2]])
    }

    func testFailedRecoveryIsNotReportedAsSuccess() throws {
        let receiver = Receiver()
        receiver.ignoreRate = true
        receiver.rejectOnboard = true
        let mouse = try receiver.mouse()
        XCTAssertThrowsError(try mouse.apply(dpi: 1400, hertz: 250, to: mouse.read(), allowHostMode: true)) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .recoveryNeeded)
        }
    }

    func testRecoveryGetsFreshBudgetAfterTheFirstWriteExhaustsTheOperation() throws {
        let receiver = Receiver()
        let first = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1) {
            receiver.writes.isEmpty
        })
        var recoveries = 0
        let mouse = try GamingMouse(transport: first) {
            recoveries += 1
            return HIDPPTransport(device: receiver.device, deviceIndex: 1, deadline: Date().addingTimeInterval(3))
        }
        let before = try mouse.read()
        XCTAssertEqual(recoveries, 0)
        XCTAssertThrowsError(try mouse.apply(dpi: 1600, hertz: 500, to: before, allowHostMode: true)) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .unconfirmed)
        }
        XCTAssertEqual(recoveries, 1)
        XCTAssertEqual(try receiver.mouse().read(), before)
        XCTAssertEqual(receiver.writes, [[7, 1, 2], [7, 1, 1], [7, 12, 2]])
    }

    func testCancelledRecoveryDoesNotSendAnotherCommand() throws {
        let receiver = Receiver()
        let first = try XCTUnwrap(HIDPPTransport(device: receiver.device, deviceIndex: 1) {
            receiver.writes.isEmpty
        })
        let mouse = try GamingMouse(transport: first) {
            HIDPPTransport(device: receiver.device, deviceIndex: 1) { false }
        }
        let before = try mouse.read()
        XCTAssertThrowsError(try mouse.apply(dpi: 1600, hertz: 500, to: before, allowHostMode: true)) {
            XCTAssertEqual($0 as? GamingMouse.Failure, .recoveryNeeded)
        }
        XCTAssertEqual(receiver.writes, [[7, 1, 2]])
    }

    func testUnknownProfileAndBatteryDoNotInventValuesOrAllowWrites() throws {
        let receiver = Receiver()
        receiver.unknownHeader = true
        receiver.battery = 255
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        XCTAssertNil(state.profile)
        XCTAssertNil(state.battery)
        XCTAssertThrowsError(try mouse.apply(dpi: 1800, hertz: 500, to: state, allowHostMode: true))
        XCTAssertTrue(receiver.writes.isEmpty)
    }

    func testOnlySupportedIntervalsCanBeRequested() throws {
        let receiver = Receiver()
        receiver.rateMask = 0x81
        let mouse = try receiver.mouse()
        let state = try mouse.read()
        XCTAssertEqual(state.supportedRates, [125, 1000])
        XCTAssertThrowsError(try mouse.apply(dpi: 1600, hertz: 500, to: state, allowHostMode: true))
        XCTAssertTrue(receiver.writes.isEmpty)
    }
}
