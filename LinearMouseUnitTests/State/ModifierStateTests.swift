// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Carbon
import CoreGraphics
@testable import LinearMouse
import XCTest

final class ModifierStateTests: XCTestCase {
    func testUpdateMergesChangedModifierFamily() throws {
        let state = ModifierState(initialFlags: [.maskCommand])
        let event = try flagsChangedEvent(keyCode: CGKeyCode(kVK_Shift), flags: [.maskShift])

        state.update(with: event)

        XCTAssertTrue(state.currentFlags.contains(.maskCommand))
        XCTAssertTrue(state.currentFlags.contains(.maskShift))
    }

    func testSyntheticFlagsChangedDoesNotChangeState() throws {
        let state = ModifierState(initialFlags: [.maskCommand])
        let event = try flagsChangedEvent(keyCode: CGKeyCode(kVK_Control), flags: [.maskControl])
        event.setIntegerValueField(
            .eventSourceUserData,
            value: CGEvent.linearMouseSyntheticEventUserData
        )

        state.update(with: event)

        XCTAssertEqual(state.currentFlags, [.maskCommand])
    }

    private func flagsChangedEvent(
        keyCode: CGKeyCode,
        flags: CGEventFlags
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            keyboardEventSource: nil,
            virtualKey: keyCode,
            keyDown: true
        ))
        event.type = .flagsChanged
        event.flags = flags
        return event
    }
}
