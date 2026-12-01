#if DEBUG
import AppKit
import QuartzCore

/// Posts timed AppKit events to the regular workspace without requiring the UI automation daemon.
enum TimelineScrubVerification {
    private static let isEnabled = ProcessInfo.processInfo.arguments.contains("-timeline-preview-verify-scrub")
    private static var scheduled = false
    private static var adjustedWindow = false
    static weak var window: NSWindow?
    private static weak var inputView: NSView?
    private(set) static var driverButtonDown = false

    static func schedule(from view: NSView) {
        guard isEnabled, let window, view.window === window else { return }
        inputView = view
        guard !scheduled else { return }
        scheduled = true
        after(0.7) { beginWhenWindowIsReady(retries: 12) }
    }

    private static func beginWhenWindowIsReady(retries: Int) {
        guard let view = inputView, let window, view.window === window, window.isKeyWindow else {
            guard retries > 0 else {
                TimelinePreviewDiagnostics.write(
                    "timeline-scrub-verification failed active=\(NSApp.isActive) key=\(window?.isKeyWindow == true) input=\(inputView != nil)"
                )
                return
            }
            window?.makeKeyAndOrderFront(nil)
            after(0.5) { beginWhenWindowIsReady(retries: retries - 1) }
            return
        }
        if !adjustedWindow {
            adjustedWindow = true
            if !window.isZoomed { window.zoom(nil) }
            after(0.5) { beginWhenWindowIsReady(retries: retries) }
            return
        }
        let bounds = view.bounds
        let visible = view.visibleRect
        let y = bounds.maxY - 25
        guard visible.width > 150, (visible.minY...visible.maxY).contains(y) else {
            if retries > 0, view.scrollToVisible(CGRect(x: bounds.midX, y: y - 12, width: 1, height: 24)) {
                after(0.4) { beginWhenWindowIsReady(retries: retries - 1) }
            } else {
                TimelinePreviewDiagnostics.write(
                    "timeline-scrub-verification failed photo row is out of view bounds=\(bounds) visible=\(visible)"
                )
            }
            return
        }
        func point(at fraction: Double) -> CGPoint {
            view.convert(CGPoint(x: visible.minX + visible.width * fraction, y: y), to: nil)
        }

        TimelinePreviewDiagnostics.write("timeline-scrub-verification posting AppKit mouse events")
        drag(in: window, from: point(at: 0.31), to: point(at: 0.56), after: 0.1)
        after(1.65) { [weak window] in
            guard let window, let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: CACurrentMediaTime(),
                windowNumber: window.windowNumber, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49
            ) else { return }
            NSApp.postEvent(event, atStart: false)
        }
        drag(in: window, from: point(at: 0.49), to: point(at: 0.08), after: 1.7)
        after(3.4) {
            TimelinePreviewDiagnostics.write("timeline-scrub-verification done")
        }
    }

    private static func drag(in window: NSWindow, from start: CGPoint, to end: CGPoint, after delay: TimeInterval) {
        let steps = 16
        post(.leftMouseDown, point: start, in: window, after: delay)
        for step in 1...steps {
            let fraction = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y)
            post(.leftMouseDragged, point: point, in: window, after: delay + 0.11 + Double(step) * 0.035)
        }
        post(.leftMouseUp, point: end, in: window, after: delay + 1.35)
    }

    private static func post(_ type: NSEvent.EventType, point: CGPoint, in window: NSWindow, after delay: TimeInterval) {
        after(delay) { [weak window] in
            guard let window, let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: CACurrentMediaTime(),
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1
            ) else { return }
            driverButtonDown = type != .leftMouseUp
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        let timer = Timer(timeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        RunLoop.main.add(timer, forMode: .default)
        RunLoop.main.add(timer, forMode: .eventTracking)
    }
}
#endif
