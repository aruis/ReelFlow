import CoreImage
import Foundation

actor TimelinePreviewRenderer {
    nonisolated let frames: TimelineFrames
    private let canvasSize: CGSize
    private let assets: AssetProvider
    private let settings: RenderSettings
    private lazy var composer = FrameComposer(settings: settings)
    private lazy var clips = ClipCache(provider: assets, composer: composer, capacity: 4)
    private lazy var context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .outputColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .cacheIntermediates: false
    ])
    private let clipStarts: [TimeInterval]

    init(urls: [URL], settings: RenderSettings) {
        let timeline = TimelineEngine(itemCount: urls.count, settings: settings)
        frames = TimelineFrames(timeline: timeline, fps: settings.fps)
        clipStarts = timeline.clips.map(\.start)
        canvasSize = settings.outputSize
        assets = AssetProvider(
            urls: urls,
            targetMaxDimension: Int(min(max(canvasSize.width, canvasSize.height), 1280) * 1.4),
            capacity: 5,
            prefetchMaxConcurrent: 1
        )
        self.settings = settings
    }

    func frame(_ index: Int, maxDimension: CGFloat) async throws -> CGImage {
        let layers = try await clips.layers(for: frames.snapshot(for: index))
        try Task.checkCancellation()
        let scale = min(1, maxDimension / max(canvasSize.width, canvasSize.height))
        let image = composer.composeFrame(layerClips: layers)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let bounds = CGRect(
            x: 0, y: 0, width: max(1, (canvasSize.width * scale).rounded()),
            height: max(1, (canvasSize.height * scale).rounded())
        )
        guard let result = context.createCGImage(image, from: bounds) else {
            throw RenderEngineError.previewFailed(String(localized: "无法创建预览图像"))
        }
        return result
    }

    func neighboringClip(for frame: Int) -> Int {
        clipStarts.lastIndex { $0 <= frames.second(for: frame) } ?? 0
    }

    func prefetch(around clip: Int) async {
        await assets.prefetch(around: clip, radius: 1)
    }
}
