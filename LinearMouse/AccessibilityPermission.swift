// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AppKit
import IOKit.hidsystem
import os.log

/// AX access is also needed for window focus actions, independently of event posting.
enum AccessibilityPermission {
    private static let queue = DispatchQueue(label: "app.linearmouse.permissions", qos: .utility)
    private static let log = OSLog(subsystem: Bundle.main.bundleIdentifier!, category: "AccessibilityPermission")

    struct Snapshot {
        let accessibility: Bool
        let postEvent: Bool
        let hidPostEvent: IOHIDAccessType

        var enabled: Bool {
            // AX and CG preflight can retain stale grants after a permission is revoked.
            // IOHIDCheckAccess also detects removal of the entry (unknown).
            accessibility && hidPostEvent == kIOHIDAccessTypeGranted
        }
    }

    /// A newly granted AX permission can precede event access in the current process.
    /// Permit one restart for that transition; startup still validates all permissions.
    struct AuthorizationProgress {
        private var observedUntrustedAccessibility: Bool
        private var completed = false

        init(accessibilityInitiallyTrusted: Bool) {
            observedUntrustedAccessibility = !accessibilityInitiallyTrusted
        }

        mutating func shouldRestart(after snapshot: Snapshot, isDragging: Bool) -> Bool {
            if !snapshot.accessibility {
                observedUntrustedAccessibility = true
            }
            let newlyGranted = observedUntrustedAccessibility && snapshot.accessibility
            guard !completed, !isDragging, snapshot.enabled || newlyGranted else {
                return false
            }
            completed = true
            return true
        }
    }

    /// Resolve the 27.3 symbols at runtime so builds with earlier SDKs still work.
    static let allApplicationsOptions: CFDictionary? = {
        guard #available(macOS 27.3, *),
              let bundle = CFBundleGetBundleWithIdentifier("com.apple.ApplicationServices" as CFString) else {
            return nil
        }
        func constant(_ name: String) -> String? {
            CFBundleGetDataPointerForName(bundle, name as CFString)?.load(as: CFString.self) as String?
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let target = constant("kAXTrustedCheckTargetAllApplications") else {
            return nil
        }
        return [key: target] as CFDictionary
    }()

    static var enabled: Bool {
        if let allApplicationsOptions {
            return AXIsProcessTrustedWithOptions(allApplicationsOptions)
        }
        return AXIsProcessTrusted()
    }

    static func check(completion: @escaping (Snapshot) -> Void) {
        // IOHIDCheckAccess performs blocking IPC to tccd. Never call it on the event thread.
        queue.async {
            let snapshot = Snapshot(
                accessibility: enabled,
                postEvent: CGPreflightPostEventAccess(),
                hidPostEvent: IOHIDCheckAccess(kIOHIDRequestTypePostEvent)
            )
            os_log(
                "Permission check: AX=%{public}d, PostEvent=%{public}d, HIDPostEvent=%{public}d",
                log: log,
                type: .info,
                snapshot.accessibility,
                snapshot.postEvent,
                snapshot.hidPostEvent.rawValue
            )
            DispatchQueue.main.async { completion(snapshot) }
        }
    }

    /// Used only to finish setting up the menu bar, not to restart the app or validate event access.
    static func pollingUntilEnabled(completion: @escaping () -> Void) {
        guard enabled else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                pollingUntilEnabled(completion: completion)
            }
            return
        }
        completion()
    }

    /// Authorization is a manual Settings flow. Request APIs would also leave
    /// a separate system consent alert open alongside our floating guide.
    static func openSettings() {
        NSWorkspace.shared
            .open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    struct Naming {
        let macOSMajorVersion: Int
        var macOSMinorVersion = 0

        static var current: Self {
            let version = ProcessInfo.processInfo.operatingSystemVersion
            return Self(macOSMajorVersion: version.majorVersion, macOSMinorVersion: version.minorVersion)
        }

        /// macOS 27.3 split the pane and lets users limit access to chosen apps,
        /// which cannot cover an event tap that handles input for every app.
        var offersPerAppAccess: Bool {
            (macOSMajorVersion, macOSMinorVersion) >= (27, 3)
        }

        var settingsPaneKey: String {
            if offersPerAppAccess {
                return "System & App Protection Override"
            }
            return macOSMajorVersion >= 27 ? "Device Control and Data Access" : "Accessibility"
        }

        var formerNameKey: String? {
            macOSMajorVersion >= 27 ? "Accessibility" : nil
        }

        /// The option to choose when macOS asks how much access to give.
        var systemWideChoiceKey: String? {
            offersPerAppAccess ? "Override System Protections" : nil
        }

        /// The switch that widens an existing per-app grant to all apps.
        var systemWideSwitchKey: String? {
            offersPerAppAccess ? "Control Your Entire Mac and All Apps" : nil
        }

        /// System Settings shows these names in the system language, which can differ from
        /// the language chosen for LinearMouse, so look them up in the system's order.
        static func localizedSystemName(
            _ key: String,
            preferredLanguages: [String] = systemPreferredLanguages,
            bundle: Bundle = .main
        ) -> String {
            let languages = Bundle.preferredLocalizations(
                from: bundle.localizations,
                forPreferences: preferredLanguages
            )
            guard let language = languages.first,
                  let path = bundle.path(forResource: language, ofType: "lproj"),
                  let languageBundle = Bundle(path: path) else {
                return NSLocalizedString(key, bundle: bundle, comment: "")
            }
            return languageBundle.localizedString(forKey: key, value: nil, table: nil)
        }

        /// The per-app language setting overrides `Locale.preferredLanguages`, so read the global order.
        static var systemPreferredLanguages: [String] {
            UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
                ?? Locale.preferredLanguages
        }
    }
}
