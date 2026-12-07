// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreBluetooth
import Foundation

struct GATTCharacteristicDescriptor: Equatable {
    let uuid: CBUUID
    let canRead: Bool
    let canNotify: Bool
}

protocol GATTBatteryCentralEvents: AnyObject {
    func centralDidUpdateState(poweredOn: Bool, rawState: Int)
    func centralDidConnect(_ id: UUID)
    func centralDidFailToConnect(_ id: UUID, errorDescription: String)
    func centralDidDisconnect(_ id: UUID)
    func peripheralDidDiscoverServices(_ id: UUID, serviceUUIDs: [CBUUID], failed: Bool)
    func peripheralDidDiscoverCharacteristics(
        _ id: UUID,
        serviceUUID: CBUUID,
        characteristics: [GATTCharacteristicDescriptor],
        failed: Bool
    )
    func peripheralDidUpdateBatteryValue(_ id: UUID, data: Data?, failed: Bool, errorDescription: String)
    func peripheralDidUpdateIdentityValue(_ id: UUID, characteristicUUID: CBUUID, data: Data?, failed: Bool)
    func peripheralDidUpdateBatteryNotificationState(
        _ id: UUID,
        isNotifying: Bool,
        failed: Bool,
        errorDescription: String
    )
    func peripheralDidModifyServices(_ id: UUID, serviceUUIDs: [CBUUID])
}

protocol GATTBatteryCentral: AnyObject {
    var isPoweredOn: Bool { get }
    func connectedPeripheralIDs(withServices serviceUUIDs: [CBUUID]) -> [UUID]
    func connect(_ id: UUID)
    func cancelConnection(_ id: UUID)
    func discoverServices(_ serviceUUIDs: [CBUUID], for id: UUID)
    func discoverCharacteristics(_ characteristicUUIDs: [CBUUID], for serviceUUID: CBUUID, on id: UUID)
    func readBatteryValue(for id: UUID)
    func setBatteryNotifyValue(_ enabled: Bool, for id: UUID)
    func readIdentityValue(for characteristicUUID: CBUUID, on id: UUID)
    func resetPeripheralState(for id: UUID)
    func invalidate()
}

/// Main-queue CoreBluetooth adapter. Only attaches to peripherals that are
/// already connected to macOS; it never scans for or reconnects sleeping mice.
final class GATTBatteryMonitor: GATTBatteryCentralEvents {
    struct Value: Equatable {
        let targetID: String
        let level: Int
    }

    private final class Peer {
        var identity: GATTBatteryIdentity
        var state = GATTBatteryState()
        var battery: GATTCharacteristicDescriptor?
        var pendingIdentityServices = 1
        var identityReads = [CBUUID: Int]()
        var identityProbeFailed = false
        var targetID: String?

        init(_ id: UUID) {
            identity = GATTBatteryIdentity(id: id)
        }
    }

    static let batteryService = CBUUID(string: "180F")
    static let batteryLevel = CBUUID(string: "2A19")
    static let informationService = CBUUID(string: "180A")
    static let serialNumber = CBUUID(string: "2A25")
    static let pnpID = CBUUID(string: "2A50")
    /// A failed Device Information probe is retried on later refreshes this
    /// many times in total before the peer is treated as a non-match.
    static let maxIdentityProbeAttempts = 3

    private let centralFactory: (GATTBatteryCentralEvents) -> GATTBatteryCentral
    private var central: GATTBatteryCentral?
    private var peers = [UUID: Peer]()
    private var attempted = Set<UUID>()
    /// Peers whose probe connection was released while they stay connected to
    /// macOS. Non-candidates stay suppressed; ambiguous candidates are probed
    /// again once the ambiguity is resolved.
    private var releasedIdentities = [UUID: GATTBatteryIdentity]()
    /// Peers whose connection was cancelled and whose disconnect callback has
    /// not arrived yet. A late callback would otherwise remove a new probe.
    private var canceling = Set<UUID>()
    /// Failed probes keep their partial identity so they still count as
    /// ambiguity evidence while the peripheral remains system-connected.
    private var identityProbeFailures = [UUID: (count: Int, identity: GATTBatteryIdentity)]()
    private var targets = [GATTBatteryTarget]()
    private var lastValues = [Value]()
    private let onChange: ([Value]) -> Void
    private let diagnostic: (String) -> Void

