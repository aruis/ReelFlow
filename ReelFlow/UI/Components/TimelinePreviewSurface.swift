import CoreImage
import ImageIO
import Metal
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
final class TimelinePreviewView: NSView {
    weak var playback: TimelinePlayback?
    var togglePlayback: ((TimeInterval) -> Bool)?
    private var keyMonitor: Any?
    private let metalPresenter = TimelineMetalPresenter()
    private var metalLayer: CAMetalLayer? { metalPresenter?.layer }
    private var activeSubmission: Int?
    private var nextSubmission = 0
    var reportsPresentation: Bool { metalLayer != nil }
    private var still: CGImage?
    private var restingImage: CGImage?
    private var imageOnSurface: CGImage?
    private var revision = 0

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        if let metalLayer {
            layer?.addSublayer(metalLayer)
        }
        layer?.contentsGravity = .resizeAspect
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
        if window?.occlusionState.contains(.visible) == true { displayRestingImage() }
    }

    func detachWindowObservers() {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 1
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        guard size.width > 0, size.height > 0 else { return }
        if let metalLayer, metalLayer.frame != bounds || metalLayer.drawableSize != size {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.frame = bounds
            metalLayer.drawableSize = size
            CATransaction.commit()
            imageOnSurface = nil
        }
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

    private func displayRestingImage() {
        guard playback?.isPlaying != true else { return }
        guard let restingImage else {
            setImageLayerHidden(true)
            imageOnSurface = nil
            return
        }
        guard imageOnSurface !== restingImage else { return }
        _ = present(restingImage) { _ in }
    }

    private func setImageLayerHidden(_ hidden: Bool) {
        guard let imageLayer = metalLayer ?? layer, imageLayer.isHidden != hidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.isHidden = hidden
        CATransaction.commit()
    }

    #if DEBUG
    var presentationState: String {
        "ordered=\(window?.isVisible == true) visible=\(window?.occlusionState.contains(.visible) == true) key=\(window?.isKeyWindow == true) size=\(bounds.size) metal=\(metalLayer?.drawableSize ?? .zero) pending=\(activeSubmission != nil)"
    }
    #endif

    func abandonPresentation() {
        activeSubmission = nil
    }

    @discardableResult
    func present(
        _ image: CGImage,
        captureURL: URL? = nil,
        didPresent: @escaping @MainActor (TimeInterval?) -> Void
    ) -> Bool {
        guard activeSubmission == nil, let window, window.isVisible, !window.isMiniaturized,
              bounds.width > 0, bounds.height > 0 else { return false }
        setImageLayerHidden(false)
        guard let metalPresenter else {
            layer?.contents = image
            restingImage = image
            imageOnSurface = image
            didPresent(nil)
            return true
        }

        nextSubmission += 1
        let submission = nextSubmission
        activeSubmission = submission
        let submittedRevision = revision
        let finished: @Sendable (TimeInterval?) -> Void = { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, activeSubmission == submission else { return }
                activeSubmission = nil
                if time != nil {
                    imageOnSurface = image
                    if revision == submittedRevision { restingImage = image }
                }
                didPresent(time)
                displayRestingImage()
            }
        }
        guard metalPresenter.submit(image, captureURL: captureURL, finished: finished) else {
            activeSubmission = nil
            return false
        }
        return true
    }
}

/// Core Animation owns the layer geometry on the main actor. The Metal
/// queue can wait for pooled drawables without blocking app input.
private nonisolated final class TimelineMetalPresenter: @unchecked Sendable {
    let layer: CAMetalLayer
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private let queue: any MTLCommandQueue
    private let context: CIContext
    private let submissions = DispatchQueue(label: "ReelFlow.timeline-preview-display", qos: .userInteractive)
    private let submissionSlot = DispatchSemaphore(value: 1)

    @MainActor
    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        self.queue = queue
        context = CIContext(mtlCommandQueue: queue, options: [.cacheIntermediates: false])
        layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = colorSpace
        layer.framebufferOnly = false
    }

    func submit(_ image: CGImage, captureURL: URL?, finished: @escaping @Sendable (TimeInterval?) -> Void) -> Bool {
        guard submissionSlot.wait(timeout: .now()) == .success else { return false }
        submissions.async {
            defer { self.submissionSlot.signal() }
            guard let drawable = self.layer.nextDrawable(), let buffer = self.queue.makeCommandBuffer() else {
                finished(nil)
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
            self.context.render(output, to: drawable.texture, commandBuffer: buffer, bounds: size, colorSpace: self.colorSpace)
            #if DEBUG
            let readback = captureURL.flatMap { TimelineDrawableCapture(texture: drawable.texture, buffer: buffer, url: $0) }
            #endif
            drawable.addPresentedHandler { drawable in
                let time = drawable.presentedTime
                finished(time > 0 ? time : nil)
                #if DEBUG
                if time > 0 { readback?.write() }
                #endif
            }
            buffer.addCompletedHandler { buffer in
                if buffer.status == .error { finished(nil) }
            }
            buffer.present(drawable)
            buffer.commit()
        }
        return true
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
