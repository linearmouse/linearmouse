// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Combine
import Foundation

class SchemeState: ObservableObject {
    static let shared = SchemeState()

    private let configurationState: ConfigurationState = .shared
    private let deviceState: DeviceState = .shared

    private var subscriptions = Set<AnyCancellable>()

    @Published var currentApp: AppTarget?
    @Published var currentDisplay: String?

    init() {
        configurationState.$configuration
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &subscriptions)

        deviceState.$currentDeviceRef
            .debounce(for: 0.1, scheduler: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &subscriptions)

        deviceState.$currentDeviceMatcher
            .debounce(for: 0.1, scheduler: RunLoop.main)
            .removeDuplicates()
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &subscriptions)
    }
}

extension SchemeState {
    private var device: Device? {
        deviceState.currentDeviceRef?.value
    }

    private var deviceMatcher: DeviceMatcher? {
        deviceState.currentDeviceMatcher
    }

    private func deviceConditionMatches(
        _ conditionDeviceMatcher: DeviceMatcher,
        targetMatcher: DeviceMatcher?,
        targetDevice: Device?
    ) -> Bool {
        if let targetCategory = targetMatcher?.categoryOnlyValue {
            return conditionDeviceMatcher == DeviceMatcher(category: targetCategory)
        }

        if conditionDeviceMatcher.categoryOnlyValue != nil {
            return false
        }

        if let targetDevice {
            return conditionDeviceMatcher.match(with: targetDevice)
        }

        guard let targetMatcher else {
            return false
        }

        return conditionDeviceMatcher.match(with: targetMatcher)
    }

    private func hasMatchingSchemes(
        for matcher: DeviceMatcher?,
        device: Device?,
        app: AppTarget?,
        display: String?
    ) -> Bool {
        let (appId, processPath, processName) = extractAppComponents(from: app)

        return schemes.contains { scheme in
            guard let conditions = scheme.if else {
                return false
            }

            return conditions.contains { condition in
                guard let deviceMatcher = condition.device,
                      deviceConditionMatches(deviceMatcher, targetMatcher: matcher, targetDevice: device) else {
                    return false
                }

                let appMatches = condition.app == appId && condition.processPath == processPath
                    && condition.processName == processName
                let displayMatches = condition.display == display

                return appMatches && displayMatches
            }
        }
    }

    private func deleteMatchingSchemes(
        for matcher: DeviceMatcher?,
        device: Device?,
        app: AppTarget?,
        display: String?
    ) {
        let (appId, processPath, processName) = extractAppComponents(from: app)

        schemes.removeAll { scheme in
            guard let conditions = scheme.if else {
                return false
            }

            return conditions.contains { condition in
                guard let deviceMatcher = condition.device,
                      deviceConditionMatches(deviceMatcher, targetMatcher: matcher, targetDevice: device) else {
                    return false
                }

                let appMatches = condition.app == appId && condition.processPath == processPath
                    && condition.processName == processName
                let displayMatches = condition.display == display

                return appMatches && displayMatches
            }
        }
    }

    var isSchemeValid: Bool {
        guard deviceMatcher != nil else {
            return false
        }

        return true
    }

    var schemes: [Scheme] {
        get { configurationState.configuration.schemes }
        set { configurationState.configuration.schemes = newValue }
    }

    var currentAppName: String? {
        switch currentApp {
        case .none:
            return nil
        case let .bundle(bundleIdentifier):
            return try? readInstalledApp(bundleIdentifier: bundleIdentifier)?.bundleName ?? bundleIdentifier
        case let .executable(path):
            return URL(fileURLWithPath: path).lastPathComponent
        case let .executableName(name):
            return name
        }
    }

    var targetSpecificSchemes: [EnumeratedSequence<[Scheme]>.Element] {
        guard let deviceMatcher else {
            return []
        }

        if let category = deviceMatcher.categoryOnlyValue {
            return schemes.allDeviceCategorySpecificSchemes(of: category)
        }

        return schemes.allDeviceMatcherSpecificSchemes(of: deviceMatcher)
    }

    var scheme: Scheme {
        get {
            guard let deviceMatcher else {
                return Scheme()
            }

            let (app, processPath, processName) = extractAppComponents(from: currentApp)

            if case let .at(index) = schemes.schemeIndex(
                ofDeviceMatcher: deviceMatcher,
                ofApp: app,
                ofProcessPath: processPath,
                ofProcessName: processName,
                ofDisplay: currentDisplay
            ) {
                return schemes[index]
            }

            var ifCondition = Scheme.If(device: deviceMatcher.condition)
            ifCondition.app = app
            ifCondition.processPath = processPath
            ifCondition.processName = processName
            ifCondition.display = currentDisplay

            return Scheme(if: [ifCondition])
        }

        set {
            guard let deviceMatcher else {
                return
            }

            let (app, processPath, processName) = extractAppComponents(from: currentApp)

            switch schemes.schemeIndex(
                ofDeviceMatcher: deviceMatcher,
                ofApp: app,
                ofProcessPath: processPath,
                ofProcessName: processName,
                ofDisplay: currentDisplay
            ) {
            case let .at(index):
                schemes[index] = newValue
            case let .insertAt(index):
                let isDeviceWide = app == nil && processPath == nil && processName == nil && currentDisplay == nil
                schemes.insert(
                    newValue,
                    at: insertionIndex(index, for: deviceMatcher, isDeviceWide: isDeviceWide)
                )
            }
        }
    }

