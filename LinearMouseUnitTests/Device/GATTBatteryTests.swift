// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreBluetooth
import Foundation
@testable import LinearMouse
import XCTest

final class GATTBatteryTests: XCTestCase {
    func testInitialReadThenSubscriptionAndUnsolicitedUpdates() {
        var state = GATTBatteryState()
        XCTAssertEqual(state.start(canRead: true, canNotify: true), [.read])
        XCTAssertEqual(state.receive(Data([85])), [.subscribe])
        state.notificationStateChanged(enabled: true)
        XCTAssertEqual(state.phase, .listening)
        XCTAssertEqual(state.receive(Data([86])), [])
        XCTAssertEqual(state.level, 86)
        XCTAssertEqual(state.receive(Data([87])), [])
        XCTAssertEqual(state.start(canRead: true, canNotify: true), [])
        XCTAssertEqual(state.level, 87)
    }

    func testReadFailureStillAllowsNotificationSubscription() {
        var state = GATTBatteryState()
        XCTAssertEqual(state.start(canRead: true, canNotify: true), [.read])
        XCTAssertEqual(state.receive(nil), [.subscribe])
        state.notificationStateChanged(enabled: true)
        XCTAssertEqual(state.receive(Data([85])), [])
        XCTAssertEqual(state.level, 85)
    }

    func testNotifyOnlyCharacteristicDoesNotAttemptRead() {
        var state = GATTBatteryState()
        XCTAssertEqual(state.start(canRead: false, canNotify: true), [.subscribe])
        XCTAssertEqual(state.receive(Data([85])), [])
        XCTAssertEqual(state.level, 85)
    }

    func testReadOnlyCharacteristicIsNotPolled() {
        var state = GATTBatteryState()
        XCTAssertEqual(state.start(canRead: true, canNotify: false), [.read])
        XCTAssertEqual(state.receive(Data([85])), [])
        XCTAssertEqual(state.phase, .readOnly)
        XCTAssertEqual(state.start(canRead: true, canNotify: false), [])
    }

    func testSubscriptionFailureKeepsInitialValue() {
        var state = GATTBatteryState()
        _ = state.start(canRead: true, canNotify: true)
        _ = state.receive(Data([85]))
        state.notificationStateChanged(enabled: false)
        XCTAssertEqual(state.phase, .readOnly)
        XCTAssertEqual(state.level, 85)
    }

    func testInvalidValuesDoNotEraseLastReadingAndZeroIsValid() {
        var state = GATTBatteryState()
        _ = state.start(canRead: true, canNotify: true)
        _ = state.receive(Data([85]))
        for data in [Data(), Data([255]), Data([85, 0])] {
            _ = state.receive(data)
            XCTAssertEqual(state.level, 85)
        }
        _ = state.receive(Data([0]))
        XCTAssertEqual(state.level, 0)
    }

    func testStopRejectsLateReadsAndReconnectStartsFresh() {
        var state = GATTBatteryState()
        _ = state.start(canRead: true, canNotify: true)
        state.stop()
        XCTAssertEqual(state.receive(Data([85])), [])
        XCTAssertNil(state.level)
        XCTAssertEqual(state.phase, .stopped)
        state = GATTBatteryState()
        XCTAssertEqual(state.start(canRead: true, canNotify: true), [.read])
    }

