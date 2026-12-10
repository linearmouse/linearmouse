// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class WindowsPointerBallisticsTests: XCTestCase {
    func testRegistryKnotsAndInterpolationAndExtrapolation() {
        let engine = WindowsPointerBallistics()
        let x = [Double(0x6E15) / 65_536, 1.25, Double(0x3DC29) / 65_536, 40]
        let y = [Double(0x111FD) / 65_536, 4.140625, 18.984375, 443.75]
        for index in x.indices {
            let m = 3.5 * x[index]
            XCTAssertEqual(engine.gain(for: m), 0.8 * y[index] / m, accuracy: 1e-12)
        }
        // Interpolate output velocity rather than interpolating endpoint gains.
        let midpoint = (x[1] + x[2]) / 2
        XCTAssertEqual(engine.gain(for: midpoint * 3.5), 0.8 * (y[1] + y[2]) / 2 / (midpoint * 3.5), accuracy: 1e-12)
        let extrapolated = y[3] + (y[3] - y[2]) / (x[3] - x[2]) * 40
        XCTAssertEqual(engine.gain(for: 280), 0.8 * extrapolated / 280, accuracy: 1e-12)
        XCTAssertEqual(engine.gain(for: 1), 0.5689020464649434, accuracy: 1e-8)
        XCTAssertEqual(engine.gain(for: 0), 0)
    }

    func testSensitivityAndDisplayScaleScaleTheCurve() {
        let fractional = Scheme.Pointer.WindowsAcceleration(enabled: true, sensitivity: 12.34)
        XCTAssertEqual(
            WindowsPointerBallistics(settings: fractional).gain(for: 10),
            WindowsPointerBallistics().gain(for: 10) * 1.234,
            accuracy: 1e-12
        )
        let scaled = Scheme.Pointer.WindowsAcceleration(sensitivity: 20, displayScale: 150)
        XCTAssertEqual(
            WindowsPointerBallistics(settings: scaled).gain(for: 10),
            WindowsPointerBallistics().gain(for: 10) * 3,
            accuracy: 1e-12
        )
    }

    func testFractionalDisplayScaleIsRoundedInsteadOfFailingToDecode() throws {
        let json = Data(#"{"enabled": true, "displayScale": 125.5}"#.utf8)
        let settings = try JSONDecoder().decode(Scheme.Pointer.WindowsAcceleration.self, from: json)
        XCTAssertEqual(settings.displayScale, 126)
        XCTAssertTrue(try XCTUnwrap(settings.enabled))
    }

    func testDefaultsAndClamping() {
        let defaults = Scheme.Pointer.WindowsAcceleration()
        XCTAssertEqual(defaults.effectiveSensitivity, 10)
        XCTAssertEqual(defaults.effectiveDisplayScale, 100)
        XCTAssertEqual(defaults.effectiveDisplayDPI, 96)
        let outOfRange = Scheme.Pointer.WindowsAcceleration(sensitivity: 99, displayScale: 10)
        XCTAssertEqual(outOfRange.effectiveSensitivity, 20)
        XCTAssertEqual(outOfRange.effectiveDisplayScale, 100)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration(sensitivity: .nan).effectiveSensitivity, 10)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration(displayScale: 125).effectiveDisplayDPI, 120)
    }

    func testDirectionalRemaindersTruncateTowardZeroAndResetPerAxis() {
        var engine = WindowsPointerBallistics()
        XCTAssertEqual(engine.transform(dx: 1, dy: 0).x, 0)
        XCTAssertEqual(engine.transform(dx: 1, dy: 0).x, 1)
        XCTAssertEqual(engine.transform(dx: -1, dy: 0).x, 0)
        XCTAssertEqual(engine.transform(dx: -1, dy: 0).x, -1)
        _ = engine.transform(dx: 0, dy: 0)
        XCTAssertEqual(engine.transform(dx: -1, dy: 0).x, 0)
        engine.reset()
        _ = engine.transform(dx: 1, dy: 1)
        XCTAssertEqual(engine.transform(dx: 0, dy: 1).y, 1)
        // The still x axis kept its leftover fraction.
        XCTAssertEqual(engine.transform(dx: 1, dy: 0).x, 1)
    }

    func testSlowAlternatingAxesStillMove() {
        var engine = WindowsPointerBallistics()
        var total = (x: Int64(0), y: Int64(0))
        for _ in 0 ..< 10 {
            let horizontal = engine.transform(dx: 1, dy: 0)
            let vertical = engine.transform(dx: 0, dy: 1)
            total.x += horizontal.x + vertical.x
            total.y += horizontal.y + vertical.y
        }
        XCTAssertEqual(total.x, 5)
        XCTAssertEqual(total.y, 5)
    }

    func testRadialGainAndPacketDependence() {
        var diagonal = WindowsPointerBallistics()
        let gain = diagonal.gain(for: 5)
        let output = diagonal.transform(dx: 3, dy: 4)
        XCTAssertEqual(output.x, Int64((3 * gain).rounded(.towardZero)))
        XCTAssertEqual(output.y, Int64((4 * gain).rounded(.towardZero)))
        XCTAssertGreaterThan(diagonal.gain(for: 8), diagonal.gain(for: 1))
    }

    func testMotionAndEveryDragRewriteLocationAndDeltas() throws {
        for type: CGEventType in [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
            let transformer = WindowsPointerBallisticsTransformer(
                displayBounds: { [] },
                activeSettings: { _ in .init(enabled: true) }
            )
            let event = try XCTUnwrap(CGEvent(source: nil))
            event.type = type
            event.location = CGPoint(x: 110, y: 100)
            event.setIntegerValueField(.mouseEventDeltaX, value: 10)
            event.setIntegerValueField(.mouseEventDeltaY, value: 0)
            XCTAssertNotNil(transformer.transform(event, in: .init(device: nil)))
            let expected = Int64((10 * WindowsPointerBallistics().gain(for: 10)).rounded(.towardZero))
            XCTAssertEqual(event.getIntegerValueField(.mouseEventDeltaX), expected)
            XCTAssertEqual(event.location, CGPoint(x: 100 + Double(expected), y: 100))
            transformer.deactivate()
            transformer.reactivate()
        }
    }

    func testClampingUsesNearestDisplayIncludingNegativeOrigins() {
        let displays = [
            CGRect(x: 0, y: 0, width: 100, height: 100),
            CGRect(x: -150, y: 0, width: 100, height: 100)
        ]
        XCTAssertEqual(
            WindowsPointerBallisticsTransformer.clamp(CGPoint(x: -100, y: 50), to: displays),
            CGPoint(x: -100, y: 50)
        )
        XCTAssertEqual(
            WindowsPointerBallisticsTransformer.clamp(CGPoint(x: -70, y: 150), to: displays),
            CGPoint(x: -70, y: 99)
        )
        XCTAssertEqual(
            WindowsPointerBallisticsTransformer.clamp(CGPoint(x: 200, y: 50), to: displays),
            CGPoint(x: 99, y: 50)
        )
    }

    func testConfigurationRoundTripAndInheritance() throws {
        var parent = Scheme.Pointer(windowsAcceleration: .init(enabled: true, sensitivity: 15))
        Scheme.Pointer(windowsAcceleration: .init(displayScale: 125)).merge(into: &parent)
        XCTAssertEqual(parent.windowsAcceleration?.enabled, true)
        XCTAssertEqual(parent.windowsAcceleration?.effectiveSensitivity, 15)
        XCTAssertEqual(parent.windowsAcceleration?.effectiveDisplayScale, 125)
        let encoded = try JSONEncoder().encode(parent)
        XCTAssertEqual(try JSONDecoder().decode(Scheme.Pointer.self, from: encoded), parent)
        let disabled = Scheme.Pointer(windowsAcceleration: .init(enabled: false))
        disabled.merge(into: &parent)
        XCTAssertEqual(parent.windowsAcceleration?.enabled, false)
    }

    func testWindowsAccelerationRequiresAllMotionTypes() {
        var configuration = Configuration()
        configuration.schemes = [Scheme(pointer: .init(windowsAcceleration: .init(enabled: true)))]
        XCTAssertEqual(PointerMotionRequirements(configuration: configuration), .all)
    }

    func testUnidentifiedOrUnpreparedDevicePassesThroughWithoutDoubleAcceleration() throws {
        let transformer = WindowsPointerBallisticsTransformer { [] }
        let event = try XCTUnwrap(CGEvent(source: nil))
        event.type = .mouseMoved
        event.location = CGPoint(x: 110, y: 100)
        event.setIntegerValueField(.mouseEventDeltaX, value: 10)
        _ = transformer.transform(event, in: .init(device: nil))
        XCTAssertEqual(event.getIntegerValueField(.mouseEventDeltaX), 10)
        XCTAssertEqual(event.location, CGPoint(x: 110, y: 100))
    }

    func testCurveFollowsTheDeviceAppliedSettingsNotTheRoute() throws {
        var applied: Scheme.Pointer.WindowsAcceleration? = .init(enabled: true, sensitivity: 10)
        let transformer = WindowsPointerBallisticsTransformer(displayBounds: { [] }) { _ in applied }
        func move() throws -> Int64 {
            let event = try XCTUnwrap(CGEvent(source: nil))
            event.type = .mouseMoved
            event.location = CGPoint(x: 100, y: 100)
            event.setIntegerValueField(.mouseEventDeltaX, value: 10)
            _ = transformer.transform(event, in: .init(device: nil))
            return event.getIntegerValueField(.mouseEventDeltaX)
        }
        let atDefault = try move()
        applied = .init(enabled: true, sensitivity: 20)
        XCTAssertGreaterThan(try move(), atDefault)
        applied = nil
        XCTAssertEqual(try move(), 10)
    }

    func testSensitivityQuantizationBoundsAndDefault() {
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(12.346), 12.35)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(12.344), 12.34)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(0), 1)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(100), 20)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(nil), 10)
        XCTAssertEqual(Scheme.Pointer.WindowsAcceleration.normalizedSensitivity(.nan), 10)
    }
}
