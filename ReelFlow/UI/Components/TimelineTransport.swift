import AppKit
import SwiftUI

struct TimelineTransport: View {
    @ObservedObject var viewModel: ExportViewModel
    @ObservedObject var playback: TimelinePlayback
    let frames: TimelineFrames?

    @State private var viewport = TimelineViewport()
    @State private var pointer = TimelinePointerInteraction()
    @State private var hoverX: CGFloat?
    @FocusState private var stripFocused: Bool

    private let photoHeight: CGFloat = 66
    private let audioHeight: CGFloat = 22
    private let edge: CGFloat = 7

    private var second: TimeInterval { playback.cursor ?? viewModel.previewSecond }
    private var duration: TimeInterval { frames?.duration ?? 0 }
    private var progress: CGFloat { duration > 0 ? second / duration : 0 }
    private var audioDuration: TimeInterval? {
        guard let duration = viewModel.selectedAudioDuration, duration > 0 else { return nil }
        return duration
    }

    private var stripHeight: CGFloat {
        photoHeight + (audioDuration == nil ? 0 : audioHeight)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let width = max(geometry.size.width - edge * 2, 1)
                HStack(spacing: 10) {
                    playButton
                    readout
                    if let frames { transitionControl(frames: frames) }
                    Spacer(minLength: 4)
                    viewportControls(width: width)
                }
            }
            .frame(height: 24)

            GeometryReader { geometry in
                filmstrip(width: max(geometry.size.width - edge * 2, 1))
            }
            .frame(height: stripHeight)