    init(
        centralFactory: @escaping (GATTBatteryCentralEvents) -> GATTBatteryCentral = {
            CoreBluetoothGATTBatteryCentral(events: $0)
        },
        onChange: @escaping ([Value]) -> Void,
        diagnostic: @escaping (String) -> Void = { _ in }
    ) {
        self.centralFactory = centralFactory
        self.onChange = onChange
        self.diagnostic = diagnostic
    }

    func updateTargets(_ targets: [GATTBatteryTarget]) {
        if targets != self.targets {
            attempted.removeAll()
            releasedIdentities.removeAll()
            identityProbeFailures.removeAll()
        }
        self.targets = targets
        guard !targets.isEmpty else {
            stop()
            return
        }
        let validIDs = Set(targets.map(\.id))
        for (id, peer) in Array(peers) {
            if releaseIfUnmatched(id, peer) {
                continue
            }
            if peer.targetID.map({ !validIDs.contains($0) }) == true {
                retire(id, cancel: true, shouldPublish: false)
            }
        }
        if central == nil {
            central = centralFactory(self)
        } else {
            attachConnectedPeripherals()
            publish()
        }
    }

    func stop() {
        let previous = central
        for id in Array(peers.keys) {
            retire(id, cancel: true, shouldPublish: false)
        }
        central = nil
        previous?.invalidate()
        peers.removeAll()
        attempted.removeAll()
        releasedIdentities.removeAll()
        canceling.removeAll()
        identityProbeFailures.removeAll()
        targets.removeAll()
        lastValues = []
        onChange([])
    }

    func centralDidUpdateState(poweredOn: Bool, rawState: Int) {
        guard central != nil else {
            return
        }
        diagnostic("Bluetooth state=\(rawState)")
        guard poweredOn else {
            for peer in peers.values {
                peer.state.stop()
            }
            peers.removeAll()
            attempted.removeAll()
            releasedIdentities.removeAll()
            canceling.removeAll()
            identityProbeFailures.removeAll()
            publish()
            return
        }
        attachConnectedPeripherals()
    }

    func centralDidConnect(_ id: UUID) {
        guard current(id) != nil else {
            return
        }
        central?.discoverServices([Self.batteryService, Self.informationService], for: id)
    }

    func centralDidFailToConnect(_ id: UUID, errorDescription: String) {
        guard central != nil else {
            return
        }
        diagnostic("Bluetooth connection failed: \(errorDescription)")
        canceling.remove(id)
        retire(id, cancel: false)
    }

    func centralDidDisconnect(_ id: UUID) {
        guard central != nil else {
            return
        }
        canceling.remove(id)
        if releasedIdentities[id] == nil {
            attempted.remove(id)
        }
        retire(id, cancel: false)
    }

    func peripheralDidDiscoverServices(_ id: UUID, serviceUUIDs: [CBUUID], failed: Bool) {
        guard let peer = current(id) else {
            return
        }
        guard !failed else {
            retire(id, cancel: true)
            return
        }
        peer.pendingIdentityServices = serviceUUIDs.filter { $0 == Self.informationService }.count
        guard serviceUUIDs.contains(Self.batteryService) else {
            releasedIdentities[id] = peer.identity
            retire(id, cancel: true)
            return
        }
        // A peripheral may expose several instances of a service; the adapter
        // visits all of them, so request each UUID only once.
        var requested = Set<CBUUID>()
        for serviceUUID in serviceUUIDs where requested.insert(serviceUUID).inserted {
            if serviceUUID == Self.batteryService {
                central?.discoverCharacteristics([Self.batteryLevel], for: serviceUUID, on: id)
            } else if serviceUUID == Self.informationService {
                central?.discoverCharacteristics([Self.serialNumber, Self.pnpID], for: serviceUUID, on: id)
            }
        }
        publish()
    }

