import AVFoundation
import Combine
import QuartzCore
import Foundation

@MainActor
protocol TimelinePlaybackSurface: AnyObject {
    var isAvailableForPlayback: Bool { get }
    var displayMaxDimension: CGFloat { get }
    var reportsPresentation: Bool { get }
    #if DEBUG
    var presentationState: String { get }
    #endif

    func discardQueuedPresentation()
    func displayRestingImage()
    func hold(_ image: CGImage?)
    func presentInRestingLayer(_ image: CGImage)
    func holdScrubFrame(_ image: CGImage?, frame: Int)
    func present(
        _ image: CGImage, frame: Int, targetHost: TimeInterval?, captureURL: URL?,
        didPresent: @escaping @MainActor (TimeInterval?) -> Void
    ) -> Bool
}

@MainActor
final class TimelinePlayback: ObservableObject {
    @Published private(set) var isPlaying = false
    private(set) var cursor: TimeInterval?
    private var cursorPublishedAt: TimeInterval = 0
    weak var surface: (any TimelinePlaybackSurface)?

    private(set) var renderer: TimelinePreviewRenderer?
    private var task: Task<Void, Never>?
    private var scrubTask: Task<Void, Never>?
    private var queuedScrubFrame: Int?
    private var onScrubFinished: (() -> Void)?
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
        cancelScrubbing()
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
        if let displayedFrame {
            surface?.hold(displayedFrame)
        } else {
            surface?.displayRestingImage()
        }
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

    func beginScrubbing() {
        onScrubFinished = nil
        suspendPrefetch()
    }

    func scrub(to frame: Int, renderer: TimelinePreviewRenderer) {
        queuedScrubFrame = frame
        guard scrubTask == nil else { return }
        let resolution = min(highResolution, max(lowResolution, surface?.displayMaxDimension ?? lowResolution))
        scrubTask = Task(priority: .userInitiated) { [weak self] in
            await self?.renderScrubFrames(renderer: renderer, resolution: resolution)
        }
    }

    func finishScrubbing(_ onFinished: @escaping () -> Void) {
        if scrubTask == nil {
            onFinished()
        } else {
            onScrubFinished = onFinished
        }
    }

    func cancelScrubbing() {
        scrubTask?.cancel()
        scrubTask = nil
        queuedScrubFrame = nil
        onScrubFinished = nil
    }

    private func renderScrubFrames(renderer: TimelinePreviewRenderer, resolution: CGFloat) async {
        while !Task.isCancelled, let frame = queuedScrubFrame {
            queuedScrubFrame = nil
            let image = try? await renderer.frame(frame, maxDimension: resolution)
            guard !Task.isCancelled else { return }
            // Keep moving under continuous input, then render only the newest queued target.
            if queuedScrubFrame == frame { queuedScrubFrame = nil }
            surface?.holdScrubFrame(image, frame: frame)
        }
        guard !Task.isCancelled else { return }
        scrubTask = nil
        let onFinished = onScrubFinished
        onScrubFinished = nil
        onFinished?()
    }

