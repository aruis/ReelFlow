import AppKit
import Foundation
import ImageIO
import QuartzCore
import UniformTypeIdentifiers
import Testing
@testable import ReelFlow

@MainActor
struct TimelinePlaybackTests {
    @Test
    func terminalReceiptBudgetFollowsPlaybackEnd() {
        #expect(TimelinePlayback.Presentation.deadline(startedAt: 10, playbackEndsAt: nil) == 10.75)
        #expect(TimelinePlayback.Presentation.deadline(startedAt: 10, playbackEndsAt: 10.04) == 10.09)
        #expect(TimelinePlayback.Presentation.deadline(startedAt: 11, playbackEndsAt: 10.04) == 10.09)
        #expect(TimelinePlayback.Presentation.deadline(startedAt: 10, playbackEndsAt: 12) == 10.75)
    }

    @Test
    func presentationAcceptsDelayedReceiptAfterLaterAttemptsWereDiscarded() {
        let confirmation = TimelinePlayback.Presentation(requiresTimestamp: true)
        confirmation.receive(nil)
        confirmation.receive(0)
        #expect(!confirmation.isConfirmed)

        confirmation.receive(12.5)
        confirmation.receive(nil)
        confirmation.receive(12.8)
        #expect(confirmation.isConfirmed)
        #expect(confirmation.time == 12.5)
    }

    @Test
    func softwarePresentationDoesNotInventHardwareTimestamp() {
        let confirmation = TimelinePlayback.Presentation(requiresTimestamp: false)
        confirmation.receive(nil)
        #expect(confirmation.isConfirmed)
        #expect(confirmation.time == nil)
    }

    @Test
    func spaceDoesNotInterceptTextOrModifiedShortcuts() throws {
        let space = try #require(spaceEvent())
        let commandSpace = try #require(spaceEvent(modifiers: .command))
        #expect(TimelinePreviewView.isPlaybackShortcut(space, responder: nil))
        #expect(!TimelinePreviewView.isPlaybackShortcut(space, responder: NSTextView()))
        #expect(!TimelinePreviewView.isPlaybackShortcut(commandSpace, responder: nil))
    }