    /// The first device-wide scheme of a device behind a receiver goes between
    /// the receiver's device-wide and app or display schemes.
    private func insertionIndex(_ index: Int, for matcher: DeviceMatcher, isDeviceWide: Bool) -> Int {
        guard isDeviceWide,
              let device,
              matcher.categoryOnlyValue == nil,
              schemes.allDeviceMatcherSpecificSchemes(of: matcher).isEmpty else {
            return index
        }

        let physicalDeviceMatcher = DeviceMatcher(of: device)
        guard physicalDeviceMatcher != matcher else {
            return index
        }

        return schemes.insertionIndex(ofDeviceWideSchemeBehind: physicalDeviceMatcher)
    }

    /// Hardware settings belong to the selected device, which may be a device
    /// behind a receiver, rather than to the receiver.
    private var deviceSchemeMatcher: DeviceMatcher? {
        guard let device else {
            return nil
        }

        if let deviceMatcher,
           deviceMatcher.categoryOnlyValue == nil,
           deviceMatcher.condition.match(with: device) {
            return deviceMatcher
        }

        return DeviceMatcher(activeOf: device)
    }

    var deviceScheme: Scheme {
        get {
            guard let deviceSchemeMatcher else {
                return Scheme()
            }

            if case let .at(index) = schemes.schemeIndex(
                ofDeviceMatcher: deviceSchemeMatcher,
                ofApp: nil,
                ofProcessPath: nil,
                ofProcessName: nil,
                ofDisplay: nil
            ) {
                return schemes[index]
            }

            return Scheme(if: [Scheme.If(device: deviceSchemeMatcher.condition)])
        }

        set {
            guard let deviceSchemeMatcher else {
                return
            }

            switch schemes.schemeIndex(
                ofDeviceMatcher: deviceSchemeMatcher,
                ofApp: nil,
                ofProcessPath: nil,
                ofProcessName: nil,
                ofDisplay: nil
            ) {
            case let .at(index):
                schemes[index] = newValue
            case let .insertAt(index):
                schemes.insert(newValue, at: insertionIndex(index, for: deviceSchemeMatcher, isDeviceWide: true))
            }
        }
    }

    private func extractAppComponents(
        from target: AppTarget?
    ) -> (app: String?, processPath: String?, processName: String?) {
        switch target {
        case .none:
            return (nil, nil, nil)
        case let .bundle(bundleIdentifier):
            return (bundleIdentifier, nil, nil)
        case let .executable(path):
            return (nil, path, nil)
        case let .executableName(name):
            return (nil, nil, name)
        }
    }

    /// Keep the app/display filters, but pin both logical and receiver matches to the sheet's device.
    func matchContext(for device: Device) -> Scheme.MatchContext {
        let (app, processPath, processName) = extractAppComponents(from: currentApp)
        return Scheme.MatchContext(
            device: device, app: app, display: currentDisplay, processName: processName, processPath: processPath
        )
    }

    var mergedScheme: Scheme {
        guard let deviceMatcher else {
            return Scheme()
        }

        let (app, processPath, processName) = extractAppComponents(from: currentApp)

        var context = Scheme.MatchContext(
            deviceMatcher: deviceMatcher,
            app: app,
            display: currentDisplay,
            processName: processName,
            processPath: processPath
        )
        // A device behind a receiver also inherits the receiver's schemes.
        if let device, deviceMatcher.categoryOnlyValue == nil, deviceMatcher.condition.match(with: device) {
            let physicalDeviceMatcher = DeviceMatcher(of: device)
            if physicalDeviceMatcher != deviceMatcher {
                context.devices.append(physicalDeviceMatcher)
            }
        }

        return configurationState.configuration.matchScheme(in: context)
    }

    var hasMatchingSchemes: Bool {
        hasMatchingSchemes(forApp: currentApp, forDisplay: currentDisplay)
    }

    func hasMatchingSchemes(for matcher: DeviceMatcher?, forApp app: AppTarget?, forDisplay display: String?) -> Bool {
        hasMatchingSchemes(for: matcher, device: nil, app: app, display: display)
    }

    func hasMatchingSchemes(for device: Device?, forApp app: AppTarget?, forDisplay display: String?) -> Bool {
        hasMatchingSchemes(for: device.map { DeviceMatcher(of: $0) }, device: device, app: app, display: display)
    }

    func hasMatchingSchemes(forApp app: AppTarget?, forDisplay display: String?) -> Bool {
        hasMatchingSchemes(for: deviceMatcher, device: nil, app: app, display: display)
    }

    func deleteMatchingSchemes() {
        deleteMatchingSchemes(forApp: currentApp, forDisplay: currentDisplay)
    }

    func deleteMatchingSchemes(for matcher: DeviceMatcher?, forApp app: AppTarget?, forDisplay display: String?) {
        deleteMatchingSchemes(for: matcher, device: nil, app: app, display: display)
    }

    func deleteMatchingSchemes(for device: Device?, forApp app: AppTarget?, forDisplay display: String?) {
        deleteMatchingSchemes(for: device.map { DeviceMatcher(of: $0) }, device: device, app: app, display: display)
    }

    func deleteMatchingSchemes(forApp app: AppTarget?, forDisplay display: String?) {
        deleteMatchingSchemes(for: deviceMatcher, device: nil, app: app, display: display)
    }
}
