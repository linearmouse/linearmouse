// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

/// The picker offers five modes backed by three stored fields
/// (`redirectsToScroll`, `redirectsToScrollTrigger`, and
/// `redirectsToScrollTriggerMode`). These cover the reading between them,
/// including the combination that used to be reachable by clearing a trigger
/// and silently meant "convert everything".
final class PointerRedirectsToScrollModeTests: XCTestCase {
    private let trigger = Scheme.Trigger(input: .button(.mouse(3)))

    func testRedirectingOffIsOffWhateverTheTriggerIs() {
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(redirectsToScroll: false, trigger: nil),
            .off
        )
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(redirectsToScroll: false, trigger: trigger),
            .off
        )
    }

    func testRedirectingOnWithATriggerReadsTriggerMode() {
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(redirectsToScroll: true, trigger: trigger),
            .whileHoldingTrigger
        )
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(
                redirectsToScroll: true,
                trigger: trigger,
                triggerMode: .hold
            ),
            .whileHoldingTrigger
        )
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(
                redirectsToScroll: true,
                trigger: trigger,
                triggerMode: .toggle
            ),
            .toggleWithTrigger
        )
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(
                redirectsToScroll: true,
                trigger: trigger,
                triggerMode: .sticky
            ),
            .stickyTrigger
        )
    }

    func testRedirectingOnWithoutATriggerIsAlways() {
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(redirectsToScroll: true, trigger: nil),
            .always
        )
        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(
                redirectsToScroll: true,
                trigger: nil,
                triggerMode: .sticky
            ),
            .always
        )
    }

    /// The configurations written before the picker existed are `redirectsToScroll`
    /// on its own, and they have to keep meaning what they meant.
    func testConfigurationsWrittenBeforeTheTriggerExistedStillReadAsAlways() throws {
        let json = """
        { "pointer": { "redirectsToScroll": true } }
        """

        let scheme = try JSONDecoder().decode(Scheme.self, from: Data(json.utf8))

        XCTAssertEqual(
            PointerSettingsState.redirectsToScrollMode(
                redirectsToScroll: scheme.pointer.redirectsToScroll ?? false,
                trigger: scheme.pointer.redirectsToScrollTrigger,
                triggerMode: scheme.pointer.redirectsToScrollTriggerMode
            ),
            .always
        )
    }

    func testEveryModeIsReachableFromSomeStoredConfiguration() {
        let stored: [(Bool, Scheme.Trigger?, Scheme.Pointer.RedirectsToScrollTriggerMode?)] = [
            (false, nil, nil),
            (true, trigger, .hold),
            (true, trigger, .toggle),
            (true, trigger, .sticky),
            (true, nil, nil)
        ]
        let reachable = Set(
            stored.map {
                PointerSettingsState.redirectsToScrollMode(
                    redirectsToScroll: $0.0,
                    trigger: $0.1,
                    triggerMode: $0.2
                )
            }
        )

        XCTAssertEqual(reachable, Set(PointerSettingsState.RedirectsToScrollMode.allCases))
    }

    func testTheRevertCountdownIsLongEnoughToReactTo() {
        XCTAssertGreaterThanOrEqual(PointerSettingsState.redirectsToScrollAlwaysRevertSeconds, 5)
    }
}
