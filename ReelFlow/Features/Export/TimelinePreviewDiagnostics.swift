import AVFoundation
import QuartzCore
import Foundation

enum TimelinePreviewDiagnostics {
    #if DEBUG
    private static let trace = ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace")
    private static let captureDirectory = ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_CAPTURE_DIRECTORY"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    private static let captureFrames = Set(
        (ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_CAPTURE_FRAMES"] ?? "")
            .split(separator: ",").compactMap { Int($0) }
    )
    private static let traceFrames = ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace-frames")
    #endif

    static func didPresent(
        frame: Int,
        mediaTime: TimeInterval,
        presentedAt: TimeInterval?,
        targetHost: TimeInterval,
        requestedAt: TimeInterval,
        startFrame: Int,
        firstAdvance: Bool,
        audioPlayer: AVPlayer?
    ) {
        #if DEBUG
        guard trace, firstAdvance || traceFrames else { return }
        guard let presentedAt else {
            if firstAdvance { write("timeline-preview presentation-unavailable start=\(startFrame) frame=\(frame)") }
            return
        }
        let latency = (presentedAt - requestedAt) * 1000
        let lateness = (presentedAt - targetHost) * 1000
        let tag = firstAdvance ? "first-advance" : "frame"
        var line = String(
            format: "timeline-preview %@ run=%.6f start=%d frame=%d media=%.9f presented=%.6f latency_ms=%.3f late_ms=%.3f",
            tag, requestedAt, startFrame, frame, mediaTime, presentedAt, latency, lateness
        )
        if traceFrames, let audioPlayer {
            let sampledTime = audioPlayer.currentTime().seconds
            // Map the audio timebase sample back to this drawable's host time.
            let audioTimeAtPresentation = sampledTime - (CACurrentMediaTime() - presentedAt)
            line += String(format: " audio_minus_video_ms=%.3f", (audioTimeAtPresentation - mediaTime) * 1000)
        }
        write(line)

        #endif
    }

    static func captureURL(for frame: Int, requestedAt: TimeInterval) -> URL? {
        #if DEBUG
        if let captureDirectory, captureFrames.contains(frame) {
            let name = String(format: "%.6f-%06d.png", requestedAt, frame)
            return captureDirectory.appendingPathComponent(name)
        }
        #endif
        return nil
    }

    #if DEBUG
    static func reportPresentationTimeout(frame: Int, details: String) {
        if trace { write("timeline-preview timeout-frame=\(frame) \(details)") }
    }

    static func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
    #endif
}
