import SwiftUI

struct SingleFramePreviewPanel: View {
    @ObservedObject var viewModel: ExportViewModel

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                previewSurface(
                    image: viewModel.previewImage,
                    targetAspectRatio: previewAspectRatio,
                    placeholderSystemImage: "photo",
                    placeholderText: String(localized: "尚未生成单帧预览"),
                    accessibilityIdentifier: "single_frame_preview_surface"
                )
            }
        }
    }

    private var previewAspectRatio: CGFloat {
        previewSurfaceAspectRatio(for: viewModel.previewImage, fallback: viewModel.currentRenderSettings.outputSize)
    }
}

struct VideoTimelinePreviewPanel: View {
    @ObservedObject var viewModel: ExportViewModel
    let playback: TimelinePlayback
    let frames: TimelineFrames?

    private var previewBlockedMessage: String? {
        guard !viewModel.imageURLs.isEmpty else { return nil }
        if let validationMessage = viewModel.validationMessage {
            return String(localized: "当前参数下无法刷新预览：\(validationMessage)")
        }
        if viewModel.isExporting {
            return String(localized: "导出进行中，时间轴预览暂不刷新。")
        }
        return viewModel.previewErrorMessage
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                ZStack {
                    if viewModel.timelineStillImage == nil {
                        previewSurface(
                            image: nil,
                            targetAspectRatio: previewAspectRatio,
                            placeholderSystemImage: "film",
                            placeholderText: String(localized: "尚未生成时间轴预览"),
                            accessibilityIdentifier: "timeline_preview_placeholder"
                        )
                    }
                    TimelinePreviewSurface(playback: playback, still: viewModel.timelineStillImage) {
                        guard viewModel.canPlayTimeline else { return false }
                        viewModel.toggleTimelinePlayback(requestedAt: $0)
                        return true
                    }
                    .aspectRatio(previewAspectRatio, contentMode: .fit)
                }
                .frame(maxWidth: .infinity, minHeight: 280)
                .accessibilityIdentifier("timeline_preview_surface")

                TimelineTransport(
                    viewModel: viewModel, playback: playback, frames: frames
                )
                if let previewBlockedMessage {
                    Text(previewBlockedMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear { viewModel.pauseTimelinePlayback() }
    }

    private var previewAspectRatio: CGFloat {
        previewSurfaceAspectRatio(for: nil, fallback: viewModel.currentRenderSettings.outputSize)
    }
}

private extension View {
    func previewSurface(
        image: CGImage?,
        targetAspectRatio: CGFloat,
        placeholderSystemImage: String,
        placeholderText: String,
        accessibilityIdentifier: String
    ) -> some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(targetAspectRatio, contentMode: .fit)
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .padding(.vertical, 4)
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))
                    .aspectRatio(targetAspectRatio, contentMode: .fit)
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .overlay {
                        VStack(spacing: 6) {
                            Image(systemName: placeholderSystemImage)
                            Text(placeholderText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}

private func previewSurfaceAspectRatio(for image: CGImage?, fallback size: CGSize) -> CGFloat {
    if let image, image.height > 0 {
        return CGFloat(image.width) / CGFloat(image.height)
    }

    guard size.width > 0, size.height > 0 else {
        return 16 / 9
    }
    return size.width / size.height
}
