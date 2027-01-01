// MIT License
// Copyright (c) 2021-2027 LinearMouse

import AppKit

/// Focus before forwarding the original press. Never post another click:
/// controls accepting first mouse would otherwise perform their action twice.
struct ClickThroughTransformer: EventTransformer {
    var focusAt: (CGPoint) -> Void = focusInactiveApplication

    func transform(_ event: CGEvent, in _: EventTransformerContext) -> CGEvent? {
        guard event.type == .leftMouseDown,
              !event.isLinearMouseSyntheticEvent,
              event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
              event.getIntegerValueField(.mouseEventClickState) <= 1,
              event.flags.isDisjoint(with: [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn])
        else {
            return event
        }
        focusAt(event.location)
        return event
    }

    private static func focusInactiveApplication(at point: CGPoint) {
        let focus = WindowFocus.shared
        guard let target = focus.window(at: point),
              let active = NSWorkspace.shared.frontmostApplication,
              shouldFocus(target, activePID: active.processIdentifier),
              let app = NSRunningApplication(processIdentifier: target.pid),
              app.activationPolicy == .regular, !app.isHidden, !app.isTerminated,
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, target.windowID) as? [[String: Any]],
              HoverWindowQuery.validateWindow(target, in: info, at: point) != nil else {
            return
        }

        // Avoid AX round trips on the event tap. Same-process focus switching
        // also requires a blocking delay, so leave it to macOS.
        _ = focus.focus(target, from: .init(pid: active.processIdentifier, windowID: 0)) {
            active.isActive && focus.window(at: point) == target
        }
    }

    static func shouldFocus(_ target: WindowFocus.Target, activePID: pid_t) -> Bool {
        target.pid != activePID && target.pid != getpid() && target.windowID != 0
    }
}
