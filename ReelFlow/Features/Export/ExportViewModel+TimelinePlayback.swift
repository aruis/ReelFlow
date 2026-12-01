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
        guard canPlayTimeline else { return }
        cancelTimelineStill()
        stopAudioPreview()
        stopShutterSoundPreview()
        previewErrorMessage = nil
        let renderer = timelinePlayback.prepare(urls: imageURLs, settings: currentRenderSettings)
        timelinePlayback.play(
            at: previewSecond, requestedAt: requestedAt, renderer: renderer,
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

    func seekTimeline(to second: TimeInterval, syncAudio: Bool = true) {
        pauseTimelinePlayback()
        cancelTimelineStill()
        previewSecond = min(max(second, 0), previewMaxSecond)
        if syncAudio { syncAudioPreviewPosition() }
        schedulePreviewRegeneration()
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
