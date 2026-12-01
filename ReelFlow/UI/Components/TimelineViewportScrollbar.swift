import SwiftUI

struct TimelineViewportScrollbar: View {
    @Binding var viewport: TimelineViewport
    let onScroll: () -> Void
    @State private var grabOffset: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let visible = viewport.visibleFraction
            let thumbWidth = min(max(width * visible, 20), width)
            let travel = max(width - thumbWidth, 1)
            let range = 1 - visible
            let thumbX = travel * viewport.origin / max(range, .ulpOfOne)

            Capsule()
                .fill(.secondary.opacity(0.12))
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(.secondary.opacity(grabOffset == nil ? 0.48 : 0.78))
                        .frame(width: thumbWidth, height: 7)
                        .offset(x: thumbX)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            if grabOffset == nil {
                                let relativeX = gesture.startLocation.x - thumbX
                                grabOffset = (0...thumbWidth).contains(relativeX) ? relativeX : thumbWidth / 2
                            }
                            let thumb = gesture.location.x - (grabOffset ?? 0)
                            viewport.move(to: thumb / travel * range)
                            onScroll()
                        }
                        .onEnded { _ in grabOffset = nil }
                )
        }
        .frame(height: 10)
        .accessibilityLabel("滚动时间轴")
        .accessibilityValue(Text(Double(viewport.origin / (1 - viewport.visibleFraction)).formatted(.percent.precision(.fractionLength(0)))))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: viewport.move(to: viewport.origin + viewport.visibleFraction / 2)
            case .decrement: viewport.move(to: viewport.origin - viewport.visibleFraction / 2)
            @unknown default: return
            }
            onScroll()
        }
        .accessibilityIdentifier("timeline_viewport_scrollbar")
    }
}
