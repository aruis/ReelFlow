import CoreGraphics
import Testing
@testable import ReelFlow

@MainActor
struct TimelineFilmstripTests {
    @Test func transitionRangeIncludesFadeOutDipAndFadeIn() throws {
        let frames = makeFrames(clipCount: 20)
        let range = try #require(frames.transitionPreview(entering: 1))
        #expect(range == 36...119)
        #expect(frames.snapshot(for: range.lowerBound).layers.first?.clipIndex == 0)
        #expect(frames.snapshot(for: 76).layers.isEmpty)
        #expect(frames.snapshot(for: range.upperBound).layers.first?.clipIndex == 1)
        #expect(frames.snapshot(for: range.upperBound).layers.first?.opacity == 1)
        #expect(frames.neighboringPhoto(at: frames.second(for: range.upperBound)) == 1)
    }

    @Test func shortClipsLimitPaddingToTheAdjacentPhotos() throws {
        let timeline = TimelineEngine(itemCount: 4, imageDuration: 0.5, transitionDuration: 0.2, transitionDipDuration: 0.1)
        let frames = TimelineFrames(timeline: timeline, fps: 30)
        let range = try #require(frames.transitionPreview(entering: 2))
        #expect(range == 21...48)
        #expect(frames.snapshot(for: range.lowerBound).layers.first?.clipIndex == 1)
        #expect(frames.snapshot(for: range.upperBound).layers.first?.clipIndex == 2)

        let first = try #require(frames.transitionPreview(entering: 1))
        let last = try #require(frames.transitionPreview(entering: 3))
        #expect(first.lowerBound == 0)
        #expect(last.upperBound == frames.count - 1)
        #expect(frames.transitionPreview(entering: 0) == nil)
        #expect(frames.transitionPreview(entering: 4) == nil)
        #expect(makeFrames(clipCount: 1).transitionPreview(entering: 1) == nil)
    }

    @Test func lowFrameRateNeverExtendsThePreviewIntoTheNextClip() throws {
        let timeline = TimelineEngine(itemCount: 9, imageDuration: 0.2, transitionDuration: 0.18, transitionDipDuration: 0.15)
        let frames = TimelineFrames(timeline: timeline, fps: 1)
        let range = try #require(frames.transitionPreview(entering: 4))
        #expect(frames.second(for: range.upperBound) < timeline.clips[5].start)
        #expect(range.upperBound < frames.count)
    }

    @Test func hardCutUsesTheSameRealFrameTable() throws {
        let timeline = TimelineEngine(itemCount: 2, imageDuration: 1.5, transitionDuration: 0, transitionDipDuration: 0)
        let frames = TimelineFrames(timeline: timeline, fps: 30)
        let range = try #require(frames.transitionPreview(entering: 1))
        #expect(range == 15...75)
        #expect(frames.snapshot(for: 44).layers.first?.clipIndex == 0)
        #expect(frames.snapshot(for: 45).layers.first?.clipIndex == 1)
    }

    @Test func zoomKeepsThePointerTimeFixedAndScrollOnlyMovesTheViewport() {
        var viewport = TimelineViewport()
        let width: CGFloat = 600
        let x: CGFloat = 180
        let pointedTime = viewport.fraction(at: x, width: width)
        viewport.magnify(by: 4, anchor: x, width: width, maximum: 12)
        #expect(abs(viewport.fraction(at: x, width: width) - pointedTime) < 0.0001)
        #expect(viewport.visibleFraction == 0.25)

        let didScroll = viewport.scroll(by: 240, width: width)
        #expect(didScroll)
        let manuallyScrolled = viewport
        viewport.follow(0.98)
        #expect(viewport == manuallyScrolled)
        #expect(!viewport.followsPlayhead)

        viewport.reveal(0.98)
        #expect(viewport.followsPlayhead)
        #expect(viewport.origin == 0.75)
        viewport.follow(0.2)
        #expect(viewport.x(for: 0.2, width: width) >= 0)

        viewport.magnify(by: 0.1, anchor: x, width: width, maximum: 12)
        #expect(viewport == TimelineViewport())
        let scrolledWhileFitted = viewport.scroll(by: 100, width: width)
        #expect(!scrolledWhileFitted)
    }

    @Test func clickAndPlayheadDragHaveIndependentPlaybackState() {
        var pointer = TimelinePointerInteraction()
        let clickStartedDrag = pointer.update(startX: 40, playheadX: 50, startsInPhotoRow: false, distance: 0, wasPlaying: true)
        #expect(!clickStartedDrag)
        #expect(pointer.shouldSeekOnRelease(distance: 0))
        let clickResumesPlayback = pointer.finish()
        #expect(!clickResumesPlayback)

        let offHandlePressStartedDrag = pointer.update(startX: 40, playheadX: 50, startsInPhotoRow: false, distance: 0, wasPlaying: true)
        #expect(!offHandlePressStartedDrag)
        let offHandleMoveStartedDrag = pointer.update(startX: 40, playheadX: 40, startsInPhotoRow: false, distance: 18, wasPlaying: true)
        #expect(!offHandleMoveStartedDrag)
        #expect(!pointer.shouldSeekOnRelease(distance: 18))
        let offHandleDragResumesPlayback = pointer.finish()
        #expect(!offHandleDragResumesPlayback)

        let handlePressStartedDrag = pointer.update(startX: 51, playheadX: 50, startsInPhotoRow: false, distance: 0, wasPlaying: true)
        #expect(!handlePressStartedDrag)
        let playingDragStarted = pointer.update(startX: 51, playheadX: 64, startsInPhotoRow: false, distance: 8, wasPlaying: true)
        #expect(playingDragStarted)
        let playingDragContinued = pointer.update(startX: 51, playheadX: 62, startsInPhotoRow: false, distance: 13, wasPlaying: false)
        #expect(playingDragContinued)
        #expect(pointer.shouldSeekOnRelease(distance: 13))
        let playingDragResumesPlayback = pointer.finish()
        #expect(playingDragResumesPlayback)

        let pausedDragStarted = pointer.update(startX: 20, playheadX: 180, startsInPhotoRow: true, distance: 8, wasPlaying: false)
        #expect(pausedDragStarted)
        #expect(pointer.shouldSeekOnRelease(distance: 8))
        let pausedDragResumesPlayback = pointer.finish()
        #expect(!pausedDragResumesPlayback)
    }

    private func makeFrames(clipCount: Int) -> TimelineFrames {
        TimelineFrames(
            timeline: TimelineEngine(
                itemCount: clipCount, imageDuration: 2.5, transitionDuration: 0.6, transitionDipDuration: 0.18
            ),
            fps: 30
        )
    }
}