    func peripheralDidDiscoverCharacteristics(
        _ id: UUID,
        serviceUUID: CBUUID,
        characteristics: [GATTCharacteristicDescriptor],
        failed: Bool
    ) {
        guard let peer = current(id) else {
            return
        }
        if serviceUUID == Self.informationService {
            peer.pendingIdentityServices = max(0, peer.pendingIdentityServices - 1)
            if failed {
                peer.identityProbeFailed = true
            }
            for characteristic in characteristics where !failed && characteristic.canRead {
                peer.identityReads[characteristic.uuid, default: 0] += 1
                central?.readIdentityValue(for: characteristic.uuid, on: id)
            }
            publish()
        } else if serviceUUID == Self.batteryService, !failed,
                  let characteristic = characteristics.first(where: { $0.uuid == Self.batteryLevel }) {
            peer.battery = characteristic
            publish()
        }
    }

    func peripheralDidUpdateBatteryValue(_ id: UUID, data: Data?, failed: Bool, errorDescription: String) {
        guard let peer = current(id), peer.battery != nil else {
            return
        }
        let initial = peer.state.phase == .reading
        let actions = peer.state.receive(failed ? nil : data)
        diagnostic(
            "GATT \(initial ? "initial read" : "notification") \(id): \(String(describing: peer.state.level)) error=\(errorDescription)"
        )
        perform(actions, for: id, on: peer)
        publish()
    }

    func peripheralDidUpdateIdentityValue(_ id: UUID, characteristicUUID: CBUUID, data: Data?, failed: Bool) {
        guard let peer = current(id) else {
            return
        }
        if let outstanding = peer.identityReads[characteristicUUID] {
            peer.identityReads[characteristicUUID] = outstanding > 1 ? outstanding - 1 : nil
            if !failed, let data {
                if characteristicUUID == Self.serialNumber {
                    peer.identity.serialNumber = String(data: data, encoding: .utf8)
                } else if characteristicUUID == Self.pnpID {
                    peer.identity.setPnPID(data)
                }
            } else {
                peer.identityProbeFailed = true
            }
        }
        publish()
    }

    func peripheralDidUpdateBatteryNotificationState(
        _ id: UUID,
        isNotifying: Bool,
        failed: Bool,
        errorDescription: String
    ) {
        guard let peer = current(id), peer.battery != nil else {
            return
        }
        peer.state.notificationStateChanged(enabled: !failed && isNotifying)
        diagnostic("GATT subscription \(id): \(isNotifying) error=\(errorDescription)")
    }

    func peripheralDidModifyServices(_ id: UUID, serviceUUIDs: [CBUUID]) {
        guard let peer = current(id), serviceUUIDs.contains(where: {
            $0 == Self.batteryService || $0 == Self.informationService
        }) else {
            return
        }
        peer.state = GATTBatteryState()
        peer.battery = nil
        peer.identity = GATTBatteryIdentity(id: id)
        peer.pendingIdentityServices = 1
        peer.identityReads.removeAll()
        peer.identityProbeFailed = false
        central?.resetPeripheralState(for: id)
        central?.discoverServices([Self.batteryService, Self.informationService], for: id)
        publish()
    }

    private func attachConnectedPeripherals() {
        guard let central, central.isPoweredOn, !targets.isEmpty else {
            return
        }
        let connected = central.connectedPeripheralIDs(withServices: [Self.batteryService])
        let connectedIDs = Set(connected)
        identityProbeFailures = identityProbeFailures.filter { connectedIDs.contains($0.key) }
        canceling.formIntersection(connectedIDs)
        let disconnectedReleased = Set(releasedIdentities.keys).subtracting(connectedIDs)
        for id in disconnectedReleased {
            releasedIdentities.removeValue(forKey: id)
            attempted.remove(id)
        }
        attempted.formIntersection(connectedIDs.union(peers.keys))
        for id in connected {
            guard peers[id] == nil, releasedIdentities[id] == nil, !canceling.contains(id),
                  attempted.insert(id).inserted else {
                continue
            }
            peers[id] = Peer(id)
            central.connect(id)
        }
        for id in resolvedReleasedPeers() {
            releasedIdentities.removeValue(forKey: id)
            attempted.insert(id)
            peers[id] = Peer(id)
            central.connect(id)
        }
        if !disconnectedReleased.isEmpty {
            publish()
        }
    }

