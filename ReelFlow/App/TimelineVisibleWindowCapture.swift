#if DEBUG
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Samples WindowServer's composition of this app's ordinary preview window.
final class TimelineVisibleWindowCapture {
    private let view: TimelinePreviewView
    private let window: NSWindow
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let directory: URL
    private let originalSize: CGSize
    private var sampleCounts: [String: Int] = [:]

    init(view: TimelinePreviewView, directory: URL) async throws {
        guard let window = view.window, window.windowNumber > 0 else { throw CaptureError.windowUnavailable }
        let ownContent = try await SCShareableContent.currentProcess
        guard let target = ownContent.windows.first(where: {
            $0.windowID == CGWindowID(window.windowNumber) &&
            $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }) else { throw CaptureError.windowUnavailable }
        self.view = view
        self.window = window
        self.directory = directory
        originalSize = window.frame.size
        filter = SCContentFilter(desktopIndependentWindow: target)
        configuration = SCStreamConfiguration()
        configuration.width = Int((originalSize.width * window.backingScaleFactor).rounded())
        configuration.height = Int((originalSize.height * window.backingScaleFactor).rounded())
        configuration.ignoreShadowsSingleWindow = true
        configuration.showsCursor = false
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        TimelinePreviewDiagnostics.write("timeline-window source=screencapturekit-own-window window=\(window.windowNumber)")
    }

    func sample(_ group: TimelinePreviewDiagnostics.CaptureGroup, near frame: Int, readFrame: () -> Int?) async throws {
        guard frame < group.last || group.first == group.last else { return }
        let number = sampleCounts[group.name, default: 0] + 1
        guard number <= 2 else { return }
        let canObserve = NSApp.isActive && window.isKeyWindow && view.isAvailableForPlayback
        guard canObserve, window.frame.size == originalSize else { throw CaptureError.windowUnavailable }
        // Avoid queuing a second capture at the same media position.
        if number > 1, frame <= group.first + 2, group.first != group.last { return }
        let windowRect = window.convertToScreen(view.convert(view.bounds, to: nil))
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard NSApp.isActive, window.isKeyWindow, view.isAvailableForPlayback,
              window.frame.size == originalSize,
              window.convertToScreen(view.convert(view.bounds, to: nil)) == windowRect,
              let after = readFrame(), after >= frame, after - frame <= 5 else { return }

        let scaleX = CGFloat(image.width) / originalSize.width
        let scaleY = CGFloat(image.height) / originalSize.height
        let crop = CGRect(
            x: (windowRect.minX - window.frame.minX) * scaleX,
            y: (window.frame.maxY - windowRect.maxY) * scaleY,
            width: windowRect.width * scaleX,
            height: windowRect.height * scaleY
        ).integral
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard bounds.contains(crop), let preview = image.cropping(to: crop) else {
            throw CaptureError.invalidCrop("window=\(window.frame) preview=\(windowRect) pixels=\(bounds) crop=\(crop)")
        }
        let filename = "\(group.name)-\(number).png"
        let file = directory.appendingPathComponent(filename)
        guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.writeFailed
        }
        CGImageDestinationAddImage(destination, preview, nil)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.writeFailed }
        sampleCounts[group.name] = number
        // Allow for one recently submitted frame while the window server composes.
        let first = max(group.first, frame - 1)
        let last = min(group.last, after)
        TimelinePreviewDiagnostics.write(
            "timeline-window sample=\(group.name) file=\(filename) first=\(first) last=\(last) before=\(frame) after=\(after)"
        )
    }

    private enum CaptureError: LocalizedError {
        case windowUnavailable, writeFailed
        case invalidCrop(String)
        var errorDescription: String? {
            switch self {
            case .windowUnavailable: "The verification window is unavailable for visible capture"
            case .invalidCrop(let geometry): "The preview could not be located in its captured window (\(geometry))"
            case .writeFailed: "A window sample could not be saved"
            }
        }
    }
}
#endif
