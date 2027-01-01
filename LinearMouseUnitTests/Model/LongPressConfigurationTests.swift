// MIT License
// Copyright (c) 2021-2027 LinearMouse

@testable import LinearMouse
import XCTest

final class LongPressConfigurationTests: XCTestCase {
    func testOldConfigurationsKeepDefaultDuration() throws {
        let configuration = try Configuration.load(from: #"{"schemes":[{"buttons":{}}]}"#)
        let buttons = configuration.matchScheme(withDeviceMatcher: nil).buttons
        XCTAssertEqual(buttons.longPress.effectiveDuration, 500)
        XCTAssertEqual(ButtonMappingPolicy.default.longPressDuration, 0.5)
        XCTAssertEqual(
            ButtonMappingPolicy.configured(by: buttons.swipe, longPress: buttons.longPress),
            .configured(by: buttons.swipe)
        )
        XCTAssertNil(configuration.schemes.first?.buttons.$longPress)
    }

    func testRoundTripAndInheritance() throws {
        let source = #"""
        {"schemes":[
          {"buttons":{"longPress":{"duration":300}}},
          {"if":{"device":{"category":"mouse"}},"buttons":{"swipe":{"threshold":20}}},
          {"if":{"device":{"category":"mouse"},"app":"com.apple.Safari"},
           "buttons":{"longPress":{"duration":200}}}
        ]}
        """#
        let configuration = try Configuration.load(from: source)
        let mouse = DeviceMatcher(category: .mouse)
        XCTAssertEqual(configuration.matchScheme(withDeviceMatcher: mouse).buttons.longPress.duration, 300)
        XCTAssertEqual(
            configuration.matchScheme(withDeviceMatcher: mouse, withApp: "com.apple.Safari")
                .buttons
                .longPress
                .duration,
            200
        )
        XCTAssertEqual(try Configuration.load(from: configuration.dump()), configuration)
    }

    func testDurationClampsToSupportedRange() {
        for (input, expected) in [(-10.0, 0.1), (0, 0.1), (100, 0.1), (250, 0.25), (1000, 1), (5000, 1)] {
            let policy = ButtonMappingPolicy.configured(by: .init(), longPress: .init(duration: input))
            XCTAssertEqual(policy.longPressDuration, expected, accuracy: 0.0001)
        }
    }

    func testChangesAndRemovalInvalidateEventTransformers() {
        let original = Configuration(schemes: [Scheme()])
        var changed = original
        changed.schemes[0].buttons.longPress = .init(duration: 200)
        for (previous, current) in [(original, changed), (changed, original)] {
            let diff = ConfigurationDiff(previous: previous, current: current)
            XCTAssertTrue(diff.affectsEventTransformers)
            XCTAssertFalse(diff.affectsFocusFollowsMouse)
        }
    }
}
