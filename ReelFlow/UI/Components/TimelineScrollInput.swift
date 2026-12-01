import AppKit
import SwiftUI

/// Handles only gestures over the strip so vertical workspace scrolling and text input keep their normal behavior.
struct TimelineScrollInput: NSViewRepresentable {
    var onPan: (CGFloat) -> Bool
    var onMagnify: (CGFloat, CGFloat) -> Bool

    func makeNSView(context: Context) -> InputView { InputView() }

    func updateNSView(_ view: InputView, context: Context) {
        view.onPan = onPan
        view.onMagnify = onMagnify
    }

    static func dismantleNSView(_ view: InputView, coordinator: ()) {
        view.removeMonitor()
    }

    final class InputView: NSView {
        var onPan: ((CGFloat) -> Bool)?
        var onMagnify: ((CGFloat, CGFloat) -> Bool)?
        private var monitor: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            #if DEBUG
            TimelineScrubVerification.schedule(from: self)
            #endif
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .magnify]) { [weak self] event in
                guard let self, let window, window === event.window else { return event }
                let point = convert(event.locationInWindow, from: nil)
                guard visibleRect.contains(point) else { return event }

                if event.type == .magnify {
                    return onMagnify?(max(0.1, 1 + event.magnification), point.x) == true ? nil : event
                }
                let horizontal = event.scrollingDeltaX
                let vertical = event.scrollingDeltaY
                if event.modifierFlags.contains(.option), vertical != 0 {
                    let scale: CGFloat = event.hasPreciseScrollingDeltas ? 0.012 : 0.18
                    return onMagnify?(exp(vertical * scale), point.x) == true ? nil : event
                }
                let delta = event.modifierFlags.contains(.shift) && horizontal == 0 ? vertical : horizontal
                guard abs(delta) >= abs(vertical) || event.modifierFlags.contains(.shift) else { return event }
                let scale: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 12
                return onPan?(-delta * scale) == true ? nil : event
            }
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
