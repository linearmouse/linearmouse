// MIT License
// Copyright (c) 2021-2027 LinearMouse

import Foundation

extension Scheme.Buttons {
    struct LongPress: Codable, Equatable, ImplicitInitable {
        static let durationRange: ClosedRange<Double> = 100 ... 1000
        static let defaultDuration: Double = 500

        /// Milliseconds.
        var duration: Double?

        var effectiveDuration: Double {
            guard let duration, duration.isFinite else {
                return Self.defaultDuration
            }
            return min(max(duration, Self.durationRange.lowerBound), Self.durationRange.upperBound)
        }

        var effectiveTimeInterval: TimeInterval {
            effectiveDuration / 1000
        }

        func merge(into longPress: inout Self) {
            if let duration {
                longPress.duration = duration
            }
        }
    }
}
