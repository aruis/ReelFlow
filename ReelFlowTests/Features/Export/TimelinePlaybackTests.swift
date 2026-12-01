import AppKit
import Foundation
import Testing
@testable import ReelFlow

@MainActor
struct TimelinePlaybackTests {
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
