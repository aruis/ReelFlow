import AVFoundation
import Combine
import QuartzCore
import Foundation

@MainActor
final class TimelinePlayback: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var cursor: TimeInterval?
    weak var surface: TimelinePreviewView?

    private(set) var renderer: TimelinePreviewRenderer?
    private var task: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var prefetchedClip: Int?
    private var audioTask: Task<AVPlayer, Error>?
    private var displayedFrame: CGImage?
    private var audioPlayer: AVPlayer?
    private let highResolution: CGFloat = 1280
    private let lowResolution: CGFloat = 640

    func prepare(urls: [URL], settings: RenderSettings) -> TimelinePreviewRenderer {
        if let renderer { return renderer }
        let renderer = TimelinePreviewRenderer(urls: urls, settings: settings)
        self.renderer = renderer
        if settings.audioTrack != nil || settings.shutterSoundTrack != nil {
            audioTask = Task(priority: .utility) {
                let frames = renderer.frames
                let composition = AVMutableComposition()
                let duration = CMTime(value: Int64(frames.count), timescale: frames.fps)
                let mix = try await AudioMuxer.makeAudioMix(
                    in: composition,
                    duration: duration,
                    backgroundTrack: settings.audioTrack,
                    shutterTrack: settings.shutterSoundTrack,
                    shutterTimes: frames.timeline.clips.map(\.start)
                )
                try Task.checkCancellation()
                let mixedDuration = try await composition.load(.duration)
                if mixedDuration < duration {
                    composition.insertEmptyTimeRange(CMTimeRange(start: mixedDuration, end: duration))
                }
                let item = AVPlayerItem(asset: composition)
                item.audioMix = mix
                let player = AVPlayer(playerItem: item)
                player.automaticallyWaitsToMinimizeStalling = false
                return player
            }
        }
        return renderer
    }

    func invalidate() {
        pause()
        suspendPrefetch()
        audioTask?.cancel()
        audioTask = nil
        renderer = nil
        displayedFrame = nil
        surface?.hold(nil)
    }

    func suspendPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedClip = nil
    }

    func pause() {
        guard isPlaying else { return }
        task?.cancel()
        task = nil
        audioPlayer?.pause()
        audioPlayer = nil
        isPlaying = false
        cursor = nil
        if let displayedFrame { surface?.hold(displayedFrame) }
        displayedFrame = nil
    }

    func stillFrame(at second: TimeInterval, renderer: TimelinePreviewRenderer) async throws -> CGImage {
        let frame = renderer.frames.index(at: second)
        let image = try await renderer.frame(frame, maxDimension: highResolution)
        try Task.checkCancellation()
        if self.renderer === renderer {
            await prefetch(around: frame, in: renderer)
        }
        return image
    }

    func play(
        at second: TimeInterval,
        requestedAt: TimeInterval,
        renderer: TimelinePreviewRenderer,
        onAudioFailure: @escaping @MainActor (Error) -> Void,
        onStop: @escaping @MainActor (TimeInterval, Error?) -> Void
    ) {
        guard !isPlaying else { return }
        let frames = renderer.frames
        let selectedFrame = frames.index(at: second)
        let start = second >= frames.duration ? 0 : selectedFrame
        cursor = frames.second(for: start)
        isPlaying = true

        let audioTask = self.audioTask
        task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await run(
                    from: start, requestedAt: requestedAt, renderer: renderer,
                    audioTask: audioTask, onAudioFailure: onAudioFailure
                )
                try Task.checkCancellation()
                pause()
                onStop(frames.duration, nil)
            } catch {
                guard !Task.isCancelled else { return }
                let stoppedAt = cursor ?? second
                pause()
                onStop(stoppedAt, error is SurfaceHidden ? nil : error)
            }
        }
    }

    private func run(
        from start: Int,
        requestedAt: TimeInterval,
        renderer: TimelinePreviewRenderer,
        audioTask: Task<AVPlayer, Error>?,
        onAudioFailure: @MainActor (Error) -> Void
    ) async throws {
        guard surface?.isAvailableForPlayback == true else { throw SurfaceHidden() }
        let frames = renderer.frames
        let startSecond = frames.second(for: start)
        let audioStart = CMTime(value: Int64(start), timescale: frames.fps)
        let firstFrame = audioTask == nil ? min(start + 1, frames.count - 1) : start
        let initial = try await renderer.frame(firstFrame, maxDimension: highResolution)
        await prefetch(around: firstFrame, in: renderer)
        let player: AVPlayer?
        do {
            let prepared = try await audioTask?.value
            if let prepared {
                _ = await prepared.seek(to: audioStart, toleranceBefore: .zero, toleranceAfter: .zero)
                if let error = prepared.currentItem?.error { throw error }
                if prepared.status == .readyToPlay {
                    _ = await prepared.preroll(atRate: 1)
                }
            }
            player = prepared
        } catch {
            try Task.checkCancellation()
            onAudioFailure(error)
            player = nil
        }
        try Task.checkCancellation()
        guard let firstPresentation = try await present(initial, frame: firstFrame, requestedAt: requestedAt, retry: true) else {
            throw RenderEngineError.previewFailed(String(localized: "无法显示时间轴预览"))
        }
        displayedFrame = initial
        let firstHost = firstPresentation.time ?? CACurrentMediaTime()
        let firstSecond = frames.second(for: firstFrame)
        let startHost = player == nil ? firstHost - (firstSecond - startSecond) : CACurrentMediaTime() + 0.01
        if let player {
            audioPlayer = player
            player.setRate(
                1, time: audioStart,
                atHostTime: CMTime(seconds: startHost, preferredTimescale: 1_000_000_000)
            )
        }
        if firstFrame > start {
            cursor = firstSecond
            TimelinePreviewDiagnostics.didPresent(
                frame: firstFrame, mediaTime: firstSecond, presentedAt: firstPresentation.time,
                targetHost: firstHost, requestedAt: requestedAt, startFrame: start,
                firstAdvance: true, audioPlayer: player
            )
        }

        var lastRequested = firstFrame
        var lastPresented = firstFrame
        var resolution = highResolution
        var lateFrames = 0
        var nextFrame: (index: Int, task: Task<CGImage, Error>)?
        defer { nextFrame?.task.cancel() }
        while lastRequested < frames.count - 1 {
            try Task.checkCancellation()
            let currentSecond = startSecond + CACurrentMediaTime() - startHost
            let index = max(lastRequested + 1, frames.index(at: currentSecond))
            let targetHost = startHost + frames.second(for: index) - startSecond
            let image: CGImage
            if let nextFrame, nextFrame.index == index {
                image = try await nextFrame.task.value
            } else {
                nextFrame?.task.cancel()
                image = try await renderer.frame(index, maxDimension: resolution)
            }
            nextFrame = nil
            if index + 1 < frames.count {
                // Prepare one frame while Core Animation presents this one.
                // An outdated request can be discarded when the clock skips ahead.
                nextFrame = (index + 1, Task(priority: .userInitiated) { [resolution] in
                    try await renderer.frame(index + 1, maxDimension: resolution)
                })
            }
            // Submit just ahead of the target so the GPU can finish before the next refresh.
            let delay = targetHost - CACurrentMediaTime() - 0.033
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            let presentation = try await present(
                image, frame: index, requestedAt: requestedAt, targetHost: targetHost,
                retry: lastPresented == start || index == frames.count - 1
            )
            if presentation == nil, lastPresented == start {
                throw RenderEngineError.previewFailed(String(localized: "无法显示时间轴预览"))
            }
            lastRequested = index
            let host = presentation?.time ?? CACurrentMediaTime()
            if presentation == nil || host - targetHost > 1.5 / Double(frames.fps) {
                lateFrames += 1
                if lateFrames == 3 {
                    resolution = lowResolution
                    nextFrame?.task.cancel()
                    nextFrame = nil
                }
            } else {
                lateFrames = 0
            }

            if let presentation {
                displayedFrame = image
                cursor = frames.second(for: index)
                TimelinePreviewDiagnostics.didPresent(
                    frame: index, mediaTime: frames.second(for: index),
                    presentedAt: presentation.time, targetHost: targetHost,
                    requestedAt: requestedAt, startFrame: start, firstAdvance: lastPresented == start,
                    audioPlayer: player
                )
                lastPresented = index
            } else if index == frames.count - 1 {
                // The final frame remains available when an occluded window
                // becomes visible again.
                displayedFrame = image
            }
            await prefetch(around: index, in: renderer)
        }
        let remaining = startHost + frames.duration - startSecond - CACurrentMediaTime()
        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
    }

    private func prefetch(around frame: Int, in renderer: TimelinePreviewRenderer) async {
        let clip = await renderer.neighboringClip(for: frame)
        guard !Task.isCancelled, self.renderer === renderer, clip != prefetchedClip else { return }
        prefetchedClip = clip
        prefetchTask?.cancel()
        prefetchTask = Task(priority: .utility) { await renderer.prefetch(around: clip) }
    }

    private func present(
        _ image: CGImage, frame: Int, requestedAt: TimeInterval, targetHost: TimeInterval? = nil, retry: Bool
    ) async throws -> Presentation? {
        var presentation = Presentation()
        let deadline = CACurrentMediaTime() + (retry ? 0.5 : 0.09)
        let captureURL = TimelinePreviewDiagnostics.captureURL(for: frame, requestedAt: requestedAt)
        var submitted = false
        var submittedAt = TimeInterval.zero
        while CACurrentMediaTime() < deadline {
            try Task.checkCancellation()
            guard surface?.isAvailableForPlayback == true else { throw SurfaceHidden() }
            if !submitted, let surface {
                let pending = presentation
                submitted = surface.present(image, targetHost: targetHost, captureURL: captureURL) { time in
                    pending.time = time
                    pending.completed = true
                }
                if submitted { submittedAt = CACurrentMediaTime() }
            }
            if submitted, !presentation.completed, CACurrentMediaTime() - submittedAt > 0.12 {
                surface?.abandonPresentation()
                presentation = Presentation()
                submitted = false
            }
            if presentation.completed {
                if presentation.time != nil || surface?.reportsPresentation != true {
                    try Task.checkCancellation()
                    return presentation
                }
                guard retry else { return nil }
                // The compositor can discard a drawable during a layer update.
                // Try the frame again instead of advancing past an unseen frame.
                presentation = Presentation()
                submitted = false
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        surface?.abandonPresentation()
        guard retry else { return nil }
        #if DEBUG
        TimelinePreviewDiagnostics.reportPresentationTimeout(frame: frame, details: surface?.presentationState ?? "no surface")
        #endif
        return nil
    }

    private struct SurfaceHidden: Error {}

    private final class Presentation {
        var completed = false
        var time: TimeInterval?
    }
}
