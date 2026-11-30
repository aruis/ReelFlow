import Foundation

@MainActor
final class AssetRemovalUndoHistory {
    fileprivate struct Entry {
        weak var action: AssetRemovalUndoAction?
    }

    fileprivate weak var manager: UndoManager?
    // UndoManager's registration retains the action. Discarded redo entries drop out of history automatically.
    fileprivate var entries: [Entry] = []
}

@MainActor
private final class AssetRemovalUndoAction {
    let items: [(index: Int, url: URL)]
    let urls: Set<URL>
    let standardizedURLs: Set<URL>
    var isRestoring = true

    init(items: [(index: Int, url: URL)]) {
        self.items = items
        urls = Set(items.map(\.url))
        standardizedURLs = Set(urls.map(\.standardizedFileURL))
    }
}

@MainActor
extension ExportViewModel {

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

        let action = AssetRemovalUndoAction(items: items)
        applyAssetRemoval(action.urls)

        if let undoManager {
            let history = assetRemovalUndoHistory
            if history.manager !== undoManager {
                invalidateAssetRemovalUndo()
                history.manager = undoManager
            }
            history.entries.removeAll { $0.action == nil }
            history.entries.append(.init(action: action))
            registerAssetRemovalUndo(action, restoring: true, onUndoOrRedo: onUndoOrRedo)
        }
        return true
    }

    func invalidateAssetRemovalUndo() {
        let history = assetRemovalUndoHistory
        for action in history.entries.compactMap(\.action) {
            history.manager?.removeAllActions(withTarget: action)
        }
        history.entries.removeAll()
        history.manager = nil
    }

    func reconcileAssetRemovalUndo(afterAppending appended: [URL]) {
        let history = assetRemovalUndoHistory
        guard let manager = history.manager else { return }

        let appendedURLs = Set(appended.map(\.standardizedFileURL))
        var remainingSlots = photoImportLimit.map { $0 - imageURLs.count } ?? Int.max
        // Allocate any available slots in the order in which Undo would restore the removals.
        let remainingEntries = history.entries.reversed().filter { entry in
            guard let action = entry.action else { return false }
            guard action.standardizedURLs.isDisjoint(with: appendedURLs),
                  !action.isRestoring || action.items.count <= remainingSlots else {
                manager.removeAllActions(withTarget: action)
                return false
            }
            if action.isRestoring {
                remainingSlots -= action.items.count
            }
            return true
        }
        history.entries = Array(remainingEntries.reversed())
    }

    private func registerAssetRemovalUndo(
        _ action: AssetRemovalUndoAction,
        restoring: Bool,
        onUndoOrRedo: @escaping (Bool) -> Void
    ) {
        guard let manager = assetRemovalUndoHistory.manager else { return }
        action.isRestoring = restoring
        manager.registerUndo(withTarget: action) { [weak self, action] _ in
            guard let self else { return }
            if restoring {
                let existingURLs = Set(imageURLs.map(\.standardizedFileURL))
                guard action.standardizedURLs.isDisjoint(with: existingURLs),
                      canImportImages(appendingCount: action.items.count, replacingExisting: false) else { return }
                var restored = imageURLs
                for (index, url) in action.items {
                    restored.insert(url, at: min(index, restored.count))
                }
                imageURLs = restored
                refreshAfterAssetRemovalEdit(
                    message: String(localized: "已恢复 \(action.items.count) 张素材")
                )
            } else {
                guard action.urls.isSubset(of: Set(imageURLs)) else { return }
                applyAssetRemoval(action.urls)
            }
            onUndoOrRedo(restoring)
            registerAssetRemovalUndo(action, restoring: !restoring, onUndoOrRedo: onUndoOrRedo)
        }
        manager.setActionName(String(localized: "删除素材"))
    }
}
