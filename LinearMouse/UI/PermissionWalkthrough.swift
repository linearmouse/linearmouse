// MIT License
// Copyright (c) 2021-2026 LinearMouse

import AVFoundation
import SwiftUI

@available(macOS 27.3, *)
struct PermissionWalkthrough: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var videoURL: URL? {
        if colorScheme == .dark,
           let dark = Bundle.main.url(forResource: "PermissionGuideDark", withExtension: "mp4") {
            return dark
        }
        return Bundle.main.url(forResource: "PermissionGuide", withExtension: "mp4")
    }

    var body: some View {
        if !reduceMotion, let url = videoURL {
            LoopingVideo(url: url)
                .id(url)
                .aspectRatio(500 / 380, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private struct LoopingVideo: NSViewRepresentable {
        let url: URL

        func makeNSView(context _: Context) -> VideoView {
            VideoView(url: url)
        }

        func updateNSView(_: VideoView, context _: Context) {}
    }

    private final class VideoView: NSView {
        private let player = AVQueuePlayer()
        private let looper: AVPlayerLooper

        init(url: URL) {
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            super.init(frame: .zero)
            player.isMuted = true
            layer = AVPlayerLayer(player: player)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("VideoView requires a local video URL")
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.didChangeOcclusionStateNotification,
                object: nil
            )
            if let window {
                NotificationCenter.default.addObserver(
                    self,
                    selector: #selector(updatePlayback),
                    name: NSWindow.didChangeOcclusionStateNotification,
                    object: window
                )
            }
            updatePlayback()
        }

        @objc private func updatePlayback() {
            if window?.occlusionState.contains(.visible) == true {
                player.play()
            } else {
                player.pause()
            }
        }
    }
}
