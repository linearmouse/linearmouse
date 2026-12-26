// MIT License
// Copyright (c) 2021-2026 LinearMouse

@testable import LinearMouse
import XCTest

final class GamingMouseSettingsStateTests: XCTestCase {
    private var receiver: DeviceMatcher {
        var matcher = DeviceMatcher(category: .mouse)
        matcher.vendorID = 0x046D
        matcher.productID = 0xC53F
        return matcher
    }

    private var mouse: DeviceMatcher {
        var matcher = receiver
        matcher.productID = 0x4074
        matcher.serialNumber = "A"
        return matcher
    }

    private func scheme(_ device: DeviceMatcher, dpi: Int?, app: String? = nil) -> Scheme {
        var scheme = Scheme(if: [.init(device: device, app: app)])
        scheme.pointer.hardwareDPI = dpi
        return scheme
    }

    func testFollowsOnlyTheExistingDeviceWideDPIOwner() throws {
        let devices = [mouse, receiver]
        var schemes = [
            scheme(receiver, dpi: 400), scheme(mouse, dpi: 800),
            scheme(mouse, dpi: 1200, app: "example.editor"),
            scheme(DeviceMatcher(category: .trackpad), dpi: 3200)
        ]
        let target = GamingMouseDPITarget.resolve(in: schemes, for: devices)
        XCTAssertEqual(target?.dpi, 800)
        schemes[1].buttons.universalBackForward = .both
        schemes.insert(Scheme(), at: 0)
        try GamingMouseDPITarget.confirm(1600, in: &schemes, for: devices, expecting: target)
        XCTAssertEqual(schemes.map(\.pointer.hardwareDPI), [nil, 400, 1600, 1200, 3200])
        XCTAssertEqual(schemes[2].buttons.universalBackForward, .both)
    }

    func testInheritedHardwareDPIStaysWithReceiver() throws {
        let devices = [mouse, receiver]
        var schemes = [scheme(receiver, dpi: 400), scheme(mouse, dpi: nil)]
        let target = GamingMouseDPITarget.resolve(in: schemes, for: devices)
        try GamingMouseDPITarget.confirm(800, in: &schemes, for: devices, expecting: target)
        XCTAssertEqual(schemes.map(\.pointer.hardwareDPI), [800, nil])
    }

    func testUnmanagedMouseDoesNotAcquireAPersistentDPIFromPreset() throws {
        let devices = [mouse, receiver]
        var global = Scheme()
        global.pointer.hardwareDPI = 400
        var schemes = [global, scheme(mouse, dpi: 1600, app: "example.editor")]
        let before = schemes
        XCTAssertNil(GamingMouseDPITarget.resolve(in: schemes, for: devices))
        try GamingMouseDPITarget.confirm(800, in: &schemes, for: devices, expecting: nil)
        XCTAssertEqual(schemes, before)
    }

    func testNewerSettingOrDifferentOwnerWinsOverLateConfirmation() {
        let devices = [mouse, receiver]
        var schemes = [scheme(receiver, dpi: 800)]
        let original = GamingMouseDPITarget.resolve(in: schemes, for: devices)
        schemes.append(scheme(mouse, dpi: 800))
        XCTAssertThrowsError(try GamingMouseDPITarget.confirm(1600, in: &schemes, for: devices, expecting: original))
        let next = GamingMouseDPITarget.resolve(in: schemes, for: devices)
        schemes[1].pointer.hardwareDPI = 1200
        XCTAssertThrowsError(try GamingMouseDPITarget.confirm(1600, in: &schemes, for: devices, expecting: next))
        XCTAssertEqual(schemes.map(\.pointer.hardwareDPI), [800, 1200])
    }

    func testShortcutContextKeepsReceiverBindingsAndRejectsUnrelatedEditor() {
        var context = Scheme.MatchContext(deviceMatcher: mouse, app: "example.editor")
        context.devices.append(receiver)
        let trackpad = DeviceMatcher(category: .trackpad)
        var configuration = Configuration()
        var physical = scheme(receiver, dpi: nil)
        physical.buttons.universalBackForward = .both
        var other = scheme(trackpad, dpi: nil)
        other.buttons.universalBackForward = .backOnly
        configuration.schemes = [physical, other]
        var selection = Scheme.MatchContext(deviceMatcher: trackpad, app: context.app)
        XCTAssertEqual(configuration.matchScheme(in: selection).buttons.universalBackForward, .backOnly)
        XCTAssertEqual(configuration.matchScheme(in: context).buttons.universalBackForward, .both)
        XCTAssertFalse(GamingMouseSettingsState.canEdit(context, with: trackpad, selection: selection))
        XCTAssertFalse(GamingMouseSettingsState.canEdit(context, with: .init(category: .mouse), selection: context))
        selection = context
        selection.app = "example.other"
        XCTAssertFalse(GamingMouseSettingsState.canEdit(context, with: mouse, selection: selection))
        XCTAssertTrue(GamingMouseSettingsState.canEdit(context, with: mouse, selection: context))
    }
}
