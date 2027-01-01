// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Carbon
@testable import LinearMouse
import XCTest

final class SmartbuySideWheelTransformerTests: XCTestCase {
    private let targetSenderID: UInt64 = 0x1_000D_1679

    private func keyEvent(
        keyCode: Int,
        keyDown: Bool = true
    ) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(
            keyboardEventSource: CGEventSource(stateID: .hidSystemState),
            virtualKey: CGKeyCode(keyCode),
            keyDown: keyDown
        ))
        event.flags = [.maskSecondaryFn, .maskNumericPad]
        event.isLinearMouseSyntheticEvent = false
        return event
    }

    private func transformer(
        flags: CGEventFlags = [],
        senderID: @escaping (CGEvent) -> UInt64?
    ) -> SmartbuySideWheelTransformer {
        SmartbuySideWheelTransformer(
            senderID: targetSenderID,
            senderIDProvider: senderID
        ) { flags }
    }

    func testLeftArrowBecomesHorizontalScroll() throws {
        let transformer = transformer(flags: .maskCommand) { _ in self.targetSenderID }
        let event = try keyEvent(keyCode: kVK_LeftArrow)

        let result = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        XCTAssertEqual(result.type, .scrollWheel)
        let view = ScrollWheelEventView(result)
        XCTAssertEqual(view.deltaX, 1)
        XCTAssertEqual(view.deltaY, 0)
        XCTAssertEqual(result.flags, .maskCommand)
    }

    func testRightArrowBecomesHorizontalScroll() throws {
        let transformer = transformer { _ in self.targetSenderID }
        let event = try keyEvent(keyCode: kVK_RightArrow)

        let result = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        XCTAssertEqual(result.type, .scrollWheel)
        let view = ScrollWheelEventView(result)
        XCTAssertEqual(view.deltaX, -1)
        XCTAssertEqual(view.deltaY, 0)
    }

    func testKeyUpIsSwallowed() throws {
        let transformer = transformer { _ in self.targetSenderID }
        let event = try keyEvent(keyCode: kVK_LeftArrow, keyDown: false)
        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
    }

    func testBrightnessKeyIsSwallowed() throws {
        let transformer = transformer { _ in self.targetSenderID }
        let event = try keyEvent(keyCode: kVK_F1)
        XCTAssertNil(transformer.transform(event, in: EventTransformerContext(device: nil)))
    }

    func testEventsFromOtherDevicesAreIgnored() throws {
        let transformer = transformer { _ in 0x10_0000_0C8C }
        let event = try keyEvent(keyCode: kVK_LeftArrow)

        let result = try XCTUnwrap(transformer.transform(event, in: EventTransformerContext(device: nil)))
        XCTAssertEqual(result.type, .keyDown)
        XCTAssertEqual(result.getIntegerValueField(.keyboardEventKeycode), Int64(kVK_LeftArrow))
    }
}
