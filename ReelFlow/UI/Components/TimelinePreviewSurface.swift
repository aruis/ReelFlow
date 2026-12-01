import CoreImage
import ImageIO
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import UniformTypeIdentifiers

struct TimelinePreviewSurface: NSViewRepresentable {
    let playback: TimelinePlayback
    let still: CGImage?
    let togglePlayback: (TimeInterval) -> Bool

    func makeNSView(context: Context) -> TimelinePreviewView {
        let view = TimelinePreviewView()
        view.playback = playback
        playback.surface = view
        return view
    }

    func updateNSView(_ view: TimelinePreviewView, context: Context) {
        view.togglePlayback = togglePlayback
        view.updateStill(still)
    }

    static func dismantleNSView(_ view: TimelinePreviewView, coordinator: ()) {
        view.detachWindowObservers()
        if view.playback?.surface === view {
            view.playback?.surface = nil
        }
    }
}

/// A drawable's presentedTime is in the host clock domain and is only
/// reported after the display server presents that drawable.
final class TimelinePreviewView: NSView, MTKViewDelegate, TimelinePlaybackSurface {
    weak var playback: TimelinePlayback?
    var togglePlayback: ((TimeInterval) -> Bool)?
    private var keyMonitor: Any?
    private let metalPresenter = TimelineMetalPresenter()
    private var metalView: MTKView? { metalPresenter?.view }
    private let restingView = NSView()
    private var restingLayer: CALayer? { restingView.layer }
    private var hasPresentedMetalFrame = false
    private var pending: FrameSubmission?
    private var presentationGeneration = 0
    private var nextSubmission = 0
    private var lastPresentedSubmission = 0
    private var displayUpdates = 0
    private var lastResult = "none"

    private struct FrameSubmission {
        let id: Int
        let frame: Int
        let generation: Int
        let image: CGImage
        let targetHost: TimeInterval?
        let captureURL: URL?
        let revision: Int
        let completion: @MainActor (TimeInterval?) -> Void
    }

    var isAvailableForPlayback: Bool {
        guard let window, window.isVisible, window.isOnActiveSpace, !window.isMiniaturized,
              window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor,
              !visibleRect.isEmpty, !bounds.isEmpty else { return false }
        return true
    }
    var displayMaxDimension: CGFloat {
        let scale = window?.backingScaleFactor ?? 1
        return max(bounds.width, bounds.height) * scale
    }

    var reportsPresentation: Bool { metalView != nil }
    private var still: CGImage?
    private var restingImage: CGImage?
    private var revision = 0

    init() {
        super.init(frame: .zero)
        if let metalView {
            metalView.delegate = self
            addSubview(metalView)
        }
        restingView.wantsLayer = true
        restingLayer?.contentsGravity = .resizeAspect
        addSubview(restingView)

    }

    required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        detachWindowObservers()
        super.viewWillMove(toWindow: newWindow)
        guard let newWindow else { return }
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowVisibilityChanged(_:)),
            name: NSWindow.didChangeOcclusionStateNotification, object: newWindow
        )
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak newWindow] event in
            guard let self, let newWindow, event.window === newWindow,
                  !isHiddenOrHasHiddenAncestor,
                  Self.isPlaybackShortcut(event, responder: newWindow.firstResponder),
                  let togglePlayback else { return event }
            if event.isARepeat { return nil }
            return togglePlayback(event.timestamp) ? nil : event
        }
    }

    static func isPlaybackShortcut(_ event: NSEvent, responder: NSResponder?) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        return event.keyCode == 49 && modifiers.isEmpty && !(responder is NSTextInputClient)
    }

    @objc private func windowVisibilityChanged(_ notification: Notification) {
        if isAvailableForPlayback {
            displayRestingImage()
        } else {
            abandonPresentation()
        }
    }

    func detachWindowObservers() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        abandonPresentation()
        metalView?.isPaused = true
    }

    override func layout() {
        super.layout()
        if let metalView, metalView.frame != bounds { metalView.frame = bounds }
        if restingView.frame != bounds { restingView.frame = bounds }
        displayRestingImage()
    }

    func updateStill(_ image: CGImage?) {
        guard still !== image else { return }
        still = image
        hold(image)
    }

    func hold(_ image: CGImage?) {
        revision += 1
        restingImage = image
        displayRestingImage()
    }

    func holdScrubFrame(_ image: CGImage?, frame: Int) {
        hold(image)
        #if DEBUG
        if let playback, !playback.isPlaying, !restingView.isHidden {
            TimelinePreviewDiagnostics.didApplyScrubFrame(
                frame, hasImage: restingLayer?.contents != nil,
                primaryButtonDown: NSEvent.pressedMouseButtons & 1 != 0
            )
        }
        #endif
    }

    func displayRestingImage() {
        guard playback?.isPlaying != true else { return }
        abandonPresentation()
        updateRestingLayer()
    }

    func presentInRestingLayer(_ image: CGImage) {
        if metalView?.isPaused == false {
            abandonPresentation()
            metalView?.isPaused = true
        }
        guard restingView.isHidden || restingImage !== image else { return }
        restingImage = image
        updateRestingLayer()
    }

    private func updateRestingLayer() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        restingLayer?.contents = restingImage
        restingLayer?.backgroundColor = restingImage == nil && still == nil && hasPresentedMetalFrame
            ? NSColor.windowBackgroundColor.cgColor : nil
        restingView.isHidden = false
        CATransaction.commit()
    }

    #if DEBUG
    var presentationState: String {
        "ordered=\(window?.isVisible == true) visible=\(window?.occlusionState.contains(.visible) == true) active-space=\(window?.isOnActiveSpace == true) key=\(window?.isKeyWindow == true) host=\(isAvailableForPlayback) display-updates=\(displayUpdates) result=\(lastResult)"
    }
    #endif

    func discardQueuedPresentation() {
        pending = nil
    }

    func abandonPresentation() {
        presentationGeneration += 1
        discardQueuedPresentation()
        // A missed drawable should not restart the display timer while the
        // next media sample is already being prepared.
        if playback?.isPlaying != true || !isAvailableForPlayback {
            metalView?.isPaused = true
        }
    }

    @discardableResult
    func present(
        _ image: CGImage,
        frame: Int,
        targetHost: TimeInterval? = nil,
        captureURL: URL? = nil,
        didPresent: @escaping @MainActor (TimeInterval?) -> Void
    ) -> Bool {
        guard pending == nil, isAvailableForPlayback else { return false }
        guard let metalView else {
            restingLayer?.contents = image
            restingView.isHidden = false
            restingImage = image
            didPresent(nil)
            return true
        }
        nextSubmission += 1
        pending = FrameSubmission(
            id: nextSubmission, frame: frame, generation: presentationGeneration, image: image,
            targetHost: targetHost, captureURL: captureURL,
            revision: revision, completion: didPresent
        )
        if !restingView.isHidden {
            restingView.isHidden = true
        }
        if metalView.isPaused {
            metalView.isPaused = false
        }
        return true
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        displayUpdates += 1
        guard let submission = pending, let presenter = metalPresenter, isAvailableForPlayback else { return }
        if let target = submission.targetHost, CACurrentMediaTime() + 0.009 < target { return }
        guard let drawable = view.currentDrawable else {
            lastResult = "no-drawable"
            return
        }
        pending = nil
        lastResult = "submitted"
        presenter.submit(submission.image, to: drawable, captureURL: submission.captureURL) { [weak self] time, result in
            Task { @MainActor [weak self] in
                guard let self, presentationGeneration == submission.generation else { return }
                lastResult = result
                #if DEBUG
                if time == nil {
                    TimelinePreviewDiagnostics.reportDeliveryIssue(
                        "submission=\(submission.id) media-frame=\(submission.frame) \(presentationState)"
                    )
                }
                #endif
                if submission.revision == revision, time != nil, submission.id > lastPresentedSubmission {
                    lastPresentedSubmission = submission.id
                    hasPresentedMetalFrame = true
                    restingImage = submission.image
                }
                submission.completion(time)
            }
        }
    }
}

