import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ReelFlow

@MainActor
struct ReelFlowProjectTests {
    @Test
    func projectRoundTripPreservesPhotoOrderSettingsAndMusicAndReplacesTwelfthInPlace() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = try (1...13).reversed().map { try writePhoto(named: "\($0).png", in: directory) }
        let projectURL = directory.appendingPathComponent("Editing.reelflow")
        let replacement = try writePhoto(named: "replacement.png", in: directory)
        let music = directory.appendingPathComponent("music.m4a")
        let shutter = try #require(ShutterSoundCatalog.bundledURL(for: .canonEOS))
        try FileManager.default.copyItem(at: shutter, to: music)
        var savedIDs: [UUID] = []

        do {
            let original = ExportViewModel()
            original.imageURLs = photos
            original.applyAudioTrack(url: music, sourceDescription: "Test")
            original.applyShutterSoundTrack(url: music, sourceDescription: "Test")
            original.config.audioVolume = 0.4
            original.config.audioLoopEnabled = true
            original.config.shutterSoundDelay = 0.25
            original.config.fps = 24
            original.config.imageDuration = 3
            original.config.enableKenBurns = false
            savedIDs = original.assetIDs
            try original.saveProject(to: projectURL)
        }

        let reopened = ExportViewModel()
        let opened = try reopened.openProject(at: projectURL)
        #expect(opened)
        #expect(reopened.imageURLs == photos)
        #expect(reopened.assetIDs == savedIDs)
        #expect(reopened.config.audioEnabled)
        #expect(reopened.config.audioFilePath == music.path)
        #expect(reopened.config.audioVolume == 0.4)
        #expect(reopened.config.audioLoopEnabled)
        #expect(reopened.config.shutterSoundSource == .custom)
        #expect(reopened.config.shutterSoundCustomFilePath == music.path)
        #expect(reopened.config.shutterSoundDelay == 0.25)
        #expect(reopened.config.fps == 24)
        #expect(reopened.config.imageDuration == 3)
        #expect(!reopened.config.enableKenBurns)
        #expect(reopened.currentRenderSettings.watermark == .reelFlowFreeTier)

        var expected = photos
        expected[11] = replacement
        #expect(reopened.replaceProjectPhoto(photos[11], with: replacement))
        #expect(reopened.imageURLs == expected)
        #expect(reopened.assetIDs == savedIDs)

