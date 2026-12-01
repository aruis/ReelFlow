#if DEBUG
import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// Opt-in verification in the regular workspace and Metal preview surface.
/// This setup avoids input automation permissions and keeps a trace reproducible.
enum TimelinePreviewVerification {
    static let isActive = ProcessInfo.processInfo.arguments.contains("-verify-timeline-preview")
}

private struct TimelineVerificationWorkspace: View {
    @StateObject private var purchaseStore = PurchaseStore(mode: .preview(hasProAccess: false))

    var body: some View {
        ContentView(purchaseStore: purchaseStore)
            .environment(\.runsTimelineVerification, true)
    }
}

extension EnvironmentValues {
    @Entry var runsTimelineVerification = false
}

extension ProjectOpenEvents {
    func openTimelineVerificationWindow() {
        guard TimelinePreviewVerification.isActive else { return }
        let bounds = NSRect(x: 0, y: 0, width: 1200, height: 760)
        let style: NSWindow.StyleMask = [.titled, .closable, .resizable]
        let window: NSWindow
        if ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace-frames") {
            let panel = NSPanel(
                contentRect: bounds, styleMask: style.union(.nonactivatingPanel),
                backing: .buffered, defer: false
            )
            panel.isFloatingPanel = true
            window = panel
        } else {
            window = NSWindow(contentRect: bounds, styleMask: style, backing: .buffered, defer: false)
        }
        window.title = "ReelFlow Timeline Verification"
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .stationary]
        window.contentViewController = NSHostingController(rootView: TimelineVerificationWorkspace())
        timelineVerificationWindow = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}

extension ContentView {
    func runTimelinePreviewVerificationIfRequested() {
        guard runsTimelineVerification else { return }
        guard let path = ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_FIXTURES"],
              let output = ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_VERIFICATION_OUTPUT"] else {
            TimelinePreviewDiagnostics.write("timeline-verification failed missing fixture or output directory")
            return
        }
        let fixtures = URL(fileURLWithPath: path, isDirectory: true)
        let outputURL = URL(fileURLWithPath: output, isDirectory: true)
        Task { @MainActor in
            defer {
                if ProcessInfo.processInfo.arguments.contains("-timeline-preview-quit-when-done") {
                    NSApp.terminate(nil)
                }
            }
            do {
                let photos = try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil)
                    .filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                guard photos.count == 20 else {
                    TimelinePreviewDiagnostics.write("timeline-verification failed expected 20 JPEGs, found \(photos.count)")
                    return
                }
                viewModel.imageURLs = photos
                viewModel.config.imageDuration = 0.9
                viewModel.config.transitionDuration = 0.4
                viewModel.config.transitionDipDuration = 0.25
                viewModel.config.enableKenBurns = true
                let environment = ProcessInfo.processInfo.environment
                if let music = environment["REELFLOW_PREVIEW_MUSIC"] {
                    viewModel.config.audioEnabled = true
                    viewModel.config.audioFilePath = music
                    viewModel.config.audioLoopEnabled = true
                }
                viewModel.config.shutterSoundEnabled = environment["REELFLOW_PREVIEW_SHUTTER"] == "1"
                centerPreviewTab = .videoTimeline
                applyPreviewModePolicy(for: .videoTimeline)
                let playback = viewModel.timelinePlayback
                let displayDeadline = CACurrentMediaTime() + 4
                while playback.surface?.window?.isVisible != true {
                    guard CACurrentMediaTime() < displayDeadline else {
                        TimelinePreviewDiagnostics.write("timeline-verification failed workspace preview surface unavailable")
                        return
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                // Let the first workspace layout and entitlement update settle.
                try await Task.sleep(for: .milliseconds(350))
                let settings = viewModel.currentRenderSettings
                let timeline = TimelineEngine(itemCount: photos.count, settings: settings)
                let frames = TimelineFrames(timeline: timeline, fps: settings.fps)
                TimelinePreviewDiagnostics.write(
                    "timeline-verification layout fps=\(frames.fps) frames=\(frames.count) duration=\(frames.duration) watermark=\(settings.watermark != nil)"
                )

                if ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace-frames") {
                    playback.surface?.window?.orderFrontRegardless()
                    TimelinePreviewDiagnostics.write("timeline-verification full-playback")
                    viewModel.previewSecond = 0
                    viewModel.toggleTimelinePlayback()
                    let deadline = CACurrentMediaTime() + frames.duration + 3
                    while playback.isPlaying && CACurrentMediaTime() < deadline {
                        if let window = playback.surface?.window, !window.occlusionState.contains(.visible) {
                            window.orderFrontRegardless()
                        }
                        try await Task.sleep(for: .milliseconds(40))
                    }
                    guard viewModel.previewSecond == frames.duration else {
                        TimelinePreviewDiagnostics.write("timeline-verification failed playback did not reach end \(viewModel.previewErrorMessage ?? "")")
                        return
                    }
                    if let captureFrames = environment["REELFLOW_PREVIEW_CAPTURE_FRAMES"], !captureFrames.isEmpty {
                        let reference = outputURL.appendingPathComponent("reference.mp4")
                        try await RenderEngine(settings: settings).export(imageURLs: photos, outputURL: reference) { _ in }
                    }
                } else {
                    for (index, clip) in timeline.clips.enumerated() {
                        viewModel.invalidateTimelinePlayback()
                        let position = frames.second(for: frames.index(at: clip.start + 0.3))
                        for temperature in ["cold", "warm"] {
                            TimelinePreviewDiagnostics.write("timeline-verification sample=\(temperature) clip=\(index)")
                            viewModel.previewSecond = position
                            viewModel.toggleTimelinePlayback()
                            let deadline = CACurrentMediaTime() + 2
                            while playback.isPlaying && (playback.cursor ?? 0) <= position && CACurrentMediaTime() < deadline {
                                try await Task.sleep(for: .milliseconds(5))
                            }
                            guard playback.isPlaying, (playback.cursor ?? 0) > position else {
                                TimelinePreviewDiagnostics.write("timeline-verification failed missing advance \(viewModel.previewErrorMessage ?? "")")
                                return
                            }
                            viewModel.pauseTimelinePlayback()
                            try await Task.sleep(for: .milliseconds(65))
                        }
                    }
                }
                TimelinePreviewDiagnostics.write("timeline-verification done")
            } catch {
                TimelinePreviewDiagnostics.write("timeline-verification failed \(error)")
            }
        }
    }
}
#endif
