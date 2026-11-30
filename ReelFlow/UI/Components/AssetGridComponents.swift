import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers

enum AssetThumbnailPipeline {
    private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 300
        return cache
    }()

    @MainActor
    static func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    nonisolated static func renderThumbnail(for url: URL, maxPixelSize: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        return NSImage(cgImage: cgImage, size: .zero)
    }

    @MainActor
    static func cacheImage(_ image: NSImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
    }
}

struct AssetThumbnailView: View {
    let url: URL
    let height: CGFloat

    @State private var image: NSImage?

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.1))
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            if let cached = AssetThumbnailPipeline.cachedImage(for: url) {
                image = cached
                return
            }
            let target = Int(height * 2.5)
            let loaded = await Task.detached(priority: .utility) {
                AssetThumbnailPipeline.renderThumbnail(for: url, maxPixelSize: target)
            }.value
            guard !Task.isCancelled else { return }
            if let loaded {
                AssetThumbnailPipeline.cacheImage(loaded, for: url)
            }
            image = loaded
        }
    }
}

struct AssetGridDropLayout {
    let columns: Int
    let itemWidth: CGFloat
    let itemHeight: CGFloat
    let spacing: CGFloat
    let padding: CGFloat

    var gridWidth: CGFloat {
        CGFloat(columns) * itemWidth + CGFloat(columns - 1) * spacing
    }

    // Slots refer to the original order, including the dragging card.
    func insertionIndex(at location: CGPoint, count: Int) -> Int {
        let y = location.y - padding
        guard y >= 0 else { return 0 }
        let row = Int(y / (itemHeight + spacing))
        let firstIndexInRow = row * columns
        guard firstIndexInRow < count else { return count }
        let rowY = y - CGFloat(row) * (itemHeight + spacing)

        if columns == 1 {
            return firstIndexInRow + (rowY < itemHeight / 2 ? 0 : 1)
        }

        guard rowY <= itemHeight else { return min(firstIndexInRow + columns, count) }
        let x = location.x - padding
        let leftCenter = itemWidth / 2
        let rightCenter = itemWidth + spacing + itemWidth / 2
        if x < leftCenter { return firstIndexInRow }
        if x < rightCenter { return firstIndexInRow + 1 }
        return min(firstIndexInRow + columns, count)
    }

    func markerFrame(at insertionIndex: Int) -> CGRect {
        let row = CGFloat(insertionIndex / columns)
        let y = padding + row * (itemHeight + spacing)
        if insertionIndex % columns == 1 {
            return CGRect(x: padding + itemWidth + spacing / 2 - 1.5, y: y, width: 3, height: itemHeight)
        }
        return CGRect(x: padding, y: y - spacing / 2 - 1.5, width: gridWidth, height: 3)
    }
}

struct AssetReorderDrag {
    // SwiftUI's macOS drag bridge carries a token that the destination checks against this session.
    static let typeIdentifier = UTType.utf8PlainText.identifier
    let source: URL
    private let id = UUID()

    var data: Data { Data(id.uuidString.utf8) }

    func itemProvider() -> NSItemProvider {
        let provider = NSItemProvider()
        let data = data
        provider.registerDataRepresentation(
            forTypeIdentifier: Self.typeIdentifier,
            visibility: .all
        ) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }
}

struct AssetReorderDropDelegate: DropDelegate {
    let layout: AssetGridDropLayout
    let assets: [URL]
    @Binding var drag: AssetReorderDrag?
    @Binding var insertionIndex: Int?
    let canReorder: Bool
    let onMove: (URL, Int) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        canReorder && drag != nil
    }

    func dropExited(info: DropInfo) {
        insertionIndex = nil
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard canReorder, let drag, let sourceIndex = assets.firstIndex(of: drag.source) else {
            insertionIndex = nil
            return DropProposal(operation: .forbidden)
        }
        let destination = layout.insertionIndex(at: info.location, count: assets.count)
        insertionIndex = destination == sourceIndex || destination == sourceIndex + 1 ? nil : destination
        return DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            drag = nil
            insertionIndex = nil
        }
        guard canReorder, let drag,
              let provider = info.itemProviders(for: [AssetReorderDrag.typeIdentifier]).first else { return false }
        let destination = layout.insertionIndex(at: info.location, count: assets.count)
        let expectedData = drag.data
        provider.loadDataRepresentation(forTypeIdentifier: AssetReorderDrag.typeIdentifier) { data, _ in
            guard data == expectedData else { return }
            DispatchQueue.main.async {
                onMove(drag.source, destination)
            }
        }
        return true
    }
}

struct AssetSidebarKeyMonitor: NSViewRepresentable {
    let onKeyDown: (NSEvent) -> NSEvent?

    func makeNSView(context: Context) -> MonitorView {
        MonitorView()
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onKeyDown = onKeyDown
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.removeMonitor()
    }

    final class MonitorView: NSView {
        var onKeyDown: ((NSEvent) -> NSEvent?)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }

            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, let onKeyDown else { return event }
                return onKeyDown(event)
            }
        }

        func removeMonitor() {
            guard let monitor else { return }
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }
}