    func testSerialAndPnPIDMatchTheTestedMouse() {
        var peer = GATTBatteryIdentity(id: UUID(), serialNumber: "TEST1234")
        peer.setPnPID(Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0]))
        XCTAssertEqual(peer.vendorID, 1133)
        XCTAssertEqual(peer.productID, 45_109)
        XCTAssertEqual(match(peer, targets: [target(serial: "TEST1234")]), "mouse")
    }

    func testSameNameIsNotUsedToMatchDifferentDevices() {
        let peer = GATTBatteryIdentity(id: UUID(), serialNumber: "other")
        XCTAssertNil(match(peer, targets: [target(serial: "TEST1234")]))
    }

    func testDuplicateSerialAndConflictingProductAreRejected() {
        let peer = GATTBatteryIdentity(id: UUID(), serialNumber: "TEST1234", vendorID: 1133, productID: 45_109)
        let duplicate = GATTBatteryIdentity(id: UUID(), serialNumber: "TEST1234")
        XCTAssertNil(GATTBatteryIdentity.matchedTarget(
            for: peer,
            peers: [peer, duplicate],
            targets: [target(serial: "TEST1234")],
            discoveryComplete: true
        ))
        XCTAssertNil(match(peer, targets: [target(serial: "TEST1234", product: 1234)]))
    }

    func testPnPFallbackRequiresCompletedAndUnambiguousDiscovery() {
        let peer = GATTBatteryIdentity(id: UUID(), vendorID: 1133, productID: 45_109)
        XCTAssertNil(match(peer, targets: [target()], complete: false))
        XCTAssertEqual(match(peer, targets: [target()]), "mouse")
        XCTAssertNil(match(peer, targets: [target(), target(id: "second")]))
        let unknown = GATTBatteryIdentity(id: UUID())
        XCTAssertNil(GATTBatteryIdentity.matchedTarget(
            for: peer,
            peers: [peer, unknown],
            targets: [target()],
            discoveryComplete: true
        ))
    }

    func testBluetoothCompanyIDIsNotTreatedAsUSBVendorID() {
        var peer = GATTBatteryIdentity(id: UUID())
        peer.setPnPID(Data([1, 0x6D, 0x04, 0x35, 0xB0, 9, 0]))
        XCTAssertNil(peer.vendorID)
        XCTAssertNil(match(peer, targets: [target()]))
    }

    func testUnmatchedPeripheralIsCanceledAndNotReprobedUntilSystemDisconnect() {
        let mouseID = UUID()
        let otherID = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [mouseID, otherID])
        var published = [[GATTBatteryMonitor.Value]]()
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { published.append($0) }
        )

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        XCTAssertEqual(central.connectedCalls, [mouseID, otherID])

        // Complete discovery on the unmatched peripheral (different serial number).
        central.completeDiscovery(
            for: otherID,
            serial: "OTHER-DEVICE",
            pnp: Data([1, 0x59, 0x00, 0x01, 0x00, 1, 0])
        )
        XCTAssertEqual(central.canceledCalls, [otherID])
        XCTAssertTrue(central.batteryReads.isEmpty)
        XCTAssertTrue(central.batterySubscriptions.isEmpty)

        // CoreBluetooth delivers didDisconnectPeripheral to LinearMouse's central
        // while the external app keeps the peripheral connected at the system level.
        central.events?.centralDidDisconnect(otherID)

        // Subsequent 60-second refreshes with the same targets must NOT reconnect to otherID.
        monitor.updateTargets([target(serial: "MOUSE-SN")])
        monitor.updateTargets([target(serial: "MOUSE-SN")])
        XCTAssertEqual(central.connectedCalls, [mouseID, otherID])

        // Meanwhile, the matched mouse completes discovery, reads battery, and subscribes.
        central.completeDiscovery(
            for: mouseID,
            serial: "MOUSE-SN",
            pnp: Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        )
        XCTAssertEqual(central.canceledCalls, [otherID])
        XCTAssertEqual(central.batteryReads, [mouseID])
        central.events?.peripheralDidUpdateBatteryValue(
            mouseID,
            data: Data([85]),
            failed: false,
            errorDescription: "nil"
        )
        XCTAssertEqual(central.batterySubscriptions, [mouseID])
        XCTAssertEqual(published.last, [GATTBatteryMonitor.Value(targetID: "mouse", level: 85)])

        // Once the external app disconnects and the peripheral leaves system connections,
        // its rejection entry is pruned so a future connection can be evaluated fresh.
        central.connectedIDs = [mouseID]
        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.connectedIDs = [mouseID, otherID]
        monitor.updateTargets([target(serial: "MOUSE-SN")])
        XCTAssertEqual(central.connectedCalls, [mouseID, otherID, otherID])
    }

    func testUnmatchedPeripheralWithoutDeviceInformationServiceIsCanceledImmediately() {
        let otherID = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [otherID])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        XCTAssertEqual(central.connectedCalls, [otherID])

        central.events?.centralDidConnect(otherID)
        central.events?.peripheralDidDiscoverServices(
            otherID,
            serviceUUIDs: [GATTBatteryMonitor.batteryService],
            failed: false
        )
        XCTAssertEqual(central.canceledCalls, [otherID])
        XCTAssertTrue(central.batteryReads.isEmpty)
    }

    func testRejectedUnknownPeripheralPreservesPnPAmbiguityUntilSystemDisconnect() {
        let mouseID = UUID()
        let unknownID = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [mouseID, unknownID])
        var published = [[GATTBatteryMonitor.Value]]()
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { published.append($0) }
        )

        monitor.updateTargets([target()])
        central.powerOn()

        // Serial-less mouse exposes matching USB PnP ID; unknown device exposes no USB PnP ID.
        central.completeDiscovery(
            for: mouseID,
            serial: nil,
            pnp: Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        )
        central.completeDiscovery(for: unknownID, serial: nil, pnp: nil)

        // Both probe connections are released: the unknown peripheral cannot match,
        // and it makes the PnP fallback for the mouse ambiguous while it stays connected.
        XCTAssertEqual(Set(central.canceledCalls), [unknownID, mouseID])
        central.events?.centralDidDisconnect(unknownID)
        central.events?.centralDidDisconnect(mouseID)
        XCTAssertTrue(central.batteryReads.isEmpty)
        monitor.updateTargets([target()])
        XCTAssertEqual(central.connectedCalls, [mouseID, unknownID])

        // Once unknownID is no longer connected to the system, mouseID is probed again,
        // matches, and reads battery.
        central.connectedIDs = [mouseID]
        monitor.updateTargets([target()])
        XCTAssertEqual(central.connectedCalls, [mouseID, unknownID, mouseID])
        central.completeDiscovery(
            for: mouseID,
            serial: nil,
            pnp: Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        )
        XCTAssertEqual(central.batteryReads, [mouseID])
        central.events?.peripheralDidUpdateBatteryValue(
            mouseID,
            data: Data([90]),
            failed: false,
            errorDescription: "nil"
        )
        XCTAssertEqual(published.last, [GATTBatteryMonitor.Value(targetID: "mouse", level: 90)])
    }

    func testPeerWithAmbiguousTargetsIsNotCandidate() {
        let pnpPeer = GATTBatteryIdentity(id: UUID(), vendorID: 1133, productID: 45_109)
        XCTAssertTrue(pnpPeer.isCandidate(for: [target()]))
        XCTAssertFalse(pnpPeer.isCandidate(for: [target(), target(id: "second")]))
        XCTAssertFalse(pnpPeer.isCandidate(for: [target(product: 1234)]))

        let serialPeer = GATTBatteryIdentity(id: UUID(), serialNumber: "TEST1234")
        XCTAssertTrue(serialPeer.isCandidate(for: [target(serial: "TEST1234")]))
        XCTAssertFalse(serialPeer.isCandidate(for: [
            target(serial: "TEST1234"),
            target(id: "second", serial: "TEST1234")
        ]))
        XCTAssertFalse(GATTBatteryIdentity(id: UUID()).isCandidate(for: [target()]))
    }

    func testCharacteristicDiscoveryIsRequestedOncePerServiceUUID() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        central.events?.centralDidConnect(id)
        central.events?.peripheralDidDiscoverServices(
            id,
            serviceUUIDs: [
                GATTBatteryMonitor.batteryService,
                GATTBatteryMonitor.batteryService,
                GATTBatteryMonitor.informationService
            ],
            failed: false
        )
        XCTAssertEqual(
            central.characteristicDiscoveries,
            [GATTBatteryMonitor.batteryService, GATTBatteryMonitor.informationService]
        )
    }

    func testPeripheralRejectedByTargetChangeIsNotReconnectedImmediately() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(id: "a", serial: "A-SN"), target(id: "b", serial: "B-SN")])
        central.powerOn()
        central.completeDiscovery(for: id, serial: "A-SN", pnp: nil)
        XCTAssertTrue(central.canceledCalls.isEmpty)

        // The peripheral is still connected to macOS, but it no longer matches any target.
        monitor.updateTargets([target(id: "b", serial: "B-SN")])
        XCTAssertEqual(central.canceledCalls, [id])
        XCTAssertEqual(central.connectedCalls, [id])
    }

    func testFailedIdentityProbeIsRetriedThenSuppressed() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )
        let attempts = GATTBatteryMonitor.maxIdentityProbeAttempts

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        for attempt in 1 ... attempts {
            XCTAssertEqual(central.connectedCalls.count, attempt)
            central.completeDiscovery(for: id, serial: "MOUSE-SN", pnp: nil, serialReadFails: true)
            XCTAssertEqual(central.canceledCalls.count, attempt)
            central.events?.centralDidDisconnect(id)
            monitor.updateTargets([target(serial: "MOUSE-SN")])
        }
        XCTAssertEqual(central.connectedCalls.count, attempts)
    }

    func testAllDeviceInformationServiceInstancesAreAwaitedBeforeRelease() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        central.events?.centralDidConnect(id)
        central.events?.peripheralDidDiscoverServices(
            id,
            serviceUUIDs: [
                GATTBatteryMonitor.batteryService,
                GATTBatteryMonitor.informationService,
                GATTBatteryMonitor.informationService
            ],
            failed: false
        )
        central.events?.peripheralDidDiscoverCharacteristics(
            id,
            serviceUUID: GATTBatteryMonitor.informationService,
            characteristics: [],
            failed: false
        )
        XCTAssertTrue(central.canceledCalls.isEmpty)

        central.events?.peripheralDidDiscoverCharacteristics(
            id,
            serviceUUID: GATTBatteryMonitor.informationService,
            characteristics: [
                GATTCharacteristicDescriptor(uuid: GATTBatteryMonitor.serialNumber, canRead: true, canNotify: false)
            ],
            failed: false
        )
        XCTAssertTrue(central.canceledCalls.isEmpty)
    }

    func testRepeatedIdentityReadsAreAllAwaitedBeforeRelease() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )
        let serialCharacteristic = [
            GATTCharacteristicDescriptor(uuid: GATTBatteryMonitor.serialNumber, canRead: true, canNotify: false)
        ]

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        central.events?.centralDidConnect(id)
        central.events?.peripheralDidDiscoverServices(
            id,
            serviceUUIDs: [
                GATTBatteryMonitor.batteryService,
                GATTBatteryMonitor.informationService,
                GATTBatteryMonitor.informationService
            ],
            failed: false
        )
        for _ in 0 ..< 2 {
            central.events?.peripheralDidDiscoverCharacteristics(
                id,
                serviceUUID: GATTBatteryMonitor.informationService,
                characteristics: serialCharacteristic,
                failed: false
            )
        }
        central.events?.peripheralDidUpdateIdentityValue(
            id,
            characteristicUUID: GATTBatteryMonitor.serialNumber,
            data: nil,
            failed: true
        )
        XCTAssertTrue(central.canceledCalls.isEmpty)

        central.events?.peripheralDidUpdateIdentityValue(
            id,
            characteristicUUID: GATTBatteryMonitor.serialNumber,
            data: Data("MOUSE-SN".utf8),
            failed: false
        )
        XCTAssertTrue(central.canceledCalls.isEmpty)
    }

    func testFailedProbeStillBlocksPnPFallbackForOtherPeripherals() {
        let mouseID = UUID()
        let unknownID = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [mouseID, unknownID])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target()])
        central.powerOn()
        central.completeDiscovery(
            for: mouseID,
            serial: nil,
            pnp: Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        )
        central.completeDiscovery(for: unknownID, serial: "UNKNOWN-SN", pnp: nil, serialReadFails: true)
        XCTAssertEqual(Set(central.canceledCalls), [unknownID, mouseID])
        central.events?.centralDidDisconnect(unknownID)
        central.events?.centralDidDisconnect(mouseID)

        monitor.updateTargets([target()])
        XCTAssertTrue(central.batteryReads.isEmpty)
    }

    func testAmbiguousPnPPeersAreReleasedUntilTheAmbiguityIsResolved() {
        let firstID = UUID()
        let secondID = UUID()
        let pnp = Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        let central = MockGATTBatteryCentral(connectedIDs: [firstID, secondID])
        var published = [[GATTBatteryMonitor.Value]]()
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { published.append($0) }
        )

        monitor.updateTargets([target()])
        central.powerOn()
        central.completeDiscovery(for: firstID, serial: nil, pnp: pnp)
        XCTAssertTrue(central.canceledCalls.isEmpty)
        central.completeDiscovery(for: secondID, serial: nil, pnp: pnp)

        // Both match the same mouse by VID/PID, so neither battery can be read.
        XCTAssertEqual(Set(central.canceledCalls), [firstID, secondID])
        XCTAssertTrue(central.batteryReads.isEmpty)
        central.events?.centralDidDisconnect(firstID)
        central.events?.centralDidDisconnect(secondID)

        // Refreshes do not probe them again while both stay connected to macOS.
        monitor.updateTargets([target()])
        monitor.updateTargets([target()])
        XCTAssertEqual(central.connectedCalls, [firstID, secondID])

        // Once one disconnects from macOS, the other is probed again and read.
        central.connectedIDs = [firstID]
        monitor.updateTargets([target()])
        XCTAssertEqual(central.connectedCalls, [firstID, secondID, firstID])
        central.completeDiscovery(for: firstID, serial: nil, pnp: pnp)
        XCTAssertEqual(central.batteryReads, [firstID])
        central.events?.peripheralDidUpdateBatteryValue(
            firstID,
            data: Data([70]),
            failed: false,
            errorDescription: "nil"
        )
        XCTAssertEqual(published.last, [GATTBatteryMonitor.Value(targetID: "mouse", level: 70)])
    }

    func testEarlierFailedProbeDoesNotBlockReleasedPeerOnceResolved() {
        let firstID = UUID()
        let secondID = UUID()
        let pnp = Data([2, 0x6D, 0x04, 0x35, 0xB0, 9, 0])
        let central = MockGATTBatteryCentral(connectedIDs: [firstID])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target()])
        central.powerOn()
        central.completeDiscovery(for: firstID, serial: "MOUSE-SN", pnp: nil, serialReadFails: true)
        XCTAssertEqual(central.canceledCalls, [firstID])
        central.events?.centralDidDisconnect(firstID)

        // The retry succeeds, but the peer is ambiguous with a second peripheral.
        central.connectedIDs = [firstID, secondID]
        monitor.updateTargets([target()])
        central.completeDiscovery(for: firstID, serial: nil, pnp: pnp)
        central.completeDiscovery(for: secondID, serial: nil, pnp: pnp)
        XCTAssertEqual(Set(central.canceledCalls), [firstID, secondID])
        central.events?.centralDidDisconnect(firstID)
        central.events?.centralDidDisconnect(secondID)

        // The earlier failure no longer counts once the second peripheral leaves.
        central.connectedIDs = [firstID]
        monitor.updateTargets([target()])
        XCTAssertEqual(central.connectedCalls.filter { $0 == firstID }.count, 3)
        central.completeDiscovery(for: firstID, serial: nil, pnp: pnp)
        XCTAssertEqual(central.batteryReads, [firstID])
    }

    func testFailedProbeIsNotRetriedBeforeItsDisconnectCallback() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        central.powerOn()
        central.completeDiscovery(for: id, serial: "MOUSE-SN", pnp: nil, serialReadFails: true)
        XCTAssertEqual(central.canceledCalls, [id])

        monitor.updateTargets([target(serial: "MOUSE-SN")])
        XCTAssertEqual(central.connectedCalls, [id])

        central.events?.centralDidDisconnect(id)
        monitor.updateTargets([target(serial: "MOUSE-SN")])
        XCTAssertEqual(central.connectedCalls, [id, id])

        // The retry is not removed by a late callback for the earlier connection.
        central.completeDiscovery(for: id, serial: "MOUSE-SN", pnp: nil)
        XCTAssertEqual(central.batteryReads, [id])
    }

    func testTargetChangeDoesNotReconnectBeforeTheDisconnectCallback() {
        let id = UUID()
        let central = MockGATTBatteryCentral(connectedIDs: [id])
        let monitor = GATTBatteryMonitor(
            centralFactory: { events in
                central.events = events
                return central
            },
            onChange: { _ in }
        )

        monitor.updateTargets([target(id: "a", serial: "A-SN")])
        central.powerOn()
        central.completeDiscovery(for: id, serial: "A-SN", pnp: nil)
        XCTAssertTrue(central.canceledCalls.isEmpty)

        // A new target set clears earlier decisions, but not a pending cancellation.
        monitor.updateTargets([target(id: "b", serial: "A-SN")])
        XCTAssertEqual(central.canceledCalls, [id])
        XCTAssertEqual(central.connectedCalls, [id])

        central.events?.centralDidDisconnect(id)
        monitor.updateTargets([target(id: "b", serial: "A-SN")])
        XCTAssertEqual(central.connectedCalls, [id, id])
    }

    private func target(id: String = "mouse", serial: String? = nil, product: Int = 45_109) -> GATTBatteryTarget {
        GATTBatteryTarget(
            id: id,
            generation: 1,
            name: "Mouse",
            serialNumber: serial,
            vendorID: 1133,
            productID: product
        )
    }

    private func match(_ peer: GATTBatteryIdentity, targets: [GATTBatteryTarget], complete: Bool = true) -> String? {
        GATTBatteryIdentity.matchedTarget(for: peer, peers: [peer], targets: targets, discoveryComplete: complete)
    }
}

