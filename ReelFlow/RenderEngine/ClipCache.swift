import Foundation

actor ClipCache {
    private let provider: AssetProvider
    private let composer: FrameComposer
    private let capacity: Int

    private var storage: [Int: ComposedClip] = [:]
    private var order: [Int] = []

    init(provider: AssetProvider, composer: FrameComposer, capacity: Int = 3) {
        self.provider = provider
        self.composer = composer
        self.capacity = max(capacity, 1)
    }

    func clip(for index: Int) async throws -> ComposedClip {
        if let cached = storage[index] {
            touch(index)
            return cached
        }

        let asset = try await provider.asset(for: index)
        try Task.checkCancellation()
        if let cached = storage[index] {
            touch(index)
            return cached
        }
        let clip = composer.makeClip(asset)
        storage[index] = clip
        order.append(index)
        evictIfNeeded()
        return clip
    }

    func layers(for snapshot: TimelineSnapshot) async throws -> [(TimelineLayer, ComposedClip)] {
        var result: [(TimelineLayer, ComposedClip)] = []
        for layer in snapshot.layers {
            do {
                result.append((layer, try await clip(for: layer.clipIndex)))
            } catch let error as CancellationError {
                throw error
            } catch {
                throw RenderEngineError.assetLoadFailed(index: layer.clipIndex, message: error.localizedDescription)
            }
        }
        return result
    }

    var cachedCount: Int {
        storage.count
    }

    private func touch(_ index: Int) {
        order.removeAll { $0 == index }
        order.append(index)
    }

    private func evictIfNeeded() {
        while order.count > capacity {
            let removed = order.removeFirst()
            storage.removeValue(forKey: removed)
        }
    }
}