    func play(
        at second: TimeInterval,
        frameRange: ClosedRange<Int>? = nil,
        requestedAt: TimeInterval,
        renderer: TimelinePreviewRenderer,
        onAudioFailure: @escaping @MainActor (Error) -> Void,
        onStop: @escaping @MainActor (TimeInterval, Error?) -> Void
    ) {
        guard !isPlaying else { return }
        cancelScrubbing()
        let frames = renderer.frames
        let selectedFrame = frames.index(at: second)
        let start = frameRange?.lowerBound ?? (second >= frames.duration ? 0 : selectedFrame)
        let last = frameRange?.upperBound ?? (frames.count - 1)
        let end = frames.second(for: frameRange == nil ? frames.count : last)
        cursor = frames.second(for: start)
        cursorPublishedAt = 0
        isPlaying = true

        let audioTask = self.audioTask
        task = Task(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                try await run(
                    from: start, through: last, until: end, showsStartFrame: frameRange != nil,
                    requestedAt: requestedAt, renderer: renderer,
                    audioTask: audioTask, onAudioFailure: onAudioFailure
                )
                try Task.checkCancellation()
                pause()
                onStop(end, nil)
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
        through last: Int,
        until end: TimeInterval,
        showsStartFrame: Bool,
        requestedAt: TimeInterval,
        renderer: TimelinePreviewRenderer,
        audioTask: Task<AVPlayer, Error>?,
        onAudioFailure: @MainActor (Error) -> Void
    ) async throws {
        guard surface?.isAvailableForPlayback == true else { throw SurfaceHidden() }
        let frames = renderer.frames
        let startSecond = frames.second(for: start)
        let audioStart = CMTime(value: Int64(start), timescale: frames.fps)
        let resolutionCeiling = min(highResolution, max(lowResolution, surface?.displayMaxDimension ?? highResolution))
        let firstFrame = audioTask == nil && !showsStartFrame ? min(start + 1, last) : start
        let initial = try await renderer.frame(firstFrame, maxDimension: resolutionCeiling)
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
        let firstPresentation = try await present(initial, frame: firstFrame, requestedAt: requestedAt)
        if firstPresentation == nil {
            try showInRestingLayer(initial)
            #if DEBUG
            TimelinePreviewDiagnostics.reportPresentationFallback(frame: firstFrame, reason: "initial-receipt-timeout")
            #endif
        }
        displayedFrame = initial
        let firstHost = firstPresentation?.time ?? CACurrentMediaTime()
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
            updateCursor(firstSecond, presentedAt: firstHost)
            TimelinePreviewDiagnostics.didPresent(
                frame: firstFrame, mediaTime: firstSecond, presentedAt: firstPresentation?.time,
                targetHost: firstHost, requestedAt: requestedAt, startFrame: start,
                firstAdvance: true, audioPlayer: player
            )
        }

        let endHost = startHost + end - startSecond
        let delivery = PlaybackDelivery(lastPresented: firstFrame, lastUpdateHost: firstHost)
        delivery.usesRestingLayer = firstPresentation == nil
        defer { delivery.active = false }
        var lastRequested = firstFrame
        let framePeriod = 1 / Double(frames.fps)
        while lastRequested < last {
            try Task.checkCancellation()
            guard surface?.isAvailableForPlayback == true else { throw SurfaceHidden() }
            let currentSecond = startSecond + CACurrentMediaTime() - startHost
            let index = min(max(lastRequested + 1, frames.index(at: currentSecond)), last)
            let mediaTime = frames.second(for: index)
            let targetHost = startHost + mediaTime - startSecond
            if delivery.lateFrames >= 3 { delivery.reducedResolution = true }
            let resolution = delivery.reducedResolution ? lowResolution : resolutionCeiling
            #if DEBUG
            let renderStarted = CACurrentMediaTime()
            #endif
            let image = try await renderer.frame(index, maxDimension: resolution)
            #if DEBUG
            let renderElapsed = CACurrentMediaTime() - renderStarted
            if renderElapsed > 1.5 * framePeriod {
                TimelinePreviewDiagnostics.reportSlowRender(frame: index, duration: renderElapsed)
            }
            #endif
            // Leave work queued ahead of the display refresh. A slow drawable
            // callback must not prevent preparation of the next media sample.
            let delay = targetHost - CACurrentMediaTime() - min(framePeriod, 0.025)
            if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
            try Task.checkCancellation()
            let record: @MainActor (TimeInterval?) -> Void = { [weak self] presentedAt in
                guard let self, delivery.active, index > delivery.lastPresented else { return }
                let updatedAt = presentedAt ?? CACurrentMediaTime()
                if updatedAt - targetHost > 1.5 * framePeriod {
                    delivery.lateFrames += 1
                } else {
                    delivery.lateFrames = 0
                }
                displayedFrame = image
                delivery.lastUpdateHost = updatedAt
                updateCursor(mediaTime, presentedAt: updatedAt)
                TimelinePreviewDiagnostics.didPresent(
                    frame: index, mediaTime: mediaTime, presentedAt: presentedAt, targetHost: targetHost,
                    requestedAt: requestedAt, startFrame: start, firstAdvance: delivery.lastPresented == start,
                    audioPlayer: player
                )
                delivery.lastPresented = index
            }
            // A held photo may be pixel-identical for seconds. Only change
            // presentation paths once there is different content to show.
            let drawableStalled = delivery.lastPresented > start &&
                CACurrentMediaTime() - delivery.lastUpdateHost >= 0.5 && displayedFrame !== image
            if delivery.usesRestingLayer || (drawableStalled && index != last) {
                let switched = !delivery.usesRestingLayer
                delivery.usesRestingLayer = true
                try await presentInRestingLayer(image, at: targetHost)
                if switched {
                    #if DEBUG
                    TimelinePreviewDiagnostics.reportPresentationFallback(frame: index, reason: "drawable-stalled")
                    #endif
                }
                record(nil)
            } else if delivery.lastPresented == start || index == last {
                let terminalEnd = index == last && delivery.lastPresented > start ? endHost : nil
                let presentation = try await present(
                    image, frame: index, requestedAt: requestedAt, targetHost: targetHost, playbackEndsAt: terminalEnd
                )
                if let presentation {
                    record(presentation.time)
                } else if delivery.lastPresented == start {
                    delivery.usesRestingLayer = true
                    try await presentInRestingLayer(image, at: targetHost)
                    #if DEBUG
                    TimelinePreviewDiagnostics.reportPresentationFallback(frame: index, reason: "first-advance-receipt-timeout")
                    #endif
                    record(nil)
                } else {
                    // Preserve the endpoint in the resting layer even if its drawable
                    // was not confirmed. Older in-flight frames must not replace it.
                    delivery.active = false
                    displayedFrame = image
                    #if DEBUG
                    TimelinePreviewDiagnostics.reportDeliveryIssue("sample=\(index) resting-frame-without-confirmation")
                    #endif
                }
            } else {
                let captureURL = TimelinePreviewDiagnostics.captureURL(for: index, requestedAt: requestedAt)
                let deadline = targetHost + min(framePeriod, 0.012)
                repeat {
                    try Task.checkCancellation()
                    guard let surface, surface.isAvailableForPlayback else { throw SurfaceHidden() }
                    if surface.present(
                        image, frame: index, targetHost: targetHost, captureURL: captureURL,
                        didPresent: { [weak surface] time in
                            guard delivery.active, !delivery.usesRestingLayer, index > delivery.lastPresented else { return }
                            if time != nil || surface?.reportsPresentation == false {
                                record(time)
                            } else {
                                delivery.lateFrames += 1
                            }
                        }
                    ) { break }
                    if CACurrentMediaTime() >= deadline {
                        delivery.lateFrames += 1
                        #if DEBUG
                        TimelinePreviewDiagnostics.reportDeliveryIssue("sample=\(index) pending-deadline \(surface.presentationState)")
                        #endif
                        break
                    }
                    try await Task.sleep(for: .milliseconds(2))
                } while true
            }
            if index == last { break }
            lastRequested = index
            await prefetch(around: index, in: renderer)
        }
        let remaining = endHost - CACurrentMediaTime()
        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
    }

