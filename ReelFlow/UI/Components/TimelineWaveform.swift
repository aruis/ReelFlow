import SwiftUI

struct TimelineWaveform: View {
    let samples: [CGFloat]
    let audioDuration: Double
    let duration: Double
    let loops: Bool
    let viewport: TimelineViewport
    let edge: CGFloat

    var body: some View {
        Canvas { context, size in
            let width = max(size.width - edge * 2, 1)
            var bars = Path()
            for x in stride(from: CGFloat(1), to: width, by: 3) {
                let second = viewport.fraction(at: x, width: width) * duration
                if !loops, second >= audioDuration { break }
                let fraction = second.truncatingRemainder(dividingBy: audioDuration) / audioDuration
                let sample = samples.isEmpty ? 0 : samples[min(Int(fraction * CGFloat(samples.count)), samples.count - 1)]
                let height = max(1, min(size.height - 3, sample * size.height))
                bars.addRoundedRect(
                    in: CGRect(x: x + edge, y: (size.height - height) / 2, width: 2, height: height),
                    cornerSize: CGSize(width: 1, height: 1)
                )
            }
            context.fill(bars, with: .color(.secondary.opacity(0.7)))
        }
        .background(Color.secondary.opacity(0.08))
        .allowsHitTesting(false)
    }
}
