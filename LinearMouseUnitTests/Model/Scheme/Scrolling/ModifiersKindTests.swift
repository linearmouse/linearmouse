// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class ModifiersKindTests: XCTestCase {
    func testActionKindMapsPreventDefaultToNoAction() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action.preventDefault.kind, .noAction)
    }

    func testInitFromDefaultActionKindCreatesAutoAction() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action(kind: .defaultAction), .auto)
    }

    func testActionKindMapsZoomReversed() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action.zoomReversed.kind, .zoomReversed)
    }

    func testInitFromZoomReversedKindCreatesZoomReversedAction() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action(kind: .zoomReversed), .zoomReversed)
    }

    func testZoomReversedCodable() throws {
        typealias Action = Scheme.Scrolling.Modifiers.Action

        let decoder = JSONDecoder()
        let action = try decoder.decode(
            Action.self,
            from: Data(#"{"type":"zoomReversed"}"#.utf8)
        )

        XCTAssertEqual(action, .zoomReversed)

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        XCTAssertEqual(
            try String(data: encoder.encode(action), encoding: .utf8),
            #"{"type":"zoomReversed"}"#
        )
    }

    func testActionKindMapsPinchZoomReversed() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action.pinchZoomReversed.kind, .pinchZoomReversed)
    }

    func testInitFromPinchZoomReversedKindCreatesPinchZoomReversedAction() {
        XCTAssertEqual(Scheme.Scrolling.Modifiers.Action(kind: .pinchZoomReversed), .pinchZoomReversed)
    }

    func testPinchZoomReversedCodable() throws {
        typealias Action = Scheme.Scrolling.Modifiers.Action

        let decoder = JSONDecoder()
        let action = try decoder.decode(
            Action.self,
            from: Data(#"{"type":"pinchZoomReversed"}"#.utf8)
        )

        XCTAssertEqual(action, .pinchZoomReversed)

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        XCTAssertEqual(
            try String(data: encoder.encode(action), encoding: .utf8),
            #"{"type":"pinchZoomReversed"}"#
        )
    }

    func testUnmodifiedActionDecodesEncodesAndMerges() throws {
        let json = #"{"unmodified":{"type":"pinchZoom"},"command":{"type":"zoom"}}"#
        let modifiers = try JSONDecoder().decode(Scheme.Scrolling.Modifiers.self, from: Data(json.utf8))
        XCTAssertEqual(modifiers, .init(unmodified: .pinchZoom, command: .zoom))
        XCTAssertEqual(
            try JSONDecoder().decode(Scheme.Scrolling.Modifiers.self, from: JSONEncoder().encode(modifiers)),
            modifiers
        )

        var merged = Scheme.Scrolling.Modifiers(command: .auto, shift: .ignore)
        modifiers.merge(into: &merged)
        XCTAssertEqual(merged, .init(unmodified: .pinchZoom, command: .zoom, shift: .ignore))
    }

    func testPinchZoomScaleDecodesEncodesAndMerges() throws {
        let json = #"{"pinchZoomScale":0.5}"#
        let modifiers = try JSONDecoder().decode(Scheme.Scrolling.Modifiers.self, from: Data(json.utf8))
        XCTAssertEqual(modifiers, .init(pinchZoomScale: 0.5))
        XCTAssertEqual(try String(bytes: JSONEncoder().encode(modifiers), encoding: .utf8), json)

        var merged = Scheme.Scrolling.Modifiers(command: .pinchZoom, pinchZoomScale: 2)
        modifiers.merge(into: &merged)
        XCTAssertEqual(merged, .init(command: .pinchZoom, pinchZoomScale: 0.5))
        Scheme.Scrolling.Modifiers(command: .zoom).merge(into: &merged)
        XCTAssertEqual(merged, .init(command: .zoom, pinchZoomScale: 0.5))
    }
}