    /// Released candidates that would now match exactly one target, for
    /// example after the peripheral that made them ambiguous disconnected.
    /// Waits until no probe is in flight, as a new peer may be ambiguous too.
    private func resolvedReleasedPeers() -> [UUID] {
        guard peers.values.allSatisfy({ $0.pendingIdentityServices == 0 && $0.identityReads.isEmpty }) else {
            return []
        }
        let identities = knownIdentities()
        return releasedIdentities.compactMap { id, identity in
            guard !canceling.contains(id), identity.isCandidate(for: targets),
                  GATTBatteryIdentity.matchedTarget(
                      for: identity,
                      peers: identities,
                      targets: targets,
                      discoveryComplete: true
                  ) != nil else {
                return nil
            }
            return id
        }
    }

    private func knownIdentities() -> [GATTBatteryIdentity] {
        let failedIdentities = identityProbeFailures
            .filter { peers[$0.key] == nil && releasedIdentities[$0.key] == nil }
            .map(\.value.identity)
        return Array(peers.values.map(\.identity)) + Array(releasedIdentities.values) + failedIdentities
    }

    private func perform(_ actions: [GATTBatteryState.Action], for id: UUID, on peer: Peer) {
        guard peer.battery != nil else {
            return
        }
        for action in actions {
            switch action {
            case .read:
                central?.readBatteryValue(for: id)
            case .subscribe:
                central?.setBatteryNotifyValue(true, for: id)
            }
        }
    }

    private func current(_ id: UUID) -> Peer? {
        guard central?.isPoweredOn == true else {
            return nil
        }
        return peers[id]
    }

    private func retire(_ id: UUID, cancel: Bool, shouldPublish: Bool = true) {
        guard let peer = peers.removeValue(forKey: id) else {
            return
        }
        peer.state.stop()
        if cancel {
            canceling.insert(id)
            central?.cancelConnection(id)
        }
        if shouldPublish {
            publish()
        }
    }

    /// Cancels the connection of a peer whose identity probe finished without it
    /// being able to match exactly one target. A completed non-match is
    /// remembered until macOS reports it disconnected. A failed probe is
    /// instead retried, after its disconnect callback, on a later refresh, up to
    /// `maxIdentityProbeAttempts`.
    @discardableResult
    private func releaseIfUnmatched(_ id: UUID, _ peer: Peer) -> Bool {
        guard peer.pendingIdentityServices == 0, peer.identityReads.isEmpty,
              !peer.identity.isCandidate(for: targets) else {
            return false
        }
        let failures = (identityProbeFailures[id]?.count ?? 0) + 1
        if peer.identityProbeFailed, failures < Self.maxIdentityProbeAttempts {
            identityProbeFailures[id] = (failures, peer.identity)
        } else {
            identityProbeFailures.removeValue(forKey: id)
            releasedIdentities[id] = peer.identity
        }
        retire(id, cancel: true, shouldPublish: false)
        return true
    }

