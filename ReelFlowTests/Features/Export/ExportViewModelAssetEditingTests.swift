import CoreGraphics
import Foundation
import Testing
@testable import ReelFlow

@MainActor
struct ExportViewModelAssetEditingTests {
    private let assets = (1...9).map { URL(fileURLWithPath: "/tmp/asset-\($0).jpg") }

    @Test
    func reorderSupportsAdjacentSwapAndBothEnds() {
        let model = ExportViewModel()
        let first = assets[0]
        let second = assets[1]
        model.imageURLs = Array(assets.prefix(3))

        #expect(model.reorderImage(first, toInsertionIndex: 2))
        #expect(model.imageURLs == [second, first, assets[2]])
        #expect(model.reorderImage(second, toInsertionIndex: 3))
        #expect(model.imageURLs == [first, assets[2], second])
        #expect(model.reorderImage(second, toInsertionIndex: 0))
        #expect(model.imageURLs == [second, first, assets[2]])

        #expect(!model.reorderImage(second, toInsertionIndex: 1))
        #expect(!model.reorderImage(second, toInsertionIndex: 4))
        #expect(model.imageURLs == [second, first, assets[2]])
    }

    @Test
    func oneUndoRestoresNonconsecutiveAssetsAndRedoRemovesThem() {
        let model = ExportViewModel()
        model.imageURLs = assets
        model.setTimelinePreviewEnabled(false)
        let manager = UndoManager()
        manager.groupsByEvent = false
        let removed: Set<URL> = [assets[1], assets[4], assets[8]]
        let remaining = assets.filter { !removed.contains($0) }
        var selectionEvents: [Bool] = []

        manager.beginUndoGrouping()
        #expect(model.removeImages(removed, undoManager: manager) { selectionEvents.append($0) })
        manager.endUndoGrouping()
        #expect(model.imageURLs == remaining)

        manager.undo()
        #expect(model.imageURLs == assets)
        #expect(selectionEvents == [true])
        #expect(!manager.canUndo)

        manager.redo()
        #expect(model.imageURLs == remaining)
        #expect(selectionEvents == [true, false])
    }

    @Test
    func projectReplacementClearsOnlyItsOwnAssetRemovalHistory() {
        let firstModel = ExportViewModel()
        let secondModel = ExportViewModel()
        let firstManager = UndoManager()
        let secondManager = UndoManager()
        for (model, manager) in [(firstModel, firstManager), (secondModel, secondManager)] {
            model.imageURLs = assets
            model.setTimelinePreviewEnabled(false)
            manager.groupsByEvent = false
            manager.beginUndoGrouping()
            #expect(model.removeImages([assets[0]], undoManager: manager) { _ in })
            manager.endUndoGrouping()
        }

        let unrelatedTarget = NSObject()
        var unrelatedUndoRan = false
        firstManager.beginUndoGrouping()
        firstManager.registerUndo(withTarget: unrelatedTarget) { _ in unrelatedUndoRan = true }
        firstManager.endUndoGrouping()

        firstModel.invalidateAssetRemovalUndo()
        firstModel.imageURLs = [assets[8]]
        firstManager.undo()
        #expect(unrelatedUndoRan)
        #expect(!firstManager.canUndo)
        #expect(firstModel.imageURLs == [assets[8]])

        secondManager.undo()
        #expect(secondModel.imageURLs == assets)
    }

    @Test
    func gridResolvesSingleAndTwoColumnInsertionSlots() {
        let single = AssetGridDropLayout(columns: 1, itemWidth: 210, itemHeight: 132, spacing: 10, padding: 12)
        #expect(single.insertionIndex(at: CGPoint(x: 100, y: 5), count: 3) == 0)
        #expect(single.insertionIndex(at: CGPoint(x: 100, y: 145), count: 3) == 1)
        #expect(single.insertionIndex(at: CGPoint(x: 100, y: 260), count: 3) == 2)
        #expect(single.insertionIndex(at: CGPoint(x: 100, y: 500), count: 3) == 3)

        let double = AssetGridDropLayout(columns: 2, itemWidth: 150, itemHeight: 104, spacing: 10, padding: 12)
        #expect(double.insertionIndex(at: CGPoint(x: 20, y: 55), count: 4) == 0)
        #expect(double.insertionIndex(at: CGPoint(x: 167, y: 55), count: 4) == 1)
        #expect(double.insertionIndex(at: CGPoint(x: 167, y: 120), count: 4) == 2)
        #expect(double.insertionIndex(at: CGPoint(x: 304, y: 160), count: 4) == 4)
        #expect(double.insertionIndex(at: CGPoint(x: 125, y: 160), count: 3) == 3)
        #expect(double.insertionIndex(at: CGPoint(x: 200, y: 300), count: 3) == 3)
        #expect(double.markerFrame(at: 1).midX == 167)
        #expect(double.markerFrame(at: 2).midY == 121)
    }
}
