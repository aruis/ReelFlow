import AVFoundation
import QuartzCore
import Foundation

enum TimelinePreviewDiagnostics {
    #if DEBUG
    private static let trace = ProcessInfo.processInfo.arguments.contains("-timeline-preview-trace")
    private static let captureDirectory = ProcessInfo.processInfo.environment["REELFLOW_PREVIEW_CAPTURE_DIRECTORY"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    private static var captureGroups: [Int: String] = [:]
    private static var presentedGroups: Set<String> = []
    private static var groupRanges: [String: CaptureGroup] = [:]

    struct CaptureGroup {
        let name: String
        let first: Int
        let last: Int
    }

    static func captureGroup(for frame: Int) -> CaptureGroup? {
        guard let name = captureGroups[frame] else { return nil }
        return groupRanges[name]
    }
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
        if let group = captureGroups[frame] { presentedGroups.insert(group) }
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
        if let captureDirectory, let group = captureGroups[frame], !presentedGroups.contains(group) {
            let name = String(format: "%.6f-%06d.png", requestedAt, frame)
            return captureDirectory.appendingPathComponent(name)
        }
        #endif
        return nil
    }

    #if DEBUG
    static func setCaptureGroups(for frames: TimelineFrames, motionEnabled: Bool) {
        captureGroups = [:]
        groupRanges = [:]
        presentedGroups = []
        let halfFade = frames.timeline.transitionDuration / 2
        for clip in frames.timeline.clips.dropLast() {
            let next = frames.timeline.clips[clip.index + 1]
            let positions = [
                ("fade-out", clip.end - halfFade, clip.end),
                ("dip", clip.end, next.start),
                ("fade-in", next.start, next.start + halfFade)
            ]
            for (phase, start, end) in positions {
                let indices = (max(frames.index(at: start), 0)..<min(frames.index(at: end) + 1, frames.count))
                    .filter { index in
                        let second = frames.second(for: index)
                        guard second >= start && second < end else { return false }
                        let layers = frames.snapshot(for: index).layers
                        return phase == "dip" ? layers.isEmpty : layers.contains { $0.opacity > 0 && $0.opacity < 1 }
                    }
                registerCaptureGroup("\(clip.index + 1)-\(phase)", indices: indices)
            }
        }
        if motionEnabled {
            for clip in frames.timeline.clips {
                let start = clip.start + (clip.index > 0 ? halfFade : 0)
                let end = clip.end - (clip.index < frames.timeline.clips.count - 1 ? halfFade : 0)
                let holdDuration = end - start
                // Capture two distinct poses from the same photo, away from
                // the fades and with room to tolerate a skipped drawable.
                for (phase, range) in [("early", 0.15..<0.35), ("late", 0.65..<0.85)] {
                    let lower = frames.index(at: start + range.lowerBound * holdDuration)
                    let upper = frames.index(at: start + range.upperBound * holdDuration)
                    let indices = Array(lower...upper)
                    registerCaptureGroup("\(clip.index + 1)-motion-\(phase)", indices: indices)
                }
            }
        }
        registerCaptureGroup("last-frame", indices: [frames.count - 1])
    }

    private static func registerCaptureGroup(_ name: String, indices: [Int]) {
        guard let first = indices.first, let last = indices.last else { return }
        for index in indices { captureGroups[index] = name }
        groupRanges[name] = CaptureGroup(name: name, first: first, last: last)
        write("timeline-verification group=\(name) first=\(first) last=\(last)")
    }

    static func didRequestScrubFrame(_ frame: Int) {
        guard trace else { return }
        write(String(format: "timeline-preview scrub-request frame=%d host=%.6f", frame, CACurrentMediaTime()))
    }

    static func didApplyScrubFrame(_ frame: Int, hasImage: Bool, primaryButtonDown: Bool) {
        guard trace else { return }
        write(String(
            format: "timeline-preview scrub-applied frame=%d contents=%d primary_down=%d driver_down=%d host=%.6f",
            frame, hasImage ? 1 : 0, primaryButtonDown ? 1 : 0,
            TimelineScrubVerification.driverButtonDown ? 1 : 0, CACurrentMediaTime()
        ))
    }

    static func didReleaseScrub(frame: Int, willResumePlayback: Bool, primaryButtonDown: Bool) {
        guard trace else { return }
        write(String(
            format: "timeline-preview scrub-release frame=%d resume=%d primary_down=%d host=%.6f",
            frame, willResumePlayback ? 1 : 0, primaryButtonDown ? 1 : 0, CACurrentMediaTime()
        ))
    }

    static func reportSlowRender(frame: Int, duration: TimeInterval) {
        if traceFrames {
            write(String(format: "timeline-preview slow-render=%d elapsed_ms=%.3f", frame, duration * 1000))
        }
    }

    static func reportDeliveryIssue(_ details: String) {
        if traceFrames { write("timeline-preview delivery-issue \(details)") }
    }

    static func reportPresentationFallback(frame: Int, reason: String) {
        if trace { write("timeline-preview presentation-fallback media-frame=\(frame) reason=\(reason)") }
    }

    static func reportPresentationTimeout(frame: Int, details: String) {
        if trace { write("timeline-preview timeout-frame=\(frame) \(details)") }
    }

    static func write(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
    #endif
}
