import Foundation
import QuartzCore

extension ExportViewModel {
    var canPlayTimeline: Bool {
        timelinePreviewEnabled && !isExporting && !imageURLs.isEmpty && isSettingsValid
    }

    func toggleTimelinePlayback(requestedAt: TimeInterval = CACurrentMediaTime()) {
        if timelinePlayback.isPlaying {
            pauseTimelinePlayback()
            return
        }
        startTimelinePlayback(at: previewSecond, requestedAt: requestedAt)
    }

    func previewTimelineTransition(entering index: Int, requestedAt: TimeInterval = CACurrentMediaTime()) {
        guard canPlayTimeline, let range = timelinePreviewFrames?.transitionPreview(entering: index) else { return }
        pauseTimelinePlayback()
        startTimelinePlayback(at: 0, frameRange: range, requestedAt: requestedAt)
    }

    func seekTimelineFrame(_ frame: Int) {
        guard canPlayTimeline, let frames = timelinePreviewFrames else { return }
        let target = min(max(frame, 0), frames.count - 1)
        seekTimeline(to: frames.second(for: target), interactive: true)
    }

    func beginTimelineScrub() {
        pauseTimelinePlayback()
        cancelTimelineStill()
        stopAudioPreview()
        stopShutterSoundPreview()
        previewErrorMessage = nil
        timelinePlayback.beginScrubbing()
    }

    func scrubTimeline(to frame: Int) {
        guard canPlayTimeline else { return }
        let renderer = timelinePlayback.renderer ?? timelinePlayback.prepare(urls: imageURLs, settings: currentRenderSettings)
        let target = min(max(frame, 0), renderer.frames.count - 1)
        #if DEBUG
        TimelinePreviewDiagnostics.didRequestScrubFrame(target)
        #endif
        previewSecond = renderer.frames.second(for: target)
        timelinePlayback.scrub(to: target, renderer: renderer)
    }

    func endTimelineScrub(resumingPlayback: Bool) {
        if resumingPlayback {
            startTimelinePlayback(at: previewSecond, requestedAt: CACurrentMediaTime())
        } else {
            timelinePlayback.finishScrubbing { [weak self] in self?.generatePreview() }
        }
    }

    func stepTimeline(by offset: Int) {
        guard let frames = timelinePreviewFrames else { return }
        seekTimelineFrame(frames.index(at: timelinePlayback.cursor ?? previewSecond) + offset)
    }

    private func startTimelinePlayback(
        at second: TimeInterval, frameRange: ClosedRange<Int>? = nil, requestedAt: TimeInterval
    ) {
        guard canPlayTimeline else { return }
        cancelTimelineStill()
        stopAudioPreview()
        stopShutterSoundPreview()
        previewErrorMessage = nil
        let renderer = timelinePlayback.prepare(urls: imageURLs, settings: currentRenderSettings)
        timelinePlayback.play(
            at: second, frameRange: frameRange, requestedAt: requestedAt, renderer: renderer,
            onAudioFailure: { [weak self] error in
                self?.audioStatusMessage = String(localized: "音频预览失败：\(error.localizedDescription)")
            }
        ) { [weak self] second, error in
            guard let self else { return }
            previewSecond = second
            if let error {
                let failedURL = Self.failedAssetURL(from: error, urls: imageURLs)
                let message = ExportFailureContext.from(
                    error: error,
                    failedAssetNames: failedURL.map { [$0.lastPathComponent] } ?? [],
                    logURL: nil,
                    stage: .preview
                ).displayHead
                previewErrorMessage = message
                previewStatusMessage = String(localized: "预览生成失败")
            }
        }
    }

    func pauseTimelinePlayback() {
        guard timelinePlayback.isPlaying else { return }
        if let second = timelinePlayback.cursor { previewSecond = second }
        timelinePlayback.pause()
    }

    func seekTimeline(to second: TimeInterval, syncAudio: Bool = true, interactive: Bool = false) {
        pauseTimelinePlayback()
        timelinePlayback.cancelScrubbing()
        if interactive {
            // Keep an in-flight render and coalesce rapid requests to the latest frame.
            timelineStillDebounceTask?.cancel()
            timelineStillDebounceTask = nil
        } else {
            cancelTimelineStill()
        }
        previewSecond = min(max(second, 0), previewMaxSecond)
        if syncAudio { syncAudioPreviewPosition() }
        if interactive {
            generatePreview()
        } else {
            schedulePreviewRegeneration()
        }
    }

    func invalidateTimelinePlayback() {
        pauseTimelinePlayback()
        cancelTimelineStill()
        timelinePlayback.invalidate()
        if timelineStillImage != nil { timelineStillImage = nil }
    }

    private func cancelTimelineStill() {
        timelineStillDebounceTask?.cancel()
        timelineStillDebounceTask = nil
        if pendingPreviewRequest?.useTimeline == true { pendingPreviewRequest = nil }
        if isRenderingTimelineStill { previewTask?.cancel() }
    }
}