private final class MockGATTBatteryCentral: GATTBatteryCentral {
    weak var events: GATTBatteryCentralEvents?
    var isPoweredOn = false
    var connectedIDs: [UUID]
    private(set) var connectedCalls = [UUID]()
    private(set) var canceledCalls = [UUID]()
    private(set) var batteryReads = [UUID]()
    private(set) var batterySubscriptions = [UUID]()
    private(set) var characteristicDiscoveries = [CBUUID]()

    init(connectedIDs: [UUID]) {
        self.connectedIDs = connectedIDs
    }

    func powerOn() {
        isPoweredOn = true
        events?.centralDidUpdateState(poweredOn: true, rawState: 5)
    }

    func connectedPeripheralIDs(withServices _: [CBUUID]) -> [UUID] {
        isPoweredOn ? connectedIDs : []
    }

    func connect(_ id: UUID) {
        connectedCalls.append(id)
    }

    func cancelConnection(_ id: UUID) {
        canceledCalls.append(id)
    }

    func discoverServices(_: [CBUUID], for _: UUID) {}

    func discoverCharacteristics(_: [CBUUID], for serviceUUID: CBUUID, on _: UUID) {
        characteristicDiscoveries.append(serviceUUID)
    }

    func readBatteryValue(for id: UUID) {
        batteryReads.append(id)
    }