        try reopened.saveProject(to: projectURL)
        let updated = ExportViewModel()
        let reopenedAgain = try updated.openProject(at: projectURL)
        #expect(reopenedAgain)
        #expect(updated.imageURLs == expected)
        #expect(updated.assetIDs == savedIDs)
    }

    @Test
    func missingAssetStaysInPlaceAndCanBeRelinked() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = try (1...3).map { try writePhoto(named: "\($0).png", in: directory) }
        let projectURL = directory.appendingPathComponent("Missing.reelflow")
        let original = ExportViewModel()
        original.imageURLs = photos
        try original.saveProject(to: projectURL)

        try FileManager.default.removeItem(at: photos[1])
        let replacement = try writePhoto(named: "found.png", in: directory)
        let reopened = ExportViewModel()
        let opened = try reopened.openProject(at: projectURL)
        #expect(opened)
        #expect(reopened.imageURLs == photos)
        #expect(reopened.isProjectPhotoMissing(photos[1]))
        #expect(reopened.problematicAssetURLs == [photos[1]])

        reopened.rerunPreflight()
        let missingIssue = try #require(reopened.preflightReport?.blockingIssues.first)
        #expect(missingIssue.assetID == original.assetIDs[1])
        #expect(reopened.focusAssetForIssue(missingIssue) == photos[1])
        #expect(reopened.replaceProjectPhoto(photos[1], with: replacement))
        #expect(reopened.imageURLs == [photos[0], replacement, photos[2]])
        #expect(reopened.assetIDs == original.assetIDs)
        #expect(!reopened.isProjectPhotoMissing(replacement))
        #expect(reopened.problematicAssetURLs.isEmpty)
        #expect(reopened.assetURL(for: missingIssue) == replacement)
    }

    @Test
    func sameNameAssetsUseIndependentPreflightAndRenderFailureMarkersAfterOpening() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let goodDirectory = directory.appendingPathComponent("Good", isDirectory: true)
        let badDirectory = directory.appendingPathComponent("Bad", isDirectory: true)
        for folder in [goodDirectory, badDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let good = try writePhoto(named: "same.png", in: goodDirectory)
        let bad = badDirectory.appendingPathComponent("same.png")
        try Data([1, 2, 3]).write(to: bad)
        let projectURL = directory.appendingPathComponent("Same name.reelflow")
        let original = ExportViewModel()
        original.imageURLs = [good, bad]
        try original.saveProject(to: projectURL)

        let reopened = ExportViewModel()
        let opened = try reopened.openProject(at: projectURL)
        #expect(opened)
        reopened.rerunPreflight()
        let issue = try #require(reopened.preflightReport?.blockingIssues.first)
        #expect(issue.assetID == reopened.assetIDs[1])
        #expect(reopened.mustFixAssetURLs == [bad])
        #expect(reopened.preflightIssueTags(for: good).isEmpty)
        #expect(reopened.focusAssetForIssue(issue) == bad)
        #expect(reopened.filteredImageURLsForDisplay == [bad])

        reopened.preflightReport = nil
        reopened.generatePreviewForSelectedAsset(bad)
        await reopened.previewTask?.value
        #expect(reopened.failedAssetIDs == [reopened.assetIDs[1]])
        #expect(reopened.hasAssetFailure(bad))
        #expect(!reopened.hasAssetFailure(good))
        #expect(reopened.filteredImageURLsForDisplay == [bad])

        let replacement = try writePhoto(named: "replacement.png", in: goodDirectory)
        #expect(reopened.replaceProjectPhoto(good, with: replacement))
        #expect(reopened.hasAssetFailure(bad))
        #expect(!reopened.hasAssetFailure(replacement))
    }

    @Test
    func failedOrOverLimitOpenKeepsCurrentProjectAndUndoBoundary() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let malformed = directory.appendingPathComponent("Malformed.reelflow")
        try Data("not a project".utf8).write(to: malformed)

        let free = ExportViewModel()
        free.setTimelinePreviewEnabled(false)
        let currentProject = directory.appendingPathComponent("Current.reelflow")
        free.imageURLs = [directory.appendingPathComponent("current.png")]
        try free.saveProject(to: currentProject)
        let originalIDs = free.assetIDs
        let manager = UndoManager()
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        #expect(free.removeImages(Set(free.imageURLs), undoManager: manager) { _ in })
        manager.endUndoGrouping()
        let originalGeneration = free.projectGeneration

        #expect(throws: DecodingError.self) {
            try free.openProject(at: malformed)
        }
        let pro = ExportViewModel(hasProAccess: { true })
        pro.imageURLs = (0...PlanLimits.freePhotoLimit).map { directory.appendingPathComponent("\($0).png") }
        let overLimit = directory.appendingPathComponent("Pro.reelflow")
        try pro.saveProject(to: overLimit)
        let accepted = try free.openProject(at: overLimit)
        #expect(!accepted)
        #expect(free.entitlementAlert != nil)
        #expect(manager.canUndo)
        manager.undo()
        #expect(free.assetIDs == originalIDs)
        #expect(manager.canRedo)
        #expect(free.projectGeneration == originalGeneration)
        #expect(free.projectURL == currentProject)

        let valid = ExportViewModel()
        let validProject = directory.appendingPathComponent("Valid.reelflow")
        try valid.saveProject(to: validProject)
        let switched = try free.openProject(at: validProject)
        #expect(switched)
        #expect(free.projectGeneration != originalGeneration)
        #expect(!manager.canRedo)
        #expect(!manager.canUndo)
    }

    @Test
    func reinsertingRemovedPhotoInSameWorkspaceRecoversItsStableID() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = try (1...3).map { try writePhoto(named: "\($0).png", in: directory) }
        let viewModel = ExportViewModel()
        viewModel.imageURLs = photos
        let ids = viewModel.assetIDs
        viewModel.imageURLs.remove(at: 1)
        viewModel.imageURLs.insert(photos[1], at: 1)
        #expect(viewModel.assetIDs == ids)
    }

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReelFlow-Project-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func writePhoto(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let image = try #require(PlaceholderImageFactory.makeSolidImage(size: CGSize(width: 1200, height: 800)))
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        return url
    }
}