            ZStack {
                if viewport.zoom > 1 {
                    TimelineViewportScrollbar(viewport: $viewport) { hoverX = nil }
                }
            }
            .frame(height: 10)
            .padding(.horizontal, edge)
        }
        .onChange(of: progress) { _, newValue in
            viewport.follow(newValue)
        }
        .onChange(of: duration) { _, _ in
            viewport.reveal(progress)
            hoverX = nil
        }
        .onChange(of: viewModel.canPlayTimeline) { _, enabled in
            if !enabled { pointer = TimelinePointerInteraction() }
        }
    }

    private var playButton: some View {
        Button {
            viewModel.toggleTimelinePlayback()
        } label: {
            Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                .frame(minWidth: 20)
        }
        .disabled(!viewModel.canPlayTimeline)
        .accessibilityLabel(playback.isPlaying ? Text("暂停") : Text("播放"))
        .help(playback.isPlaying ? Text("暂停（空格）") : Text("播放（空格）"))
        .accessibilityIdentifier("timeline_preview_play")
    }

    private var readout: some View {
        HStack(spacing: 8) {
            Text(timeReadout)
                .accessibilityIdentifier("timeline_preview_duration")
            if let frames {
                Text(photoReadout(frames))
            }
        }
        .font(.caption.weight(.semibold))
        .monospacedDigit()
    }

    private var timeReadout: String {
        let format = Duration.TimeFormatStyle(pattern: .minuteSecond)
        return "\(Duration.seconds(second).formatted(format)) / \(Duration.seconds(duration).formatted(format))"
    }

    private func photoReadout(_ frames: TimelineFrames) -> String {
        String(localized: "第 \(frames.neighboringPhoto(at: second) + 1) / \(frames.timeline.clips.count) 张")
    }

    private func viewportControls(width: CGFloat) -> some View {
        HStack(spacing: 3) {
            Button {
                changeZoom(by: 1 / 1.6, at: controlAnchor(width: width), width: width)
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("缩小时间轴")
            .accessibilityLabel("缩小时间轴")
            .disabled(viewport.zoom <= 1)

            Button {
                changeZoom(by: 1.6, at: controlAnchor(width: width), width: width)
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("放大时间轴（按住 Option 滚动或双指捏合）")
            .accessibilityLabel("放大时间轴")
            .disabled(viewport.zoom >= maximumZoom(width: width) || frames == nil)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
    }

    private func filmstrip(width: CGFloat) -> some View {
        let playheadX = viewport.x(for: progress, width: width) + edge
        return ZStack(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.secondary.opacity(0.11))
                if let frames {
                    let visible = visiblePhotoIndices(frames: frames, width: width)
                    let showsIndividualTiles = photoPitch(frames: frames, width: width) >= 3
                    if showsIndividualTiles {
                        ForEach(visible.map { PhotoSlot(id: assetIdentity(at: $0), index: $0) }) { slot in
                            photoTile(slot.index, frames: frames, width: width)
                        }
                    } else {
                        compactPhotoTrack(frames: frames, width: width)
                    }
                    if let audioDuration {
                        TimelineWaveform(
                            samples: viewModel.audioWaveformSamples,
                            audioDuration: audioDuration,
                            duration: duration,
                            loops: viewModel.config.audioLoopEnabled,
                            viewport: viewport,
                            edge: edge
                        )
                        .frame(height: audioHeight - 3)
                        .offset(y: photoHeight + 1)
                        .accessibilityLabel("音频波形")
                    }
                    seekSurface(frames: frames, width: width, playheadX: playheadX)
                    if (0...width + edge * 2).contains(playheadX) {
                        playhead
                            .offset(x: playheadX - 5)
                    }
                }
            }
            .frame(width: width + edge * 2, height: stripHeight)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay {
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(stripFocused ? Color.accentColor : Color.secondary.opacity(0.16))
                    .allowsHitTesting(false)
            }
            .background {
                TimelineScrollInput(
                    onPan: { delta in
                        guard viewport.scroll(by: delta, width: width) else { return false }
                        hoverX = nil
                        return true
                    },
                    onMagnify: { factor, x in
                        guard frames != nil else { return false }
                        changeZoom(by: factor, at: min(max(x - edge, 0), width), width: width)
                        return true
                    }
                )
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hoverX = point.y < photoHeight && !pointer.isDragging ? point.x - edge : nil
                case .ended:
                    hoverX = nil
                }
            }
            if let frames, let hoverX, !pointer.isDragging, (0...width).contains(hoverX) {
                hoverPreview(at: hoverX, frames: frames, width: width)
            }
        }
    }

    private func compactPhotoTrack(frames: TimelineFrames, width: CGFloat) -> some View {
        Canvas { context, _ in
            let pitch = photoPitch(frames: frames, width: width)
            let interval = pitch * (4 / pitch).rounded(.up)
            let start = offset(for: 0, width: width).truncatingRemainder(dividingBy: interval)
            var edges = Path()
            for x in stride(from: start, through: width + edge, by: interval) where x >= edge {
                edges.move(to: CGPoint(x: x, y: 0))
                edges.addLine(to: CGPoint(x: x, y: photoHeight))
            }
            context.stroke(edges, with: .color(.secondary.opacity(0.28)))
        }
        .background(Color.secondary.opacity(0.07))
        .frame(height: photoHeight)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func photoTile(_ index: Int, frames: TimelineFrames, width: CGFloat) -> some View {
        let x = offset(for: frames.timeline.clips[index].start, width: width)
        let tileWidth = max(0, photoWidth(index, frames: frames, width: width) - 1)
        return ZStack {
            if tileWidth >= 6 {
                photo(at: index, height: photoHeight, fitsImage: tileWidth >= 54)
            } else {
                Rectangle().fill(Color.secondary.opacity(index.isMultiple(of: 2) ? 0.35 : 0.2))
            }
        }
        .frame(width: tileWidth, height: photoHeight)
        .overlay {
            if index == frames.neighboringPhoto(at: second) {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 1)
            }
        }
        .position(x: x + tileWidth / 2, y: photoHeight / 2)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    private func transitionControl(frames: TimelineFrames) -> some View {
        let current = frames.neighboringPhoto(at: second)
        let next = current + 1
        let clips = frames.timeline.clips
        return Button("预览下一处转场") {
            let boundary = (clips[current].end + clips[next].start) / 2
            viewport.reveal(CGFloat(boundary / duration))
            viewModel.previewTimelineTransition(entering: next)
        }
        .buttonStyle(.borderless)
        .font(.system(size: 12))
        .help("播放当前照片切换到下一张的片段，然后暂停")
        .accessibilityIdentifier("timeline_preview_next_transition")
        .disabled(!clips.indices.contains(next) || !viewModel.canPlayTimeline || playback.isPlaying || pointer.isDragging)
    }

    private var playhead: some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2)
                .frame(width: 10, height: 6)
            Rectangle()
                .frame(width: 2)
        }
        .frame(width: 10)
        .foregroundStyle(Color.accentColor)
        .shadow(color: .black.opacity(0.65), radius: 1)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func seekSurface(frames: TimelineFrames, width: CGFloat, playheadX: CGFloat) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        guard viewModel.canPlayTimeline else { return }
                        if !stripFocused { stripFocused = true }
                        let wasDragging = pointer.isDragging
                        guard pointer.update(
                            startX: gesture.startLocation.x, playheadX: playheadX,
                            startsInPhotoRow: gesture.startLocation.y < photoHeight,
                            distance: abs(gesture.translation.width), wasPlaying: playback.isPlaying
                        ) else { return }
                        if !wasDragging { viewModel.beginTimelineScrub() }
                        let target = frame(at: gesture.location.x, frames: frames, width: width)
                        if !wasDragging || viewModel.previewSecond != frames.second(for: target) {
                            viewModel.scrubTimeline(to: target)
                        }
                    }
                    .onEnded { gesture in
                        guard viewModel.canPlayTimeline else {
                            pointer = TimelinePointerInteraction()
                            return
                        }
                        let target = frame(at: gesture.location.x, frames: frames, width: width)
                        if pointer.isDragging {
                            if viewModel.previewSecond != frames.second(for: target) {
                                viewModel.scrubTimeline(to: target)
                            }
                            let shouldResume = pointer.finish()
                            #if DEBUG
                            TimelinePreviewDiagnostics.didReleaseScrub(
                                frame: target, willResumePlayback: shouldResume,
                                primaryButtonDown: NSEvent.pressedMouseButtons & 1 != 0
                            )
                            #endif
                            viewModel.endTimelineScrub(resumingPlayback: shouldResume)
                        } else {
                            let distance = hypot(gesture.translation.width, gesture.translation.height)
                            if pointer.shouldSeekOnRelease(distance: distance) {
                                viewModel.seekTimelineFrame(target)
                            }
                            _ = pointer.finish()
                        }
                    }
            )
            .focusable()
            .focused($stripFocused)
            .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { press in
                guard viewModel.canPlayTimeline,
                      press.modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return .ignored }
                viewModel.stepTimeline(by: press.key == .leftArrow ? -1 : 1)
                return .handled
            }
            .accessibilityLabel("照片时间轴")
            .accessibilityValue(Text(verbatim: "\(timeReadout), \(photoReadout(frames))"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: viewModel.stepTimeline(by: 1)
                case .decrement: viewModel.stepTimeline(by: -1)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("timeline_preview_slider")
    }

    @ViewBuilder
    private func hoverPreview(at x: CGFloat, frames: TimelineFrames, width: CGFloat) -> some View {
        let position = TimeInterval(viewport.fraction(at: x, width: width)) * duration
        let index = max(frames.firstClip(startingAfter: position) - 1, 0)
        if photoWidth(index, frames: frames, width: width) < 110 {
            photo(at: index, height: 116, fitsImage: true)
                .frame(width: 184, height: 116)
                .id(assetIdentity(at: index))
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7).strokeBorder(Color.secondary.opacity(0.4))
                }
                .shadow(radius: 5)
                .offset(x: min(max(x + edge - 92, 0), max(width + edge * 2 - 184, 0)), y: -122)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func photo(at index: Int, height: CGFloat, fitsImage: Bool) -> some View {
        let url = viewModel.imageURLs[index]
        return AssetThumbnailView(
            url: url, height: height, fitsImage: fitsImage,
            isMissing: viewModel.isProjectPhotoMissing(url), showsPlaceholder: true
        )
    }

    private struct PhotoSlot: Identifiable {
        let id: AnyHashable
        let index: Int
    }

    private func assetIdentity(at index: Int) -> AnyHashable {
        let url = viewModel.imageURLs[index]
        return viewModel.projectPhotos[url].map { AnyHashable($0.id) } ?? AnyHashable(url)
    }

    private func visiblePhotoIndices(frames: TimelineFrames, width: CGFloat) -> Range<Int> {
        // Include a neighbor on either side for boundary hit targets near the edge.
        let first = max(0, frames.firstClip(startingAfter: duration * viewport.fraction(at: 0, width: width)) - 2)
        let last = min(frames.timeline.clips.count,
                       frames.firstClip(startingAfter: duration * viewport.fraction(at: width, width: width)) + 1)
        return first..<last
    }

    private func photoPitch(frames: TimelineFrames, width: CGFloat) -> CGFloat {
        let pitch = frames.timeline.clips[0].duration + frames.timeline.transitionDipDuration
        return pitch / duration * width * viewport.zoom
    }

    private func photoWidth(_ index: Int, frames: TimelineFrames, width: CGFloat) -> CGFloat {
        let clip = frames.timeline.clips[index]
        return offset(for: clip.end, width: width) - offset(for: clip.start, width: width)
    }

    private func offset(for second: Double, width: CGFloat) -> CGFloat {
        viewport.x(for: second / duration, width: width) + edge
    }

    private func frame(at x: CGFloat, frames: TimelineFrames, width: CGFloat) -> Int {
        let second = viewport.fraction(at: x - edge, width: width) * duration
        return frames.index(at: second)
    }

    private func controlAnchor(width: CGFloat) -> CGFloat {
        let x = viewport.x(for: progress, width: width)
        return (0...width).contains(x) ? x : width / 2
    }

    private func maximumZoom(width: CGFloat) -> CGFloat {
        let photoDuration = frames?.timeline.clips.first?.duration ?? 1
        return max(4, duration / photoDuration * 155 / width)
    }

    private func changeZoom(by factor: CGFloat, at x: CGFloat, width: CGFloat) {
        viewport.magnify(by: factor, anchor: x, width: width, maximum: maximumZoom(width: width))
        hoverX = nil
    }
}
