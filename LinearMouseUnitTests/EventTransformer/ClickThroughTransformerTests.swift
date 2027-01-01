// MIT License
// Copyright (c) 2021-2027 LinearMouse

@testable import LinearMouse
import XCTest

final class ClickThroughTransformerTests: XCTestCase {
    func testForwardsOriginalSequenceAndFocusesOnlyOnce() throws {
        var points: [CGPoint] = []
        let transformer = ClickThroughTransformer { points.append($0) }
        let point = CGPoint(x: 125, y: 200)
        for type in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown, .rightMouseUp] {
            let right = type == .rightMouseDown || type == .rightMouseUp
            let event = try XCTUnwrap(CGEvent(
                mouseEventSource: nil,
                mouseType: type,
                mouseCursorPosition: point,
                mouseButton: right ? .right : .left
            ))
            event.flags = []
            event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            XCTAssertIdentical(transformer.transform(event, in: .init(device: nil)), event)
        }
        XCTAssertEqual(points, [point])
    }

    func testLeavesModifiedSyntheticAndRepeatedPressesAlone() throws {
        let transformer = ClickThroughTransformer { _ in XCTFail("Unexpected focus") }
        let event = try XCTUnwrap(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: .zero,
            mouseButton: .left
        ))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        for flag in [CGEventFlags.maskCommand, .maskControl, .maskShift, .maskAlternate, .maskSecondaryFn] {
            event.flags = flag
            XCTAssertIdentical(transformer.transform(event, in: .init(device: nil)), event)
        }
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: 2)
        XCTAssertIdentical(transformer.transform(event, in: .init(device: nil)), event)
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 42)
        XCTAssertIdentical(transformer.transform(event, in: .init(device: nil)), event)
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.isLinearMouseSyntheticEvent = true
        XCTAssertIdentical(transformer.transform(event, in: .init(device: nil)), event)
    }

    func testOnlyOtherAppsWithAWindowQualify() {
        let check = ClickThroughTransformer.shouldFocus
        XCTAssertFalse(check(.init(pid: 22, windowID: 1), 22))
        XCTAssertFalse(check(.init(pid: getpid(), windowID: 1), 22))
        XCTAssertFalse(check(.init(pid: 23, windowID: 0), 22))
        XCTAssertTrue(check(.init(pid: getpid() + 1, windowID: 1), getpid()))
    }

    func testDeviceAndApplicationOverridesRoundTrip() throws {
        let configuration = try Configuration.load(from: #"""
        {"schemes":[
          {"if":{"device":{"category":"mouse"}},"buttons":{"clickThrough":true}},
          {"if":{"app":"com.example.excluded"},"buttons":{"clickThrough":false}}
        ]}
        """#)
        let mouse = DeviceMatcher(category: .mouse)
        let trackpad = DeviceMatcher(category: .trackpad)
        let editor = configuration.matchScheme(withDeviceMatcher: mouse, withApp: "editor")
        let excluded = configuration.matchScheme(withDeviceMatcher: mouse, withApp: "com.example.excluded")
        XCTAssertTrue(try XCTUnwrap(editor.buttons.clickThrough))
        XCTAssertFalse(try XCTUnwrap(excluded.buttons.clickThrough))
        XCTAssertNil(configuration.matchScheme(withDeviceMatcher: trackpad, withApp: "editor").buttons.clickThrough)
        XCTAssertEqual(try Configuration.load(from: configuration.dump()), configuration)
    }
}
