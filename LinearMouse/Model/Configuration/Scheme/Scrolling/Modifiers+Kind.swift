// MIT License
// Copyright (c) 2021-2026 LinearMouse

extension Scheme.Scrolling.Modifiers.Action {
    enum Kind: CaseIterable, Identifiable {
        var id: Self {
            self
        }

        case defaultAction
        case ignore
        case noAction
        case alterOrientation
        case changeSpeed
        case changeVolume
        case changeBrightness
        case switchDesktop
        case missionControl
        case zoom
        case zoomReversed
        case pinchZoom
        case pinchZoomReversed
    }

    var kind: Kind {
        switch self {
        case .auto:
            return .defaultAction
        case .ignore:
            return .ignore
        case .preventDefault:
            return .noAction
        case .alterOrientation:
            return .alterOrientation
        case .changeSpeed:
            return .changeSpeed
        case .changeVolume:
            return .changeVolume
        case .changeBrightness:
            return .changeBrightness
        case .switchDesktop:
            return .switchDesktop
        case .missionControl:
            return .missionControl
        case .zoom:
            return .zoom
        case .zoomReversed:
            return .zoomReversed
        case .pinchZoom:
            return .pinchZoom
        case .pinchZoomReversed:
            return .pinchZoomReversed
        }
    }

    init(kind: Kind) {
        switch kind {
        case .defaultAction:
            self = .auto
        case .ignore:
            self = .ignore
        case .noAction:
            self = .preventDefault
        case .alterOrientation:
            self = .alterOrientation
        case .changeSpeed:
            self = .changeSpeed(scale: 1)
        case .changeVolume:
            self = .changeVolume
        case .changeBrightness:
            self = .changeBrightness
        case .switchDesktop:
            self = .switchDesktop
        case .missionControl:
            self = .missionControl
        case .zoom:
            self = .zoom
        case .zoomReversed:
            self = .zoomReversed
        case .pinchZoom:
            self = .pinchZoom
        case .pinchZoomReversed:
            self = .pinchZoomReversed
        }
    }
}
