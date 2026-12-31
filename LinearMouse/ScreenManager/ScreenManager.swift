// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AppKit
import Combine
import CoreGraphics
import os.log

class ScreenManager: ObservableObject {
    static let shared = ScreenManager()

    private static let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "ScreenManager")

    @Published private(set) var screens: [NSScreen] = []

    @Published private(set) var currentScreen: NSScreen?
    @Published private(set) var currentScreenName: String? {
        didSet {
            screenNameLock.withLock { _currentScreenNameSnapshot = currentScreenName }
        }
    }

    /// Thread-safe access to `currentScreenName`, for use from the background event tap thread.
    private let screenNameLock = NSLock()
    private var focusDisplays: [(bounds: CGRect, name: String)] = []

    /// Resolve directly from the event point; the ordinary current-screen
    /// snapshot can lag behind a fast crossing by half a second.
    func displayName(at point: CGPoint) -> String? {
        screenNameLock.withLock { focusDisplays.first { $0.bounds.contains(point) }?.name }
    }

    /// Keep scaled movement on a display, including when the pointer reaches a gap between screens.
    func constrainedPointerLocation(_ point: CGPoint, from original: CGPoint) -> CGPoint {
        screenNameLock.withLock {
            Self.constrainedPointerLocation(point, from: original, displays: focusDisplays)
        }
    }

    static func constrainedPointerLocation(
        _ point: CGPoint,
        from original: CGPoint,
        displays: [(bounds: CGRect, name: String)]
    ) -> CGPoint {
        guard !displays.contains(where: { $0.bounds.contains(point) }),
              let bounds = displays.first(where: { $0.bounds.contains(original) })?.bounds else {
            return point
        }
        return CGPoint(
            x: point.x.clamped(to: bounds.minX ... (bounds.maxX - 1)),
            y: point.y.clamped(to: bounds.minY ... (bounds.maxY - 1))
        )
    }

    private var _currentScreenNameSnapshot: String?
    var currentScreenNameSnapshot: String? {
        screenNameLock.withLock { _currentScreenNameSnapshot }
    }

    private var hasDisplaySpecificSchemes = false
    private var timer: Timer?

    private var subscriptions: Set<AnyCancellable> = []

    init() {
        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                guard let self else {
                    return
                }

                self.updateScreens()
                self.update()
            }
            .store(in: &subscriptions)

        ConfigurationState.shared
            .$configuration
            .debounce(for: 0.1, scheduler: RunLoop.main)
            .sink { [weak self] configuration in
                guard let self else {
                    return
                }

                self.hasDisplaySpecificSchemes = configuration.schemes.contains(where: \.isDisplaySpecific)
                self.update()
            }
            .store(in: &subscriptions)

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }

            self.updateScreens()
            self.update()
        }
    }

    private func updateScreens() {
        screens = NSScreen.screens
        let mainTop = screens.first?.frame.maxY ?? 0
        let displays = screens.map { screen in
            (
                bounds: CGRect(
                    x: screen.frame.minX,
                    y: mainTop - screen.frame.maxY,
                    width: screen.frame.width,
                    height: screen.frame.height
                ),
                name: screen.nameOrLocalizedName
            )
        }
        screenNameLock.withLock { focusDisplays = displays }
        os_log("Displays changed: %{public}@", String(describing: screens))
    }

    private func update() {
        let screen = screens.first { $0.frame.contains(NSEvent.mouseLocation) }
        if currentScreen != screen {
            currentScreen = screen
            currentScreenName = screen?.nameOrLocalizedName
            os_log(
                "Current display changed: %{public}@: %{public}@",
                String(describing: screen),
                String(describing: currentScreenName)
            )
        }

        if let timer {
            timer.invalidate()
            self.timer = nil
        }

        guard screens.count > 1 else {
            os_log("Display switching disabled due to single display")
            return
        }

        guard hasDisplaySpecificSchemes else {
            os_log("Display switching disabled due to no display-specific schemes")
            return
        }

        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
            guard let self else {
                return
            }

            DispatchQueue.main.async {
                self.update()
            }
        }
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    var ioServicePort: io_service_t? {
        guard let displayID else {
            return nil
        }

        var iter = io_iterator_t()
        guard IOServiceGetMatchingServices(mach_port_t(MACH_PORT_NULL), IOServiceMatching("IODisplayConnect"), &iter) ==
            KERN_SUCCESS else {
            return nil
        }

        defer { IOObjectRelease(iter) }

        var service = IOIteratorNext(iter)
        while true {
            guard service != MACH_PORT_NULL else {
                break
            }

            let info = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))
                .takeRetainedValue() as NSDictionary

            let vendorID = info.value(forKey: kDisplayVendorID) as? UInt32
            let productID = info.value(forKey: kDisplayProductID) as? UInt32
            let serialNumber = info.value(forKey: kDisplaySerialNumber) as? UInt32

            if CGDisplayVendorNumber(displayID) == vendorID,
               CGDisplayModelNumber(displayID) == productID,
               CGDisplaySerialNumber(displayID) == serialNumber ?? 0 {
                return service
            }

            IOObjectRelease(service)
            service = IOIteratorNext(iter)
        }

        return nil
    }

    var name: String? {
        guard let service = ioServicePort else {
            return nil
        }

        defer { IOObjectRelease(service) }

        let info = IODisplayCreateInfoDictionary(service, IOOptionBits(kIODisplayOnlyPreferredName))
            .takeRetainedValue() as NSDictionary

        let productNames = info.value(forKey: kDisplayProductName) as? NSDictionary

        return productNames?.allValues.first as? String
    }

    var nameOrLocalizedName: String {
        name ?? localizedName
    }
}