    func setBatteryNotifyValue(_ enabled: Bool, for id: UUID) {
        if enabled {
            batterySubscriptions.append(id)
        }
    }

    func readIdentityValue(for _: CBUUID, on _: UUID) {}

    func resetPeripheralState(for _: UUID) {}

    func invalidate() {
        isPoweredOn = false
    }

    func completeDiscovery(for id: UUID, serial: String?, pnp: Data?, serialReadFails: Bool = false) {
        events?.centralDidConnect(id)
        events?.peripheralDidDiscoverServices(
            id,
            serviceUUIDs: [GATTBatteryMonitor.batteryService, GATTBatteryMonitor.informationService],
            failed: false
        )
        events?.peripheralDidDiscoverCharacteristics(
            id,
            serviceUUID: GATTBatteryMonitor.batteryService,
            characteristics: [
                GATTCharacteristicDescriptor(uuid: GATTBatteryMonitor.batteryLevel, canRead: true, canNotify: true)
            ],
            failed: false
        )
        var infoCharacteristics = [GATTCharacteristicDescriptor]()
        if serial != nil {
            infoCharacteristics.append(
                GATTCharacteristicDescriptor(uuid: GATTBatteryMonitor.serialNumber, canRead: true, canNotify: false)
            )
        }
        if pnp != nil {
            infoCharacteristics.append(
                GATTCharacteristicDescriptor(uuid: GATTBatteryMonitor.pnpID, canRead: true, canNotify: false)
            )
        }
        events?.peripheralDidDiscoverCharacteristics(
            id,
            serviceUUID: GATTBatteryMonitor.informationService,
            characteristics: infoCharacteristics,
            failed: false
        )
        if let serial {
            events?.peripheralDidUpdateIdentityValue(
                id,
                characteristicUUID: GATTBatteryMonitor.serialNumber,
                data: serialReadFails ? nil : Data(serial.utf8),
                failed: serialReadFails
            )
        }
        if let pnp {
            events?.peripheralDidUpdateIdentityValue(
                id,
                characteristicUUID: GATTBatteryMonitor.pnpID,
                data: pnp,
                failed: false
            )
        }
    }
}
