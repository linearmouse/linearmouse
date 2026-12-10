// MIT License
// Copyright (c) 2021-2026 LinearMouse

import Foundation

extension Scheme {
    struct Acceleration: Equatable, ClampRange {
        typealias Value = Unsettable<Decimal>
        typealias RangeValue = Decimal

        static var range: ClosedRange<RangeValue> = 0 ... 40

        static func clamp(_ value: Value?) -> Value? {
            guard let value else {
                return nil
            }
            switch value {
            case let .value(v):
                return .value(v.clamped(to: range))
            case .unset:
                return .unset
            }
        }
    }

    struct Speed: Equatable, ClampRange {
        typealias Value = Unsettable<Decimal>
        typealias RangeValue = Decimal

        static var range: ClosedRange<RangeValue> = 0 ... 1

        static func clamp(_ value: Value?) -> Value? {
            guard let value else {
                return nil
            }
            switch value {
            case let .value(v):
                return .value(v.clamped(to: range))
            case .unset:
                return .unset
            }
        }
    }

    struct Pointer: Codable, Equatable, ImplicitInitable {
        @Clamp<Acceleration> var acceleration: Unsettable<Decimal>?

        @Clamp<Speed> var speed: Unsettable<Decimal>?

        var windowsAcceleration: WindowsAcceleration?

        var hardwareDPI: Int?

        /// Match application conditions against the window under the pointer.
        var focusFollowsMouse: Bool?

        var disableAcceleration: Bool?
        var redirectsToScroll: Bool?
        /// When set, pointer movement is redirected to scrolling only while
        /// this trigger is held. Requires `redirectsToScroll`.
        var redirectsToScrollTrigger: Trigger?
    }
}

extension Scheme.Pointer {
    func merge(into pointer: inout Self) {
        if let acceleration {
            pointer.acceleration = acceleration
        }

        if let speed {
            pointer.speed = speed
        }

        if let windowsAcceleration {
            var merged = pointer.windowsAcceleration ?? .init()
            windowsAcceleration.merge(into: &merged)
            pointer.windowsAcceleration = merged
        }

        if let hardwareDPI {
            pointer.hardwareDPI = hardwareDPI
        }

        if let focusFollowsMouse {
            pointer.focusFollowsMouse = focusFollowsMouse
        }

        if let disableAcceleration {
            pointer.disableAcceleration = disableAcceleration
        }

        if let redirectsToScroll {
            pointer.redirectsToScroll = redirectsToScroll
        }

        if let redirectsToScrollTrigger {
            pointer.redirectsToScrollTrigger = redirectsToScrollTrigger
        }
    }

    func merge(into pointer: inout Self?) {
        if pointer == nil {
            pointer = Self()
        }

        merge(into: &pointer!)
    }
}

extension Scheme.Trigger {
    /// Whether this trigger can be held to redirect pointer movement to scrolling.
    ///
    /// Only a single mouse button, optionally with modifier keys, is supported.
    /// The primary button without modifier keys is rejected because it would
    /// take over every click.
    var isValidRedirectsToScrollTrigger: Bool {
        guard case let .button(.mouse(buttonNumber)) = input,
              (simultaneous ?? []).isEmpty,
              (whileHeld ?? []).isEmpty else {
            return false
        }

        return buttonNumber != 0 || !modifierFlags.isEmpty
    }
}

/// Opt-in Windows "Enhance pointer precision" ballistics. The curve's lookup
/// points, counts-per-poll divisor, extrapolation and remainder rules are fixed;
/// only the Windows pointer speed (sensitivity) and display scale are exposed.
extension Scheme.Pointer {
    struct WindowsAcceleration: Codable, Equatable {
        static let sensitivityRange: ClosedRange<Double> = 1 ... 20
        static let defaultSensitivity: Double = 10
        static let displayScaleRange: ClosedRange<Int> = 100 ... 500
        static let defaultDisplayScale = 100

        var enabled: Bool?
        /// Windows pointer speed. 10 matches the Windows default (6/11).
        var sensitivity: Double?
        /// Windows display scale in percent. 100 corresponds to 96 DPI.
        var displayScale: Int?

        var effectiveSensitivity: Double {
            Self.normalizedSensitivity(sensitivity)
        }

        static func normalizedSensitivity(_ value: Double?) -> Double {
            guard let value, value.isFinite else {
                return defaultSensitivity
            }
            let clamped = min(max(value, sensitivityRange.lowerBound), sensitivityRange.upperBound)
            return (clamped * 100).rounded() / 100
        }

        var effectiveDisplayScale: Int {
            Self.normalizedDisplayScale(displayScale)
        }

        static func normalizedDisplayScale(_ value: Int?) -> Int {
            guard let value else {
                return defaultDisplayScale
            }
            return min(max(value, displayScaleRange.lowerBound), displayScaleRange.upperBound)
        }

        /// Windows logical display DPI: 96 at 100% scale.
        var effectiveDisplayDPI: Double {
            96 * Double(effectiveDisplayScale) / 100
        }

        func merge(into other: inout Self) {
            if let enabled {
                other.enabled = enabled
            }
            if let sensitivity {
                other.sensitivity = sensitivity
            }
            if let displayScale {
                other.displayScale = displayScale
            }
        }
    }
}

extension Scheme.Pointer.WindowsAcceleration {
    /// A hand-edited fractional `displayScale` (such as 125.5) is rounded rather than
    /// failing to decode, which would reject the whole configuration file.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
        sensitivity = try container.decodeIfPresent(Double.self, forKey: .sensitivity)
        if let scale = try? container.decodeIfPresent(Int.self, forKey: .displayScale) {
            displayScale = scale
        } else if let scale = try container.decodeIfPresent(Double.self, forKey: .displayScale) {
            displayScale = scale.isFinite ? Int(min(max(scale, 0), 10_000).rounded()) : nil
        } else {
            displayScale = nil
        }
    }
}
