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

        func displayRestingImage() {}
        func discardQueuedPresentation() {}
        func hold(_ image: CGImage?) { heldImage = image }
        func presentInRestingLayer(_ image: CGImage) { appKitImages.append(image) }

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
