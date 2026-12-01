import CoreGraphics
import Foundation

extension TimelineFrames {
    /// An inclusive range of real samples. A boundary belongs to the incoming clip.
    func transitionPreview(entering index: Int) -> ClosedRange<Int>? {
        guard index > 0, timeline.clips.indices.contains(index) else { return nil }
        let outgoing = timeline.clips[index - 1]
        let incoming = timeline.clips[index]
        let halfFade = timeline.transitionDuration / 2
        let begin = outgoing.end - halfFade
        let end = incoming.start + halfFade
        let previousFadeEnd = outgoing.start + (index > 1 ? halfFade : 0)
        let nextFadeStart = incoming.end - (index < timeline.clips.count - 1 ? halfFade : 0)
        let start = max(previousFadeEnd, begin - 1)
        let stop = min(nextFadeStart, end + 1)
        let first = min(indexAtOrAfter(start), self.index(at: begin))
        let last = max(first, self.index(at: stop))
        return first...last
    }

    func neighboringPhoto(at second: TimeInterval) -> Int {
        let sampledSecond = self.second(for: index(at: second))
        return max(firstClip(startingAfter: sampledSecond) - 1, 0)
    }

    func firstClip(startingAfter second: TimeInterval) -> Int {
        let clips = timeline.clips
        var lower = 0
        var upper = clips.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if clips[middle].start <= second {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return lower
    }

    private func indexAtOrAfter(_ second: TimeInterval) -> Int {
        let before = index(at: second)
        let sample = self.second(for: before)
        // Transition arithmetic can put an exact boundary one ULP past its sample time.
        return second - sample > second.ulp ? min(before + 1, count - 1) : before
    }
}

struct TimelineViewport: Equatable {
    private(set) var zoom: CGFloat = 1
    private(set) var origin: CGFloat = 0
    private(set) var followsPlayhead = true

    var visibleFraction: CGFloat { 1 / zoom }

    func fraction(at x: CGFloat, width: CGFloat) -> CGFloat {
        min(max(origin + x / max(width * zoom, 1), 0), 1)
    }

    func x(for fraction: CGFloat, width: CGFloat) -> CGFloat {
        (fraction - origin) * width * zoom
    }

    mutating func magnify(by factor: CGFloat, anchor x: CGFloat, width: CGFloat, maximum: CGFloat) {
        let anchor = fraction(at: x, width: width)
        let newZoom = min(max(zoom * factor, 1), maximum)
        guard newZoom != zoom else { return }
        zoom = newZoom
        origin = clampedOrigin(anchor - x / max(width * zoom, 1))
        followsPlayhead = zoom == 1
    }

    @discardableResult
    mutating func scroll(by delta: CGFloat, width: CGFloat) -> Bool {
        guard zoom > 1, delta != 0 else { return false }
        move(to: origin + delta / max(width * zoom, 1))
        return true
    }

    mutating func move(to start: CGFloat) {
        origin = clampedOrigin(start)
        followsPlayhead = false
    }

    mutating func follow(_ fraction: CGFloat) {
        guard followsPlayhead, fraction < origin || fraction > origin + 1 / zoom else { return }
        origin = clampedOrigin(fraction - 0.15 / zoom)
    }

    mutating func reveal(_ fraction: CGFloat) {
        followsPlayhead = true
        origin = clampedOrigin(fraction - 0.5 / zoom)
    }

    private func clampedOrigin(_ value: CGFloat) -> CGFloat {
        min(max(value, 0), 1 - 1 / zoom)
    }
}

struct TimelinePointerInteraction {
    static let dragThreshold: CGFloat = 3
    private var startedInScrubArea: Bool?
    private(set) var isDragging = false
    private(set) var wasPlaying = false

    mutating func update(
        startX: CGFloat, playheadX: CGFloat, startsInPhotoRow: Bool, distance: CGFloat, wasPlaying: Bool
    ) -> Bool {
        if startedInScrubArea == nil {
            startedInScrubArea = startsInPhotoRow || abs(startX - playheadX) <= 8
        }
        if !isDragging, startedInScrubArea == true, distance >= Self.dragThreshold {
            self.wasPlaying = wasPlaying
            isDragging = true
        }
        return isDragging
    }

    func shouldSeekOnRelease(distance: CGFloat) -> Bool {
        isDragging || distance < Self.dragThreshold
    }

    mutating func finish() -> Bool {
        let resume = isDragging && wasPlaying
        self = Self()
        return resume
    }
}
