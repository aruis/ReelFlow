import Foundation

@MainActor
final class AssetRemovalUndoTarget {
    weak var manager: UndoManager?
}

@MainActor
extension ExportViewModel {
    private struct AssetRemoval {
        let items: [(index: Int, url: URL)]

        var urls: Set<URL> {
            Set(items.map(\.url))
        }
    }

    @discardableResult
    func removeImages(
        _ targets: Set<URL>,
        undoManager: UndoManager?,
        onUndoOrRedo: @escaping (Bool) -> Void
    ) -> Bool {
        guard !isBusy else { return false }
        let items = imageURLs.enumerated().compactMap { index, url in
            targets.contains(url) ? (index: index, url: url) : nil
        }
        guard !items.isEmpty else { return false }

        let removal = AssetRemoval(items: items)
        applyAssetRemoval(removal.urls)

        if let undoManager {
            if assetRemovalUndoTarget.manager !== undoManager {
                invalidateAssetRemovalUndo()
                assetRemovalUndoTarget.manager = undoManager
            }
            registerAssetRemovalUndo(removal, restoring: true, onUndoOrRedo: onUndoOrRedo)
        }
        return true
    }

    func invalidateAssetRemovalUndo() {
        assetRemovalUndoTarget.manager?.removeAllActions(withTarget: assetRemovalUndoTarget)
        assetRemovalUndoTarget.manager = nil
    }

    private func registerAssetRemovalUndo(
        _ removal: AssetRemoval,
        restoring: Bool,
        onUndoOrRedo: @escaping (Bool) -> Void
    ) {
        guard let manager = assetRemovalUndoTarget.manager else { return }
        manager.registerUndo(withTarget: assetRemovalUndoTarget) { [weak self] _ in
            guard let self else { return }
            if restoring {
                let removedURLs = removal.urls
                var restored = imageURLs.filter { !removedURLs.contains($0) }
                for (index, url) in removal.items {
                    restored.insert(url, at: min(index, restored.count))
                }
                imageURLs = restored
                refreshAfterAssetRemovalEdit(
                    message: String(localized: "已恢复 \(removal.items.count) 张素材")
                )
            } else {
                applyAssetRemoval(removal.urls)
            }
            onUndoOrRedo(restoring)
            registerAssetRemovalUndo(removal, restoring: !restoring, onUndoOrRedo: onUndoOrRedo)
        }
        manager.setActionName(String(localized: "删除素材"))
    }
}
