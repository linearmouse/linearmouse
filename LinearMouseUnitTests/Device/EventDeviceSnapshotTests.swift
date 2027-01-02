// MIT License
// Copyright (c) 2021-2026 LinearMouse

import CoreGraphics
import Foundation
@testable import LinearMouse
import XCTest

final class EventDeviceSnapshotTests: XCTestCase {
    private final class TestDevice {
        let senderID: UInt64
        let onDeinit: () -> Void

        init(senderID: UInt64, onDeinit: @escaping () -> Void = {}) {
            self.senderID = senderID
            self.onDeinit = onDeinit
        }

        deinit {
            onDeinit()
        }
    }

    func testMatchingSenderTakesPrecedenceOverLastActiveDevice() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let matching = TestDevice(senderID: 7)
        let fallback = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: matching, 8: fallback])
        snapshot.setLastActiveDevice(fallback)

        XCTAssertIdentical(snapshot.device(for: 7), matching)
        XCTAssertIdentical(snapshot.device(for: 8), fallback)
        XCTAssertIdentical(snapshot.device(for: 9), fallback)
        XCTAssertIdentical(snapshot.device(for: nil), fallback)
    }

    func testStrictLookupNeverBorrowsAnotherDevicesSettings() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let mouse = TestDevice(senderID: 7)
        snapshot.replaceDevices([7: mouse])
        snapshot.setLastActiveDevice(mouse)
        XCTAssertIdentical(snapshot.identifiedDevice(for: 7), mouse)
        XCTAssertNil(snapshot.identifiedDevice(for: 8))
        snapshot.replaceDevices([:])
        XCTAssertNil(snapshot.identifiedDevice(for: 7))
    }

    func testUnidentifiedDragBelongsToTheDeviceThatPressedTheButton() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 1, phase: .dragged), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .released), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
    }

    func testMouseDragStaysOnTheMouseAfterTheTrackpadBecomesActive() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])

        XCTAssertIdentical(snapshot.device(for: 8, button: 0, phase: .pressed), mouse)
        snapshot.setLastActiveDevice(trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
        XCTAssertIdentical(snapshot.device(for: 8, button: 0, phase: .released), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
    }

    func testUnidentifiedPressForgetsThePreviousOwner() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .pressed), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
    }

    func testUnknownNonNilSenderNeitherBorrowsNorClobbersOwner() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)

        XCTAssertIdentical(snapshot.device(for: 99, button: 0, phase: .pressed), mouse)
        XCTAssertIdentical(snapshot.device(for: 99, button: 0, phase: .dragged), mouse)
        XCTAssertIdentical(snapshot.device(for: 99, button: 0, phase: .released), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
    }

    func testReadOnlyLookupDoesNotClobberPressedDeviceOwner() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(
            snapshot.device(for: 8, button: 0, phase: .pressed, mutatingPressedDevices: false),
            mouse
        )
        XCTAssertIdentical(
            snapshot.device(for: nil, button: 0, phase: .pressed, mutatingPressedDevices: false),
            mouse
        )
        XCTAssertIdentical(
            snapshot.device(for: nil, button: 0, phase: .released, mutatingPressedDevices: false),
            trackpad
        )
        XCTAssertIdentical(
            snapshot.device(for: 7, button: 0, phase: .released, mutatingPressedDevices: false),
            trackpad
        )
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
    }

    func testResetPressedDevicesClearsActiveOwners() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: 8, button: 1, phase: .pressed), mouse)
        snapshot.resetPressedDevices()
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
        snapshot.setLastActiveDevice(trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 1, phase: .dragged), trackpad)
    }

    func testSecondIdentifiedPressReplacesOwnerAndOtherReleasePreservesIt() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(trackpad)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: 8, button: 0, phase: .pressed), mouse)
        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .released), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
        XCTAssertIdentical(snapshot.device(for: 8, button: 0, phase: .released), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
    }

    func testSimultaneousButtonsTrackOwnersIndependently() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(trackpad)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: 8, button: 1, phase: .pressed), mouse)
        XCTAssertIdentical(snapshot.device(for: 8, button: 2, phase: .pressed), mouse)

        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 1, phase: .dragged), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 2, phase: .dragged), mouse)

        XCTAssertIdentical(snapshot.device(for: nil, button: 1, phase: .released), mouse)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 1, phase: .dragged), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 2, phase: .dragged), mouse)

        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .released), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 2, phase: .dragged), mouse)
    }

    func testReplacedOrRemovedDeviceIsPrunedFromPressedDevices() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let replacementTrackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), trackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), trackpad)
        // Even while `trackpad` stays strongly retained, replacing it removes it from pressedDevices.
        snapshot.replaceDevices([7: replacementTrackpad, 8: mouse])
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)

        XCTAssertIdentical(snapshot.device(for: 7, button: 0, phase: .pressed), replacementTrackpad)
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), replacementTrackpad)
        snapshot.replaceDevices([8: mouse])
        XCTAssertIdentical(snapshot.device(for: nil, button: 0, phase: .dragged), mouse)
    }

    func testPressedDevicesDoNotKeepRemovedDeviceAlive() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        snapshot.replaceDevices([7: TestDevice(senderID: 7)])
        let weakDevice = WeakRef<TestDevice>()
        weakDevice.value = snapshot.device(for: 7, button: 0, phase: .pressed)

        XCTAssertNotNil(weakDevice.value)
        snapshot.replaceDevices([:])

        XCTAssertNil(weakDevice.value)
        XCTAssertNil(snapshot.device(for: nil, button: 0, phase: .dragged))
    }

    func testButtonEventMappingUsesEventTypeForLeftAndRightButtons() throws {
        let leftCases: [(CGEventType, EventDeviceButtonPhase)] = [
            (.leftMouseDown, .pressed),
            (.leftMouseDragged, .dragged),
            (.leftMouseUp, .released)
        ]
        for (type, expectedPhase) in leftCases {
            let event = try XCTUnwrap(CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: .zero,
                mouseButton: .right
            ))
            let mapped = try XCTUnwrap(DeviceManager.buttonEvent(for: event))
            XCTAssertEqual(mapped.button, 0)
            XCTAssertEqual(mapped.phase, expectedPhase)
        }

        let rightCases: [(CGEventType, EventDeviceButtonPhase)] = [
            (.rightMouseDown, .pressed),
            (.rightMouseDragged, .dragged),
            (.rightMouseUp, .released)
        ]
        for (type, expectedPhase) in rightCases {
            let event = try XCTUnwrap(CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: .zero,
                mouseButton: .left
            ))
            event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            let mapped = try XCTUnwrap(DeviceManager.buttonEvent(for: event))
            XCTAssertEqual(mapped.button, 1)
            XCTAssertEqual(mapped.phase, expectedPhase)
        }

        let otherCases: [(CGEventType, EventDeviceButtonPhase)] = [
            (.otherMouseDown, .pressed),
            (.otherMouseDragged, .dragged),
            (.otherMouseUp, .released)
        ]
        for (type, expectedPhase) in otherCases {
            let event = try XCTUnwrap(CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: .zero,
                mouseButton: .back
            ))
            let mapped = try XCTUnwrap(DeviceManager.buttonEvent(for: event))
            XCTAssertEqual(mapped.button, 3)
            XCTAssertEqual(mapped.phase, expectedPhase)
        }

        let nonButtonEvent = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: .zero,
            mouseButton: .left
        ))
        XCTAssertNil(DeviceManager.buttonEvent(for: nonButtonEvent))
    }

    func testCGEventDragRoutingPreservesButtonsAcrossSwitchedMouseAndSyntheticClicks() throws {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        let mouseTransformer = SwitchPrimaryAndSecondaryButtonsTransformer()
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        func makeMouseEvent(_ type: CGEventType, button: CGMouseButton = .left) throws -> CGEvent {
            try XCTUnwrap(CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: .zero,
                mouseButton: button
            ))
        }

        func transform(_ event: CGEvent, senderID: UInt64?) -> (TestDevice?, CGEventType?) {
            let device = DeviceManager.device(from: event, senderID: senderID, in: snapshot)
            let transformed = device === mouse
                ? mouseTransformer.transform(event, in: .init(device: nil))
                : event
            return (device, transformed?.type)
        }

        let trackpadDown = try makeMouseEvent(.leftMouseDown)
        let downResult = transform(trackpadDown, senderID: 7)
        XCTAssertIdentical(downResult.0, trackpad)
        XCTAssertEqual(downResult.1, .leftMouseDown)

        // A bypassed event lookup (mutatingPressedDevices: false) must not clobber the active drag owner.
        let bypassedDown = try makeMouseEvent(.leftMouseDown)
        XCTAssertIdentical(
            DeviceManager.device(
                from: bypassedDown,
                senderID: nil,
                in: snapshot,
                mutatingPressedDevices: false
            ),
            mouse
        )

        // A replayed synthetic click posted without a sender must not clobber the active drag owner.
        let syntheticDown = try makeMouseEvent(.leftMouseDown)
        syntheticDown.isLinearMouseSyntheticEvent = true
        _ = DeviceManager.device(from: syntheticDown, senderID: nil, in: snapshot)
        let syntheticUp = try makeMouseEvent(.leftMouseUp)
        syntheticUp.isLinearMouseSyntheticEvent = true
        _ = DeviceManager.device(from: syntheticUp, senderID: nil, in: snapshot)

        let trackpadDrag = try makeMouseEvent(.leftMouseDragged)
        let dragResult = transform(trackpadDrag, senderID: nil)
        XCTAssertIdentical(dragResult.0, trackpad)
        XCTAssertEqual(dragResult.1, .leftMouseDragged)

        let trackpadUp = try makeMouseEvent(.leftMouseUp)
        let upResult = transform(trackpadUp, senderID: nil)
        XCTAssertIdentical(upResult.0, trackpad)
        XCTAssertEqual(upResult.1, .leftMouseUp)

        let mouseDown = try makeMouseEvent(.leftMouseDown)
        let mouseDownResult = transform(mouseDown, senderID: 8)
        XCTAssertIdentical(mouseDownResult.0, mouse)
        XCTAssertEqual(mouseDownResult.1, .rightMouseDown)

        snapshot.setLastActiveDevice(trackpad)

        let mouseDrag = try makeMouseEvent(.leftMouseDragged)
        let mouseDragResult = transform(mouseDrag, senderID: nil)
        XCTAssertIdentical(mouseDragResult.0, mouse)
        XCTAssertEqual(mouseDragResult.1, .rightMouseDragged)

        let mouseUp = try makeMouseEvent(.leftMouseUp)
        let mouseUpResult = transform(mouseUp, senderID: 8)
        XCTAssertIdentical(mouseUpResult.0, mouse)
        XCTAssertEqual(mouseUpResult.1, .rightMouseUp)
    }

    func testHIDButtonSyntheticEventResetsPreviousOwner() throws {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let trackpad = TestDevice(senderID: 7)
        let mouse = TestDevice(senderID: 8)
        snapshot.replaceDevices([7: trackpad, 8: mouse])
        snapshot.setLastActiveDevice(mouse)

        let button = CGMouseButton.back
        let down = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: button
        ))
        XCTAssertIdentical(DeviceManager.device(from: down, senderID: 7, in: snapshot), trackpad)

        let drag = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDragged,
            mouseCursorPosition: .zero,
            mouseButton: button
        ))
        XCTAssertIdentical(DeviceManager.device(from: drag, senderID: nil, in: snapshot), trackpad)

        let hidButtonDown = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .otherMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: button
        ))
        hidButtonDown.isLinearMouseHIDButtonEvent = true
        XCTAssertIdentical(DeviceManager.device(from: hidButtonDown, senderID: nil, in: snapshot), mouse)
        XCTAssertIdentical(DeviceManager.device(from: drag, senderID: nil, in: snapshot), mouse)
    }

    func testConcurrentButtonPhaseLookupsWhileDevicesChange() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let stableDevice = TestDevice(senderID: 9)
        snapshot.replaceDevices([9: stableDevice])
        let failuresLock = NSLock()
        var wrongSenderCount = 0

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for iteration in 0 ..< 2000 {
                switch worker {
                case 0:
                    snapshot.replaceDevices([
                        7: TestDevice(senderID: 7),
                        8: TestDevice(senderID: 8),
                        9: stableDevice
                    ])
                    snapshot.replaceDevices([9: stableDevice])

                case 1:
                    let fallback = TestDevice(senderID: .max)
                    snapshot.setLastActiveDevice(fallback)
                    withExtendedLifetime(fallback) {
                        _ = snapshot.device(for: nil, button: 0, phase: .dragged)
                    }
                    snapshot.setLastActiveDevice(nil)

                default:
                    let button = Int64(iteration % 3)
                    let phase: EventDeviceButtonPhase = switch iteration % 3 {
                    case 0:
                        .pressed
                    case 1:
                        .dragged
                    default:
                        .released
                    }
                    if let device = snapshot.device(for: 9, button: button, phase: phase),
                       device !== stableDevice {
                        failuresLock.withLock {
                            wrongSenderCount += 1
                        }
                    }
                    _ = snapshot.device(for: nil, button: button, phase: .dragged)
                }
            }
        }

        XCTAssertEqual(wrongSenderCount, 0)
    }

    func testUnknownSenderWithoutActiveDeviceReturnsNil() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        snapshot.replaceDevices([7: TestDevice(senderID: 7)])

        XCTAssertNil(snapshot.device(for: 8))
        XCTAssertNil(snapshot.device(for: nil))
    }

    func testReplacementRemovesOldSendersAndReplacesReusedSender() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let previous = TestDevice(senderID: 7)
        let replacement = TestDevice(senderID: 7)
        snapshot.replaceDevices([7: previous, 8: TestDevice(senderID: 8)])
        snapshot.replaceDevices([7: replacement])

        XCTAssertIdentical(snapshot.device(for: 7), replacement)
        XCTAssertNil(snapshot.device(for: 8))

        snapshot.replaceDevices([:])

        XCTAssertNil(snapshot.device(for: 7))
    }

    func testClearingLastActiveDeviceClearsFallback() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let device = TestDevice(senderID: 7)
        snapshot.setLastActiveDevice(device)
        snapshot.setLastActiveDevice(nil)

        XCTAssertNil(snapshot.device(for: nil))
        XCTAssertNil(snapshot.device(for: 7))
    }

    func testFallbackDoesNotKeepRemovedDeviceAlive() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        snapshot.replaceDevices([7: TestDevice(senderID: 7)])
        let weakDevice = WeakRef<TestDevice>()
        weakDevice.value = snapshot.device(for: 7)
        snapshot.setLastActiveDevice(snapshot.device(for: 7))

        XCTAssertNotNil(weakDevice.value)
        snapshot.replaceDevices([:])

        XCTAssertNil(weakDevice.value)
        XCTAssertNil(snapshot.device(for: nil))
    }

    func testLookupKeepsDeviceAliveUntilReaderReleasesIt() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        snapshot.replaceDevices([7: TestDevice(senderID: 7)])
        var result = snapshot.device(for: 7)
        let weakDevice = WeakRef<TestDevice>()
        weakDevice.value = result

        snapshot.replaceDevices([:])

        XCTAssertNil(snapshot.device(for: 7))
        XCTAssertNotNil(weakDevice.value)
        XCTAssertEqual(result?.senderID, 7)

        result = nil

        XCTAssertNil(weakDevice.value)
    }

    func testRetiredDeviceCanReenterSnapshotDuringDeinit() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let reentered = expectation(description: "Retired device reenters the snapshot")
        let completed = expectation(description: "Replacement and reentrant device teardown complete")
        snapshot.replaceDevices([
            7: TestDevice(senderID: 7) {
                snapshot.setLastActiveDevice(nil)
                XCTAssertNil(snapshot.device(for: 7))
                reentered.fulfill()
            }
        ])

        DispatchQueue.global().async {
            snapshot.replaceDevices([:])
            completed.fulfill()
        }

        wait(for: [reentered, completed], timeout: 2)
    }

    func testConcurrentLookupWhileDevicesAndFallbackChange() {
        let snapshot = EventDeviceSnapshot<TestDevice>()
        let stableDevice = TestDevice(senderID: 9)
        snapshot.replaceDevices([9: stableDevice])
        let failuresLock = NSLock()
        var wrongSenderCount = 0

        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for iteration in 0 ..< 2000 {
                switch worker {
                case 0:
                    snapshot.replaceDevices([
                        7: TestDevice(senderID: 7),
                        8: TestDevice(senderID: 8),
                        9: stableDevice
                    ])
                    snapshot.replaceDevices([9: stableDevice])

                case 1:
                    let fallback = TestDevice(senderID: .max)
                    snapshot.setLastActiveDevice(fallback)
                    withExtendedLifetime(fallback) {
                        _ = snapshot.device(for: nil)
                    }
                    snapshot.setLastActiveDevice(nil)

                default:
                    // This sender remains present through every replacement,
                    // ensuring real retained lookups even when transient
                    // senders disappear before a reader reaches them.
                    if snapshot.device(for: 9) !== stableDevice {
                        failuresLock.withLock {
                            wrongSenderCount += 1
                        }
                    }
                    let senderID: UInt64 = iteration.isMultiple(of: 2) ? 7 : 8
                    if let device = snapshot.device(for: senderID),
                       device.senderID != senderID,
                       device.senderID != .max {
                        failuresLock.withLock {
                            wrongSenderCount += 1
                        }
                    }
                }
            }
        }

        XCTAssertEqual(wrongSenderCount, 0)
    }
}
