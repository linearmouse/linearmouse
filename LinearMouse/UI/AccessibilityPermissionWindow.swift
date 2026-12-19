// MIT License
// Copyright (c) 2021-2026 LinearMouse

import SwiftUI

class AccessibilityPermissionWindow: NSWindow {
    static let shared = AccessibilityPermissionWindow()
    struct AuthorizationSession {
        private(set) var followingSettings = false
        private var progress: AccessibilityPermission.AuthorizationProgress?

        var isPolling: Bool {
            progress != nil
        }

        mutating func begin(accessibilityTrusted: @autoclosure () -> Bool) {
            if progress == nil {
                progress = .init(accessibilityInitiallyTrusted: accessibilityTrusted())
            }
            followingSettings = true
        }

        mutating func endGuide(keepPolling: Bool) {
            followingSettings = false
            if !keepPolling {
                progress = nil
            }
        }

        mutating func shouldRestart(after snapshot: AccessibilityPermission.Snapshot, isDragging: Bool) -> Bool {
            progress?.shouldRestart(after: snapshot, isDragging: isDragging) == true
        }
    }

    private var session = AuthorizationSession()
    private var permissionTimer: Timer?
    private var checking = false
    private var authorizationID = 0
    private lazy var dragPanel: PermissionDragPanel = {
        let panel = PermissionDragPanel()
        panel.onClose = { [weak self] in
            guard let self else {
                return
            }
            // Closing the instructions shouldn't put another window over System Settings.
            stopGuidance(keepPolling: AccessibilityPermission.Naming.current.offersPerAppAccess)
            if !session.isPolling {
                show()
            }
        }
        return panel
    }()

    private lazy var follower: SettingsWindowFollower = {
        let follower = SettingsWindowFollower { [weak self] frame in self?.dragPanel.follow(frame) }
        follower.onUnavailable = { [weak self] in
            guard let self else {
                return
            }
            // Settings can disappear during authentication. Keep polling and preserve
            // the original AX state even if the user opens Settings again.
            stopGuidance(keepPolling: AccessibilityPermission.Naming.current.offersPerAppAccess)
            if session.isPolling {
                // Don't take keyboard focus from the system authentication dialog.
                render(eventTapFailed: false)
                orderFront(nil)
            } else {
                show()
            }
        }
        return follower
    }()

    init() {
        super.init(
            contentRect: .init(x: 0, y: 0, width: 440, height: 260),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        delegate = self
        isReleasedWhenClosed = false
        title = "LinearMouse"
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        level = .floating
        render(eventTapFailed: false)
        center()
    }

    func show(eventTapFailed: Bool = false) {
        guard !session.followingSettings else {
            return
        }
        render(eventTapFailed: eventTapFailed)
        if !isVisible {
            bringToFront()
        }
    }

    func beginAuthorization() {
        if !session.followingSettings {
            session.begin(accessibilityTrusted: AccessibilityPermission.enabled)
            dragPanel.prepare(from: NSEvent.mouseLocation)
            orderOut(nil)
            follower.start()
        }
        if permissionTimer == nil {
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkPermission() }
            RunLoop.main.add(timer, forMode: .common)
            permissionTimer = timer
        }
        AccessibilityPermission.openSettings()
        checkPermission()
    }

    func dismiss() {
        stopGuidance()
        orderOut(nil)
    }

    private func render(eventTapFailed: Bool) {
        let view = NSHostingView(rootView: AccessibilityPermissionView(
            eventTapFailed: eventTapFailed,
            canRestart: session.isPolling || AccessibilityPermission.enabled
        ))
        contentView = view
        setContentSize(view.fittingSize)
    }

    private func checkPermission() {
        guard session.isPolling, !checking else {
            return
        }
        checking = true
        let expectedAuthorizationID = authorizationID
        AccessibilityPermission.check { [weak self] snapshot in
            guard let self else {
                return
            }
            checking = false
            guard authorizationID == expectedAuthorizationID,
                  session.shouldRestart(after: snapshot, isDragging: dragPanel.isDraggingApp)
            else {
                return
            }
            // Restart only after an explicit authorization flow, never from the watchdog.
            stopGuidance()
            Application.restart()
        }
    }

    private func stopGuidance(keepPolling: Bool = false) {
        session.endGuide(keepPolling: keepPolling)
        follower.stop()
        dragPanel.orderOut(nil)
        guard !session.isPolling else {
            return
        }
        authorizationID += 1
        permissionTimer?.invalidate()
        permissionTimer = nil
    }
}

extension AccessibilityPermissionWindow: NSWindowDelegate {
    func windowWillClose(_: Notification) {
        stopGuidance()
        NSApplication.shared.terminate(nil)
    }
}
