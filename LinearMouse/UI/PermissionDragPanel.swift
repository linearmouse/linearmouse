// MIT License
// Copyright (c) 2021-2026 LinearMouse

import SwiftUI

// Portions adapted from PermissionFlow, Copyright (c) 2026 小弟调调.
// Full MIT permission notice: ThirdPartyNotices/PermissionFlow.txt.
// Upstream sources:
// https://github.com/jaywcjlove/PermissionFlow/blob/cb96db4bfd2342e8d8c56f2a7d51ca65b8aed6e2/Sources/PermissionFlow/UI/FloatingDropPanel.swift
// https://github.com/jaywcjlove/PermissionFlow/blob/cb96db4bfd2342e8d8c56f2a7d51ca65b8aed6e2/Sources/PermissionFlow/UI/PermissionFlowPanelView.swift

final class PermissionDragPanel: NSPanel {
    private let manualSetup = AccessibilityPermission.Naming.current.offersPerAppAccess
    private var contentWidth: CGFloat = 420
    private var contentHeight: CGFloat = 160
    private var fullHeight: CGFloat = 0
    private var compact = false
    private var launchSource: CGRect?
    private var launchTime: TimeInterval?
    private(set) var isDraggingApp = false
    var onClose: () -> Void = {}

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = false
        collectionBehavior = [.fullScreenAuxiliary]
    }

    override var canBecomeKey: Bool {
        false
    }

    override var canBecomeMain: Bool {
        false
    }

    func prepare(from point: CGPoint) {
        launchSource = CGRect(x: point.x - 80, y: point.y - 40, width: 160, height: 80)
        launchTime = nil
    }

    func follow(_ settingsFrame: CGRect) {
        guard let screen = NSScreen.screens.max(by: {
            Self.area($0.frame.intersection(settingsFrame)) < Self.area($1.frame.intersection(settingsFrame))
        }) else {
            return
        }
        let visible = screen.visibleFrame
        let sideSpace = PermissionGuidePlacement.sideSpace(beside: settingsFrame, within: visible)
        let width = manualSetup ? min(420, max(300, sideSpace)) : min(
            max(260, settingsFrame.width - 230),
            visible.width - 24
        )
        if !isDraggingApp, fullHeight == 0 || abs(width - contentWidth) > 0.5 {
            render(width: width)
        }
        if manualSetup {
            // Always compare the expanded height so hiding the video can't cause an oscillation.
            let needsCompact = PermissionGuidePlacement.needsCompactGuide(
                size: CGSize(width: contentWidth, height: fullHeight), for: settingsFrame, within: visible
            )
            if needsCompact != compact {
                render(width: contentWidth, compact: needsCompact)
            }
        }
        let target = PermissionGuidePlacement.frame(
            size: CGSize(width: contentWidth, height: contentHeight),
            below: settingsFrame,
            within: visible,
            manualSetup: manualSetup
        )
        var destination = target
        if let source = launchSource, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let now = ProcessInfo.processInfo.systemUptime
            let start = launchTime ?? now
            launchTime = start
            let progress = min(1, (now - start) / 0.28)
            let eased = CGFloat(1 - pow(1 - progress, 3))
            destination = CGRect(
                x: source.minX + (target.minX - source.minX) * eased,
                y: source.minY + (target.minY - source.minY) * eased,
                width: source.width + (target.width - source.width) * eased,
                height: source.height + (target.height - source.height) * eased
            )
            alphaValue = eased
            if progress == 1 {
                launchSource = nil
            }
        } else {
            launchSource = nil
            alphaValue = isDraggingApp ? 0.72 : 1
        }
        if frame != destination {
            setFrame(destination, display: true)
        }
        let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        if frontmost == "com.apple.systempreferences" || frontmost == Bundle.main.bundleIdentifier {
            if !isVisible, !isDraggingApp {
                orderFrontRegardless()
            }
        } else if !isDraggingApp {
            orderOut(nil)
        }
    }

    private func render(width: CGFloat, compact: Bool = false) {
        self.compact = compact
        contentWidth = width
        let view = NSHostingView(rootView: PermissionDragPanelView(
            width: width,
            compact: compact,
            onDragging: { [weak self] in self?.setDragging($0) },
            onClose: { [weak self] in self?.onClose() }
        ))
        contentHeight = view.fittingSize.height
        if !compact {
            fullHeight = contentHeight
        }
        if #available(macOS 13.3, *) {
            view.sizingOptions = []
        }
        contentView = view
    }

    private func setDragging(_ dragging: Bool) {
        isDraggingApp = dragging
        // Keep the guide in place so dragging over it cannot expose windows underneath.
        alphaValue = dragging ? 0.72 : 1
    }

    private static func area(_ rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }
}

