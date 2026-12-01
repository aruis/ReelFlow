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
    private var heldPhoto: (clip: Int, dimension: CGFloat, image: CGImage)?
    private var emptyCanvas: (dimension: CGFloat, image: CGImage)?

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
        try Task.checkCancellation()
        let snapshot = frames.snapshot(for: index)
        let heldClip = snapshot.layers.first.flatMap { layer in
            !settings.enableKenBurns && layer.opacity == 1 ? layer.clipIndex : nil
        }
        if snapshot.layers.isEmpty, let emptyCanvas, emptyCanvas.dimension == maxDimension {
            return emptyCanvas.image
        }
        if let heldClip, let heldPhoto, heldPhoto.clip == heldClip, heldPhoto.dimension == maxDimension {
            return heldPhoto.image
        }
        let layers = try await clips.layers(for: snapshot)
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
        if snapshot.layers.isEmpty {
            emptyCanvas = (maxDimension, result)
        } else if let heldClip {
            heldPhoto = (heldClip, maxDimension, result)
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