    private func publish() {
        for (id, peer) in Array(peers) {
            releaseIfUnmatched(id, peer)
        }
        let identities = knownIdentities()
        let complete = peers.values.allSatisfy { $0.pendingIdentityServices == 0 && $0.identityReads.isEmpty }
        let values = peers.compactMap { id, peer -> Value? in
            peer.targetID = GATTBatteryIdentity.matchedTarget(
                for: peer.identity,
                peers: identities,
                targets: targets,
                discoveryComplete: complete
            )
            guard let targetID = peer.targetID else {
                return nil
            }
            // Only subscribe after matching a connected input device.
            if let characteristic = peer.battery, peer.state.phase == .idle,
               peer.pendingIdentityServices == 0, peer.identityReads.isEmpty {
                perform(
                    peer.state.start(canRead: characteristic.canRead, canNotify: characteristic.canNotify),
                    for: id,
                    on: peer
                )
            }
            guard let level = peer.state.level else {
                return nil
            }
            return Value(targetID: targetID, level: level)
        }
        .sorted { $0.targetID < $1.targetID }
        // A candidate that stays ambiguous once every probe finished cannot be
        // read, so release it until the ambiguity is resolved.
        if complete {
            for (id, peer) in Array(peers) where peer.targetID == nil {
                releasedIdentities[id] = peer.identity
                retire(id, cancel: true, shouldPublish: false)
            }
        }
        guard values != lastValues else {
            return
        }
        lastValues = values
        onChange(values)
    }
}