    private func spaceEvent(modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        )
    }

    @Test
    func editsReplaceTheSessionAndStopPlayback() throws {
        let viewModel = ExportViewModel()
        viewModel.imageURLs = [URL(fileURLWithPath: "/tmp/timeline-edit.jpg")]

        viewModel.toggleTimelinePlayback()
        let beforeSettings = try #require(viewModel.timelinePlayback.renderer)
        #expect(viewModel.timelinePlayback.isPlaying)

        viewModel.config.transitionDipDuration = 0.25
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.renderer == nil)

        viewModel.toggleTimelinePlayback()
        let beforeReplacement = try #require(viewModel.timelinePlayback.renderer)
        #expect(beforeSettings !== beforeReplacement)

        // A replacement can keep the same URL, so equality does not prove
        // that previously decoded pixels are valid.
        let sameURL = viewModel.imageURLs[0]
        viewModel.imageURLs[0] = sameURL
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.renderer == nil)
    }

    enum MissingReceipt: Equatable, Sendable { case none, initial, terminal }

    @Test(arguments: [MissingReceipt.none, .initial, .terminal])
    func boundedPlaybackHoldsTheIncomingFrameAndNormalPlaybackResumesFromIt(
        missingReceipt: MissingReceipt
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try makePlaybackModel(in: directory)
        let surface = PlaybackSink()
        viewModel.timelinePlayback.surface = surface
        let frames = try #require(viewModel.timelinePreviewFrames)
        let range = try #require(frames.transitionPreview(entering: 1))
        switch missingReceipt {
        case .none: break
        case .initial: surface.unconfirmedFrame = range.lowerBound
        case .terminal: surface.unconfirmedFrame = range.upperBound
        }

        viewModel.previewTimelineTransition(entering: 1)
        #expect(viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.cursor == frames.second(for: range.lowerBound))
        let renderer = try #require(viewModel.timelinePlayback.renderer)
        for _ in 0..<250 where viewModel.timelinePlayback.isPlaying {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.previewErrorMessage == nil)
        #expect(viewModel.previewSecond == frames.second(for: range.upperBound))
        #expect(surface.requestedFrames.first == range.lowerBound)
        #expect(surface.requestedFrames.allSatisfy(range.contains))
        switch missingReceipt {
        case .initial:
            #expect(surface.requestedFrames.last == range.lowerBound)
            #expect(surface.appKitImages.count > 1)
            let terminalImage = try #require(surface.appKitImages.last)
            #expect(surface.heldImage === terminalImage)
        case .none, .terminal:
            #expect(surface.requestedFrames.last == range.upperBound)
            #expect(surface.appKitImages.isEmpty)
            let terminalImage = try #require(surface.lastRequestedImage)
            #expect(surface.heldImage === terminalImage)
        }
        #expect(frames.snapshot(for: range.upperBound).layers.first?.clipIndex == 1)

        if missingReceipt == .initial { surface.unconfirmedFrame = range.upperBound + 1 }
        viewModel.toggleTimelinePlayback()
        #expect(viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.cursor == frames.second(for: range.upperBound))
        #expect(viewModel.timelinePlayback.renderer === renderer)
        if missingReceipt == .initial {
            let previousAppKitCount = surface.appKitImages.count
            for _ in 0..<150 where surface.appKitImages.count == previousAppKitCount {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(surface.appKitImages.count > previousAppKitCount)
            #expect(viewModel.previewErrorMessage == nil)
        }
        viewModel.pauseTimelinePlayback()

        let pausedFrame = frames.index(at: viewModel.previewSecond)
        viewModel.stepTimeline(by: -1)
        #expect(viewModel.previewSecond == frames.second(for: pausedFrame - 1))
        viewModel.stepTimeline(by: 1)
        #expect(viewModel.previewSecond == frames.second(for: pausedFrame))
        viewModel.invalidateTimelinePlayback()
    }

    @Test(arguments: [false, true])
    func scrubAppliesPhotoAndTransitionPixelsBeforeRelease(startsPlaying: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = try makePlaybackModel(in: directory)
        let surface = PlaybackSink()
        viewModel.timelinePlayback.surface = surface

        if startsPlaying {
            viewModel.toggleTimelinePlayback()
            let deadline = ContinuousClock.now + .seconds(3)
            while surface.requestedFrames.isEmpty, viewModel.timelinePlayback.isPlaying, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(!surface.requestedFrames.isEmpty)
        }
        #expect(viewModel.timelinePlayback.isPlaying == startsPlaying)
        viewModel.beginTimelineScrub()
        #expect(!viewModel.timelinePlayback.isPlaying)

        let outgoing = 6
        let fadeOut = 13
        let dip = 16
        let incoming = 24
        viewModel.scrubTimeline(to: outgoing)
        let outgoingImage = try await waitForScrubFrame(outgoing, on: surface)
        viewModel.scrubTimeline(to: fadeOut)
        let fadedImage = try await waitForScrubFrame(fadeOut, on: surface)

        surface.onScrubFrame = { [weak viewModel] frame in
            guard frame == dip else { return }
            for _ in 0..<40 {
                viewModel?.scrubTimeline(to: outgoing)
                viewModel?.scrubTimeline(to: dip)
            }
            viewModel?.scrubTimeline(to: incoming)
        }
        viewModel.scrubTimeline(to: dip)
        let incomingImage = try await waitForScrubFrame(incoming, on: surface)
        #expect(surface.scrubFrames.map(\.frame) == [outgoing, fadeOut, dip, incoming])
        let dipImage = try #require(surface.scrubFrames.first { $0.frame == dip }?.image)

        let renderer = try #require(viewModel.timelinePlayback.renderer)
        let outgoingPixels = try pixelSignature(of: outgoingImage)
        let fadedPixels = try pixelSignature(of: fadedImage)
        let dipPixels = try pixelSignature(of: dipImage)
        let incomingPixels = try pixelSignature(of: incomingImage)
        #expect(fadedPixels != outgoingPixels)
        #expect(fadedPixels != dipPixels)
        #expect(outgoingPixels != dipPixels)
        #expect(incomingPixels != dipPixels)
        #expect(outgoingPixels != incomingPixels)
        for applied in [(outgoing, outgoingPixels), (fadeOut, fadedPixels), (dip, dipPixels), (incoming, incomingPixels)] {
            let reference = try await renderer.frame(applied.0, maxDimension: surface.displayMaxDimension)
            #expect(try pixelSignature(of: reference) == applied.1)
        }
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.previewSecond == renderer.frames.second(for: incoming))

        viewModel.endTimelineScrub(resumingPlayback: startsPlaying)
        #expect(viewModel.timelinePlayback.isPlaying == startsPlaying)
        if startsPlaying {
            #expect(viewModel.timelinePlayback.cursor == renderer.frames.second(for: incoming))
        } else {
            let deadline = ContinuousClock.now + .seconds(3)
            while viewModel.timelineStillImage == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let finalImage = try #require(viewModel.timelineStillImage)
            #expect(try pixelSignature(of: finalImage) == incomingPixels)
        }
        viewModel.invalidateTimelinePlayback()
    }

    private func waitForScrubFrame(_ frame: Int, on surface: PlaybackSink) async throws -> CGImage {
        let deadline = ContinuousClock.now + .seconds(3)
        while surface.scrubFrames.last?.frame != frame, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(surface.scrubFrames.last?.frame == frame)
        return try #require(surface.scrubFrames.last?.image)
    }

    private func pixelSignature(of image: CGImage) throws -> [UInt8] {
        let width = 32
        let height = 18
        var channels = [UInt8](repeating: 0, count: width * height * 4)
        try channels.withUnsafeMutableBytes { bytes in
            let context = try #require(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return channels
    }

    private func makePlaybackModel(in directory: URL) throws -> ExportViewModel {
        let urls = try [NSColor.blue, .orange, .purple].enumerated().map { index, color in
            let url = directory.appending(path: "\(index).png")
            let bitmap = try #require(CGContext(
                data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            bitmap.setFillColor(color.cgColor)
            bitmap.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            let image = try #require(bitmap.makeImage())
            let output = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, image, nil)
            #expect(CGImageDestinationFinalize(output))
            return url
        }

        let viewModel = ExportViewModel()
        viewModel.config.imageDuration = 0.5
        viewModel.config.transitionDuration = 0.2
        viewModel.config.transitionDipDuration = 0.1
        viewModel.config.outputWidth = 640
        viewModel.config.outputHeight = 360
        viewModel.imageURLs = urls
        return viewModel
    }

    private final class PlaybackSink: TimelinePlaybackSurface {
        let isAvailableForPlayback = true
        let displayMaxDimension: CGFloat = 640
        let reportsPresentation = true
        let presentationState = "headless"
        var requestedFrames: [Int] = []
        var appKitImages: [CGImage] = []
        var heldImage: CGImage?
        var lastRequestedImage: CGImage?
        var unconfirmedFrame: Int?
        var scrubFrames: [(frame: Int, image: CGImage?)] = []
        var onScrubFrame: ((Int) -> Void)?

        func displayRestingImage() {}
        func discardQueuedPresentation() {}
        func hold(_ image: CGImage?) { heldImage = image }
        func presentInRestingLayer(_ image: CGImage) { appKitImages.append(image) }

        func holdScrubFrame(_ image: CGImage?, frame: Int) {
            hold(image)
            scrubFrames.append((frame, image))
            onScrubFrame?(frame)
        }

        func present(
            _ image: CGImage, frame: Int, targetHost: TimeInterval?, captureURL: URL?,
            didPresent: @escaping @MainActor (TimeInterval?) -> Void
        ) -> Bool {
            requestedFrames.append(frame)
            lastRequestedImage = image
            didPresent(frame == unconfirmedFrame ? nil : targetHost ?? CACurrentMediaTime())
            return true
        }
    }

    @Test
    func pausedSessionIsReusedAndScrubbingUsesMP4Duration() throws {
        let viewModel = ExportViewModel()
        viewModel.imageURLs = [
            URL(fileURLWithPath: "/tmp/timeline-1.jpg"),
            URL(fileURLWithPath: "/tmp/timeline-2.jpg")
        ]
        viewModel.config.imageDuration = 0.91
        viewModel.config.transitionDuration = 0.4
        viewModel.config.transitionDipDuration = 0.25

        viewModel.toggleTimelinePlayback()
        let renderer = try #require(viewModel.timelinePlayback.renderer)
        viewModel.pauseTimelinePlayback()
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.renderer === renderer)
        #expect(viewModel.previewMaxSecond == 63.0 / 30)

        viewModel.seekTimeline(to: 4)
        #expect(viewModel.previewSecond == 63.0 / 30)
        viewModel.toggleTimelinePlayback()
        #expect(viewModel.timelinePlayback.cursor == 0)
        #expect(viewModel.timelinePlayback.renderer === renderer)

        viewModel.setTimelinePreviewEnabled(false)
        #expect(!viewModel.timelinePlayback.isPlaying)
        #expect(viewModel.timelinePlayback.renderer == nil)
    }
}