struct PermissionDragPanelView: View {
    var width: CGFloat = 420
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var permissionNaming = AccessibilityPermission.Naming.current
    var onDragging: (Bool) -> Void = { _ in }
    var onClose: () -> Void = {}

    var body: some View {
        VStack(spacing: 12) {
            if let choiceKey = permissionNaming.systemWideChoiceKey {
                systemWideHint(choiceKey: choiceKey)
            } else {
                dragInstructions
            }
        }
        .padding(16)
        .frame(width: width)
        .background(PanelMaterial())
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)
        .overlay(closeButton.padding(10), alignment: .topTrailing)
    }

    @ViewBuilder
    private var dragInstructions: some View {
        HStack(alignment: .top, spacing: 10) {
            directionIcon
                .foregroundColor(.accentColor)
                .accessibility(hidden: true)
            Text("Drag the LinearMouse icon below into the list above.")
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 28)
        PermissionAppDragSource(onDragging: onDragging)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(
                Color.primary.opacity(0.1),
                lineWidth: 1
            ))
            .contextMenu {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
            }
    }

    /// Choosing only some apps leaves LinearMouse without event access, so setup never completes.
    private func systemWideHint(choiceKey: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if #available(macOS 27.3, *), !compact {
                PermissionWalkthrough()
            }
            step(1, Text("Click + and select LinearMouse."))
                .padding(.trailing, compact || reduceMotion ? 28 : 0)
            step(2, Self.text(
                NSLocalizedString("Choose %@.", comment: "%@ is the system-wide access option in System Settings."),
                highlighting: choiceKey
            ))
            step(3, Self.text(
                NSLocalizedString(
                    "Review each warning. Click %@ if you agree.",
                    comment: "%@ is the system OK button."
                ),
                highlighting: "PermissionGuide.OK"
            ))
            step(4, Self.text(
                NSLocalizedString(
                    "Click %@, then use Touch ID or your password.",
                    comment: "%@ is the system Allow button."
                ),
                highlighting: "PermissionGuide.Allow"
            ))
            if #available(macOS 27.3, *) {
                securityNotice
                    .padding(.top, 4)
            }
        }
        .font(.system(size: 13))
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @available(macOS 27.3, *)
    private var securityNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("About the security warnings")
                .fontWeight(.semibold)
            Text(
                "macOS lists what this permission allows. LinearMouse is [open source](https://github.com/linearmouse/linearmouse) and processes mouse input locally without reading your documents, photos, or messages."
            )
            .foregroundColor(.secondary)
            .tint(.primary)
            .lineSpacing(1)
        }
        .font(.system(size: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.primary.opacity(0.045))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func step(_ number: Int, _ label: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: String(number))
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.accentColor)
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.accentColor.opacity(0.12)))
            label.fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Keep each sentence in one localization so each language controls its word order.
    private static func text(_ format: String, highlighting key: String) -> Text {
        let parts = format.components(separatedBy: "%@")
        let name = Text(AccessibilityPermission.Naming.localizedSystemName(key)).bold()
        return Text(verbatim: parts[0]) + name + Text(verbatim: parts.dropFirst().joined(separator: "%@"))
    }

    @ViewBuilder private var directionIcon: some View {
        if #available(macOS 11, *) {
            Image(systemName: "arrow.up")
        } else {
            Text(verbatim: "↑")
        }
    }

    private var closeButton: some View {
        Button(action: onClose) {
            Group {
                if #available(macOS 11, *) {
                    Image(systemName: "xmark.circle.fill")
                } else {
                    Text(verbatim: "×")
                }
            }
            .foregroundColor(.secondary)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .accessibility(label: permissionNaming.offersPerAppAccess ? Text("Close") : Text("Cancel"))
    }
}

private struct PanelMaterial: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}