    private func presentInRestingLayer(_ image: CGImage, at targetHost: TimeInterval) async throws {
        let remaining = targetHost - CACurrentMediaTime()
        if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
        try Task.checkCancellation()
        try showInRestingLayer(image)
    }

    private func showInRestingLayer(_ image: CGImage) throws {
        guard let surface, surface.isAvailableForPlayback else { throw SurfaceHidden() }
        surface.presentInRestingLayer(image)
    }

    private func updateCursor(_ second: TimeInterval, presentedAt: TimeInterval) {
        // Keep an exact position for pause and seek without making SwiftUI
        // lay out the workspace on each Metal presentation callback.
        if presentedAt - cursorPublishedAt >= 0.08 {
            objectWillChange.send()
            cursorPublishedAt = presentedAt
        }
        cursor = second
    }

    private func prefetch(around frame: Int, in renderer: TimelinePreviewRenderer) async {
        let clip = await renderer.neighboringClip(for: frame)
        guard !Task.isCancelled, self.renderer === renderer, clip != prefetchedClip else { return }
        prefetchedClip = clip
        prefetchTask?.cancel()
        prefetchTask = Task(priority: .utility) { await renderer.prefetch(around: clip) }
    }

    private func present(
        _ image: CGImage, frame: Int, requestedAt: TimeInterval,
        targetHost: TimeInterval? = nil, playbackEndsAt: TimeInterval? = nil
    ) async throws -> Presentation? {
        guard let view = surface, view.isAvailableForPlayback else { throw SurfaceHidden() }
        let confirmation = Presentation(requiresTimestamp: view.reportsPresentation)
        let deadline = Presentation.deadline(startedAt: CACurrentMediaTime(), playbackEndsAt: playbackEndsAt)
        let captureURL = TimelinePreviewDiagnostics.captureURL(for: frame, requestedAt: requestedAt)
        var nextSubmission = CACurrentMediaTime()
        defer { view.discardQueuedPresentation() }
        while CACurrentMediaTime() < deadline {
            try Task.checkCancellation()
            guard surface === view, view.isAvailableForPlayback else { throw SurfaceHidden() }
            if confirmation.isConfirmed { return confirmation }

            // The drawable may have been shown before its receipt was delivered.
            // Keep the same confirmation while giving the compositor a new drawable.
            let now = CACurrentMediaTime()
            if now >= nextSubmission,
               view.present(image, frame: frame, targetHost: targetHost, captureURL: captureURL, didPresent: confirmation.receive) {
                nextSubmission = now + 1.0 / 30.0
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        try Task.checkCancellation()
        if confirmation.isConfirmed { return confirmation }

        #if DEBUG
        TimelinePreviewDiagnostics.reportPresentationTimeout(frame: frame, details: view.presentationState)
        #endif
        return nil
    }

    private final class PlaybackDelivery {
        var active = true
        var lastPresented: Int
        var lastUpdateHost: TimeInterval
        var usesRestingLayer = false
        var lateFrames = 0
        var reducedResolution = false

        init(lastPresented: Int, lastUpdateHost: TimeInterval) {
            self.lastPresented = lastPresented
            self.lastUpdateHost = lastUpdateHost
        }
    }

    private struct SurfaceHidden: Error {}

    final class Presentation {
        private let requiresTimestamp: Bool
        private(set) var isConfirmed = false
        private(set) var time: TimeInterval?

        init(requiresTimestamp: Bool) {
            self.requiresTimestamp = requiresTimestamp
        }

        static func deadline(startedAt: TimeInterval, playbackEndsAt: TimeInterval?) -> TimeInterval {
            let retryDeadline = startedAt + 0.75
            guard let playbackEndsAt else { return retryDeadline }
            // Leave a few display refreshes for delivery at the end without
            // extending the endpoint by the full startup retry window.
            return min(retryDeadline, playbackEndsAt + 0.05)
        }

        func receive(_ timestamp: TimeInterval?) {
            guard !isConfirmed, timestamp.map({ $0 > 0 }) ?? !requiresTimestamp else { return }
            time = timestamp
            isConfirmed = true
        }
    }
}
