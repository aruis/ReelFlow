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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "ReelFlow Timeline Verification"
        window.isRestorable = false
        TimelineScrubVerification.window = window
        window.contentViewController = NSHostingController(rootView: TimelineVerificationWorkspace())
        if ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_WINDOW_CAPTURE_DIRECTORY"] != nil {
            // NSHostingController can otherwise start from the compact import
            // layout's fitting height, clipping most of the playback surface.
            let contentSize = NSSize(width: 1_200, height: 760)
            window.contentMinSize = contentSize
            window.setContentSize(contentSize)
        }
        timelineVerificationWindow = window
        window.center()
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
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
                for (index, photo) in photos.enumerated() {
                    TimelinePreviewDiagnostics.write("timeline-verification asset=\(index + 1) file=\(photo.lastPathComponent)")
                }
                viewModel.imageURLs = photos
                let environment = ProcessInfo.processInfo.environment
                if let templatePath = environment["REELFLOW_PREVIEW_TEMPLATE"] {
                    let data = try Data(contentsOf: URL(fileURLWithPath: templatePath))
                    viewModel.config = RenderEditorConfig(template: try JSONDecoder().decode(RenderTemplate.self, from: data))
                } else {
                    viewModel.config.platePlacement = .canvasBottom
                }
                if environment["REELFLOW_PREVIEW_MOTION"] == "1" {
                    viewModel.config.enableKenBurns = true
                }
                viewModel.config.audioEnabled = false
                if let music = environment["REELFLOW_PREVIEW_MUSIC"] {
                    viewModel.config.audioEnabled = true
                    viewModel.config.audioFilePath = music
                    viewModel.config.audioLoopEnabled = true
                }
                viewModel.config.shutterSoundEnabled = environment["REELFLOW_PREVIEW_SHUTTER"] == "1"
                centerPreviewTab = .videoTimeline
                applyPreviewModePolicy(for: .videoTimeline)
                if ProcessInfo.processInfo.arguments.contains("-timeline-preview-interactive") {
                    TimelinePreviewDiagnostics.write("timeline-verification ready for interactive review")
                    return
                }
                let playback = viewModel.timelinePlayback
                try await requireVisibleVerificationWindow(playback, settle: true)
                let settings = viewModel.currentRenderSettings
                let timeline = TimelineEngine(itemCount: photos.count, settings: settings)
                let frames = TimelineFrames(timeline: timeline, fps: settings.fps)
                TimelinePreviewDiagnostics.write(
                    "timeline-verification layout width=\(Int(settings.outputSize.width)) height=\(Int(settings.outputSize.height)) fps=\(frames.fps) frames=\(frames.count) duration=\(frames.duration) nominal=\(timeline.totalDuration) plate=\(settings.plate.placement.rawValue) watermark=\(settings.watermark != nil) motion=\(settings.enableKenBurns) audio=\(settings.audioTrack != nil || settings.shutterSoundTrack != nil)"
                )

                if ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace-frames") {
                    TimelinePreviewDiagnostics.setCaptureGroups(for: frames, motionEnabled: settings.enableKenBurns)
                    var windowCapture: TimelineVisibleWindowCapture?
                    if let directory = environment["REELFLOW_PREVIEW_WINDOW_CAPTURE_DIRECTORY"],
                       let view = playback.surface as? TimelinePreviewView {
                        do {
                            windowCapture = try await TimelineVisibleWindowCapture(
                                view: view, directory: URL(fileURLWithPath: directory, isDirectory: true)
                            )
                        } catch {
                            TimelinePreviewDiagnostics.write("timeline-window unavailable \(error.localizedDescription)")
                        }
                    }
                    TimelinePreviewDiagnostics.write("timeline-verification full-playback")
                    viewModel.previewSecond = 0
                    viewModel.toggleTimelinePlayback()
                    let deadline = CACurrentMediaTime() + frames.duration + 3
                    while playback.isPlaying && CACurrentMediaTime() < deadline {
                        guard verificationWindowIsReady(playback) else {
                            viewModel.pauseTimelinePlayback()
                            throw VerificationError.windowNotVisible(playback.surface?.presentationState ?? "no-surface")
                        }
                        if let sampler = windowCapture, let second = playback.cursor {
                            let frame = frames.index(at: second)
                            if frame < frames.count - 1, let group = TimelinePreviewDiagnostics.captureGroup(for: frame) {
                                do {
                                    try await sampler.sample(group, near: frame) {
                                        playback.cursor.map { frames.index(at: $0) }
                                    }
                                } catch {
                                    TimelinePreviewDiagnostics.write("timeline-window stopped \(error.localizedDescription)")
                                    windowCapture = nil
                                }
                            }
                        }
                        try await Task.sleep(for: .milliseconds(windowCapture == nil ? 40 : 12))
                    }
                    guard viewModel.previewSecond == frames.duration else {
                        TimelinePreviewDiagnostics.write("timeline-verification failed playback did not reach end \(viewModel.previewErrorMessage ?? "")")
                        return
                    }
                    if let sampler = windowCapture, let group = TimelinePreviewDiagnostics.captureGroup(for: frames.count - 1) {
                        // Sample the actual resting window after the final state settles.
                        try await Task.sleep(for: .milliseconds(200))
                        do {
                            try await sampler.sample(group, near: frames.count - 1) { frames.count - 1 }
                        } catch {
                            TimelinePreviewDiagnostics.write("timeline-window terminal unavailable \(error.localizedDescription)")
                        }
                    }
                    if environment["REELFLOW_PREVIEW_CAPTURE_DIRECTORY"] != nil {
                        let reference = outputURL.appendingPathComponent("reference.mp4")
                        try await RenderEngine(settings: settings).export(imageURLs: photos, outputURL: reference) { _ in }
                    }
                } else {
                    var failures = 0
                    for (index, clip) in timeline.clips.enumerated() {
                        viewModel.invalidateTimelinePlayback()
                        let phase = timeline.transitionDuration / 2
                        let movingPosition = index == timeline.clips.count - 1
                            ? clip.start + phase / 2 : clip.end - phase / 2
                        let position = frames.second(for: frames.index(at: phase > 0 ? movingPosition : clip.start))
                        for temperature in ["cold", "warm"] {
                            try await requireVisibleVerificationWindow(playback)
                            TimelinePreviewDiagnostics.write("timeline-verification sample=\(temperature) clip=\(index) position=\(position)")
                            viewModel.previewSecond = position
                            viewModel.toggleTimelinePlayback()
                            let deadline = CACurrentMediaTime() + 2
                            while playback.isPlaying && (playback.cursor ?? 0) <= position && CACurrentMediaTime() < deadline {
                                if !verificationWindowIsReady(playback) { break }
                                try await Task.sleep(for: .milliseconds(5))
                            }
                            if (playback.cursor ?? 0) <= position {
                                failures += 1
                                let reason = verificationWindowIsReady(playback) ? "no-presentation" : "window-not-visible"
                                TimelinePreviewDiagnostics.write(
                                    "timeline-verification sample-failure=\(temperature) clip=\(index) reason=\(reason) \(playback.surface?.presentationState ?? "no-surface")"
                                )
                            }
                            viewModel.pauseTimelinePlayback()
                            try await Task.sleep(for: .milliseconds(65))
                        }
                    }
                    TimelinePreviewDiagnostics.write("timeline-verification sample-failures=\(failures)")
                }
                TimelinePreviewDiagnostics.write("timeline-verification done")
            } catch {
                TimelinePreviewDiagnostics.write("timeline-verification failed \(error.localizedDescription)")
            }
        }
    }
    private func verificationWindowIsReady(_ playback: TimelinePlayback) -> Bool {
        NSApp.isActive && (playback.surface as? TimelinePreviewView)?.window?.isKeyWindow == true && playback.surface?.isAvailableForPlayback == true
    }

    private func requireVisibleVerificationWindow(_ playback: TimelinePlayback, settle: Bool = false) async throws {
        if !settle, verificationWindowIsReady(playback) { return }
        let deadline = CACurrentMediaTime() + 5
        var readySince: TimeInterval?
        repeat {
            if verificationWindowIsReady(playback) {
                if readySince == nil { readySince = CACurrentMediaTime() }
                if let readySince, CACurrentMediaTime() - readySince >= 0.25 { return }
            } else {
                readySince = nil
            }
            try await Task.sleep(for: .milliseconds(25))
        } while CACurrentMediaTime() < deadline
        throw VerificationError.windowNotVisible(playback.surface?.presentationState ?? "no-surface")
    }

    private enum VerificationError: LocalizedError {
        case windowNotVisible(String)
        var errorDescription: String? {
            switch self {
            case .windowNotVisible(let details): "environment-blocked: verification window not active and visible (\(details))"
            }
        }
    }

}
#endif
