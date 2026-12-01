import Foundation

struct TimelineLayer {
    let clipIndex: Int
    let opacity: Float
    let progress: Double
}

struct TimelineSnapshot {
    let layers: [TimelineLayer]
}

struct TimelineClip {
    let index: Int
    let start: TimeInterval
    let end: TimeInterval
    let duration: TimeInterval
}

struct TimelineEngine: Sendable {
    let clips: [TimelineClip]
    let transitionDuration: TimeInterval
    let transitionDipDuration: TimeInterval
    let totalDuration: TimeInterval

    nonisolated init(itemCount: Int, settings: RenderSettings) {
        self.init(
            itemCount: itemCount,
            imageDuration: settings.imageDuration,
            transitionDuration: settings.effectiveTransitionDuration,
            transitionDipDuration: settings.transitionDipDuration
        )
    }

    nonisolated init(
        itemCount: Int,
        imageDuration: TimeInterval,
        transitionDuration: TimeInterval,
        transitionDipDuration: TimeInterval = 0.18
    ) {
        precondition(itemCount > 0, "Timeline requires at least one item")
        precondition(imageDuration > 0)
        precondition(transitionDuration >= 0 && transitionDuration < imageDuration)

        self.transitionDuration = transitionDuration
        self.transitionDipDuration = max(0, transitionDipDuration)

        let stride = imageDuration + self.transitionDipDuration
        var built: [TimelineClip] = []
        built.reserveCapacity(itemCount)

        for index in 0..<itemCount {
            let start = TimeInterval(index) * stride
            built.append(TimelineClip(index: index, start: start, end: start + imageDuration, duration: imageDuration))
        }

        clips = built
        totalDuration = built.last?.end ?? imageDuration
    }

    nonisolated func snapshot(at time: TimeInterval) -> TimelineSnapshot {
        let lastClip = clips.count - 1
        let halfFadeDuration = transitionDuration / 2
        let active = clips.compactMap { clip -> TimelineLayer? in
            guard time >= clip.start, time < clip.end else { return nil }

            var opacity = 1.0
            if halfFadeDuration > 0 {
                if clip.index > 0, time < clip.start + halfFadeDuration {
                    let phase = (time - clip.start) / halfFadeDuration
                    opacity = min(opacity, min(max(phase, 0), 1))
                }
                if clip.index < lastClip, time > clip.end - halfFadeDuration {
                    let phase = (time - (clip.end - halfFadeDuration)) / halfFadeDuration
                    opacity = min(opacity, min(max(1 - phase, 0), 1))
                }
            }

            guard opacity > 0 else { return nil }
            let progress = min(max((time - clip.start) / clip.duration, 0), 1)
            return TimelineLayer(clipIndex: clip.index, opacity: Float(opacity), progress: progress)
        }

        return TimelineSnapshot(layers: active.sorted { $0.clipIndex < $1.clipIndex })
    }
}

/// The sample times and exclusive end of the constant-frame-rate MP4.
struct TimelineFrames: Sendable {
    let timeline: TimelineEngine
    let fps: Int32
    let count: Int

    nonisolated init(timeline: TimelineEngine, fps: Int32) {
        self.timeline = timeline
        self.fps = fps
        count = Int((timeline.totalDuration * Double(fps)).rounded(.up))
    }

    nonisolated var duration: TimeInterval { second(for: count) }

    nonisolated func second(for frame: Int) -> TimeInterval {
        Double(frame) / Double(fps)
    }

    nonisolated func index(at second: TimeInterval) -> Int {
        // A timestamp produced by second(for:) must round-trip even when the
        // division and subsequent multiplication lose a bit of precision.
        let position = min(max(second, 0), duration) * Double(fps)
        return min(Int((position + position.ulp).rounded(.down)), count - 1)
    }

    nonisolated func snapshot(for frame: Int) -> TimelineSnapshot {
        timeline.snapshot(at: second(for: frame))
    }
}