private final class TimelineMetalPresenter {
    let view: MTKView
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue: any MTLCommandQueue
    private let context: CIContext

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.queue = queue
        context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        view = MTKView(frame: .zero, device: device)
        view.colorPixelFormat = .bgra8Unorm
        view.colorspace = colorSpace
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.isPaused = true
    }

    func submit(
        _ image: CGImage, to drawable: any CAMetalDrawable, captureURL: URL?,
        finished: @escaping @Sendable (TimeInterval?, String) -> Void
    ) {
        autoreleasepool {
            guard let buffer = queue.makeCommandBuffer() else {
                finished(nil, "no-command-buffer")
                return
            }
            let size = CGRect(x: 0, y: 0, width: drawable.texture.width, height: drawable.texture.height)
            let sample = CIImage(cgImage: image)
            let scale = min(size.width / sample.extent.width, size.height / sample.extent.height)
            let fitted = sample.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let centered = fitted.transformed(by: CGAffineTransform(
                translationX: (size.width - fitted.extent.width) / 2,
                y: (size.height - fitted.extent.height) / 2
            ))
            let output = centered.composited(over: CIImage(color: .black).cropped(to: size))
            context.render(output, to: drawable.texture, commandBuffer: buffer, bounds: size, colorSpace: colorSpace)
            #if DEBUG
            let readback = captureURL.flatMap { TimelineDrawableCapture(texture: drawable.texture, buffer: buffer, url: $0) }
            #endif
            drawable.addPresentedHandler { drawable in
                let time = drawable.presentedTime
                finished(time > 0 ? time : nil, time > 0 ? "presented" : "no-presentation-timestamp")
                #if DEBUG
                if time > 0 { readback?.write() }
                #endif
            }
            buffer.addCompletedHandler { buffer in
                if buffer.status == .error { finished(nil, "gpu-error") }
            }
            buffer.present(drawable)
            buffer.commit()
        }
    }
}

#if DEBUG
/// Copies the submitted drawable only for selected trace frames, before the
/// layer can recycle it. A file is written only after successful presentation.
private nonisolated struct TimelineDrawableCapture: @unchecked Sendable {
    private let pixels: any MTLBuffer
    private let width: Int
    private let height: Int
    private let stride: Int
    private let url: URL
    private static let queue = DispatchQueue(label: "ReelFlow.timeline-preview-capture", qos: .utility)

    init?(texture: any MTLTexture, buffer: any MTLCommandBuffer, url: URL) {
        width = texture.width
        height = texture.height
        stride = (width * 4 + 255) / 256 * 256
        self.url = url
        guard let pixels = texture.device.makeBuffer(length: stride * height, options: .storageModeShared),
              let blit = buffer.makeBlitCommandEncoder() else { return nil }
        self.pixels = pixels
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0,
            sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: pixels, destinationOffset: 0, destinationBytesPerRow: stride,
            destinationBytesPerImage: stride * height
        )
        blit.endEncoding()
    }

    func write() {
        Self.queue.async {
            let data = Data(bytes: pixels.contents(), count: stride * height)
            guard let provider = CGDataProvider(data: data as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: stride, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue).union(.byteOrder32Little),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  ),
                  let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.png.identifier as CFString, 1, nil
                  ) else { return }
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
    }
}
#endif
