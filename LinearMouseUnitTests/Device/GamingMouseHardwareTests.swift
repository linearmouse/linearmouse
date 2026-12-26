// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

/// Optional read-only integration check. Never changes mode, DPI, or report rate.
final class GamingMouseHardwareTests: XCTestCase {
    func testReadLightspeedReceiver() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LM_TEST_LIGHTSPEED"] == "1")
        let completed = expectation(description: "Receive a snapshot from the physical mouse")
        GamingMouseConnection(locationID: nil).perform(.refresh) { result in
            do {
                let snapshot = try result.get()
                XCTAssertTrue(snapshot.supportedDPI.contains(snapshot.dpi))
                XCTAssertTrue(snapshot.supportedRates.contains(snapshot.rate))
                if snapshot.mode == .onboard {
                    XCTAssertEqual(snapshot.profile?.buttons.count, 6)
                }
                print("LIGHTSPEED: \(snapshot.name), \(snapshot.dpi) DPI, \(snapshot.rate) Hz")
            } catch {
                XCTFail("Cannot read LIGHTSPEED receiver: \(error)")
            }
            completed.fulfill()
        }
        wait(for: [completed], timeout: 15)
    }
}