private final class CoreBluetoothGATTBatteryCentral: NSObject,
    GATTBatteryCentral,
    CBCentralManagerDelegate,
    CBPeripheralDelegate {
    private weak var events: GATTBatteryCentralEvents?
    private var manager: CBCentralManager?
    private var candidates = [UUID: CBPeripheral]()
    private var activePeripherals = [UUID: CBPeripheral]()
    private var batteryCharacteristics = [UUID: CBCharacteristic]()
    private var identityCharacteristics = [UUID: [CBUUID: CBCharacteristic]]()

    init(events: GATTBatteryCentralEvents) {
        self.events = events
        super.init()
        manager = CBCentralManager(
            delegate: self,
            queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
    }

    var isPoweredOn: Bool {
        manager?.state == .poweredOn
    }

    func connectedPeripheralIDs(withServices serviceUUIDs: [CBUUID]) -> [UUID] {
        guard let manager, manager.state == .poweredOn else {
            candidates.removeAll()
            return []
        }
        let connected = manager.retrieveConnectedPeripherals(withServices: serviceUUIDs)
        candidates = Dictionary(connected.map { ($0.identifier, $0) }) { first, _ in first }
        return connected.map(\.identifier)
    }

    func connect(_ id: UUID) {
        guard let manager, let peripheral = activePeripherals[id] ?? candidates[id] else {
            return
        }
        activePeripherals[id] = peripheral
        peripheral.delegate = self
        manager.connect(peripheral)
    }

    func cancelConnection(_ id: UUID) {
        candidates.removeValue(forKey: id)
        batteryCharacteristics.removeValue(forKey: id)
        identityCharacteristics.removeValue(forKey: id)
        guard let peripheral = activePeripherals.removeValue(forKey: id) else {
            return
        }
        peripheral.delegate = nil
        manager?.cancelPeripheralConnection(peripheral)
    }

    func discoverServices(_ serviceUUIDs: [CBUUID], for id: UUID) {
        activePeripherals[id]?.discoverServices(serviceUUIDs)
    }

    func discoverCharacteristics(_ characteristicUUIDs: [CBUUID], for serviceUUID: CBUUID, on id: UUID) {
        guard let services = activePeripherals[id]?.services else {
            return
        }
        for service in services where service.uuid == serviceUUID {
            activePeripherals[id]?.discoverCharacteristics(characteristicUUIDs, for: service)
        }
    }

    func readBatteryValue(for id: UUID) {
        guard let peripheral = activePeripherals[id], let characteristic = batteryCharacteristics[id] else {
            return
        }
        peripheral.readValue(for: characteristic)
    }

    func setBatteryNotifyValue(_ enabled: Bool, for id: UUID) {
        guard let peripheral = activePeripherals[id], let characteristic = batteryCharacteristics[id] else {
            return
        }
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    func readIdentityValue(for characteristicUUID: CBUUID, on id: UUID) {
        guard let peripheral = activePeripherals[id],
              let characteristic = identityCharacteristics[id]?[characteristicUUID] else {
            return
        }
        peripheral.readValue(for: characteristic)
    }

    func resetPeripheralState(for id: UUID) {
        batteryCharacteristics.removeValue(forKey: id)
        identityCharacteristics.removeValue(forKey: id)
    }

    func invalidate() {
        let previous = manager
        manager = nil
        previous?.delegate = nil
        for peripheral in activePeripherals.values {
            peripheral.delegate = nil
        }
        candidates.removeAll()
        activePeripherals.removeAll()
        batteryCharacteristics.removeAll()
        identityCharacteristics.removeAll()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === manager else {
            return
        }
        if central.state != .poweredOn {
            for peripheral in activePeripherals.values {
                peripheral.delegate = nil
            }
            candidates.removeAll()
            activePeripherals.removeAll()
            batteryCharacteristics.removeAll()
            identityCharacteristics.removeAll()
        }
        events?.centralDidUpdateState(poweredOn: central.state == .poweredOn, rawState: central.state.rawValue)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === manager, activePeripherals[peripheral.identifier] === peripheral else {
            return
        }
        events?.centralDidConnect(peripheral.identifier)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === manager else {
            return
        }
        let id = peripheral.identifier
        activePeripherals.removeValue(forKey: id)?.delegate = nil
        batteryCharacteristics.removeValue(forKey: id)
        identityCharacteristics.removeValue(forKey: id)
        events?.centralDidFailToConnect(id, errorDescription: String(describing: error))
    }

    func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error _: Error?
    ) {
        guard central === manager else {
            return
        }
        let id = peripheral.identifier
        activePeripherals.removeValue(forKey: id)?.delegate = nil
        batteryCharacteristics.removeValue(forKey: id)
        identityCharacteristics.removeValue(forKey: id)
        events?.centralDidDisconnect(id)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let id = peripheral.identifier
        guard activePeripherals[id] === peripheral else {
            return
        }
        let serviceUUIDs = (peripheral.services ?? []).map(\.uuid)
        events?.peripheralDidDiscoverServices(id, serviceUUIDs: serviceUUIDs, failed: error != nil)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        let id = peripheral.identifier
        guard activePeripherals[id] === peripheral else {
            return
        }
        let characteristics = service.characteristics ?? []
        if service.uuid == GATTBatteryMonitor.informationService, error == nil {
            var map = identityCharacteristics[id] ?? [:]
            for characteristic in characteristics {
                map[characteristic.uuid] = characteristic
            }
            identityCharacteristics[id] = map
        } else if service.uuid == GATTBatteryMonitor.batteryService, error == nil,
                  let characteristic = characteristics.first(where: { $0.uuid == GATTBatteryMonitor.batteryLevel }) {
            batteryCharacteristics[id] = characteristic
        }
        let descriptors = characteristics.map {
            GATTCharacteristicDescriptor(
                uuid: $0.uuid,
                canRead: $0.properties.contains(.read),
                canNotify: $0.properties.contains(.notify) || $0.properties.contains(.indicate)
            )
        }
        events?.peripheralDidDiscoverCharacteristics(
            id,
            serviceUUID: service.uuid,
            characteristics: descriptors,
            failed: error != nil
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        let id = peripheral.identifier
        guard activePeripherals[id] === peripheral else {
            return
        }
        if characteristic === batteryCharacteristics[id] {
            events?.peripheralDidUpdateBatteryValue(
                id,
                data: characteristic.value,
                failed: error != nil,
                errorDescription: String(describing: error)
            )
        } else {
            events?.peripheralDidUpdateIdentityValue(
                id,
                characteristicUUID: characteristic.uuid,
                data: characteristic.value,
                failed: error != nil
            )
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let id = peripheral.identifier
        guard activePeripherals[id] === peripheral, characteristic === batteryCharacteristics[id] else {
            return
        }
        events?.peripheralDidUpdateBatteryNotificationState(
            id,
            isNotifying: characteristic.isNotifying,
            failed: error != nil,
            errorDescription: String(describing: error)
        )
    }

    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        let id = peripheral.identifier
        guard activePeripherals[id] === peripheral else {
            return
        }
        events?.peripheralDidModifyServices(id, serviceUUIDs: invalidatedServices.map(\.uuid))
    }
}
