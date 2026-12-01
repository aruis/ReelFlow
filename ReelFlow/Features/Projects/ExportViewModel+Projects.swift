import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
extension ExportViewModel {
    var assetIDs: [UUID] {
        imageURLs.compactMap { projectPhotos[$0]?.id }
    }

    func rememberProjectPhotos() {
        // Keep a removed photo's identity and file access for in-window undo.
        for url in imageURLs where projectPhotos[url] == nil {
            projectPhotos[url] = ProjectPhoto(id: UUID(), media: ProjectMedia(importing: url))
        }
        activePhotoURLsByID = Dictionary(
            imageURLs.compactMap { url in projectPhotos[url].map { ($0.id, url) } },
            uniquingKeysWith: { first, _ in first }
        )
    }

    func removeAssetIssueMarkers(for urls: Set<URL>) {
        let removedIDs = Set(urls.compactMap { projectPhotos[$0]?.id })
        failedAssetIDs.subtract(removedIDs)
        skippedAssetIDsFromPreflight.subtract(removedIDs)
        failedAssetNames = imageURLs.filter { hasAssetFailure($0) }.map(\.lastPathComponent)
        skippedAssetNamesFromPreflight = imageURLs.filter { wasAssetSkipped($0) }.map(\.lastPathComponent)
    }

    func isProjectPhotoMissing(_ url: URL) -> Bool {
        projectPhotos[url]?.isMissing == true
    }

    var missingProjectMusic: Bool {
        projectMusic?.isAvailable == false && projectMusic?.url.path == config.audioFilePath
    }

    var missingProjectShutterSound: Bool {
        config.shutterSoundSource == .custom && projectShutterSound?.isAvailable == false
            && projectShutterSound?.url.path == config.shutterSoundCustomFilePath
    }

    func previewUsesMissingProjectPhoto(in urls: [URL], at second: Double, useTimelineFrames: Bool) -> Bool {
        guard urls.contains(where: { isProjectPhotoMissing($0) }) else { return false }
        let settings = currentRenderSettings
        let timeline = TimelineEngine(itemCount: urls.count, settings: settings)
        let snapshot: TimelineSnapshot
        if useTimelineFrames {
            let frames = TimelineFrames(timeline: timeline, fps: settings.fps)
            snapshot = frames.snapshot(for: frames.index(at: second))
        } else {
            let clampedSecond = max(0, min(second, max(timeline.totalDuration - 0.001, 0)))
            snapshot = timeline.snapshot(at: clampedSecond)
        }
        return snapshot.layers.contains { isProjectPhotoMissing(urls[$0.clipIndex]) }
    }

    var canOpenProject: Bool {
        !isBusy && isEntitlementResolved
    }

    func chooseProjectToOpen() {
        guard canOpenProject else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.reelFlowProject]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openProjectFromUI(url)
    }

    func openProjectFromUI(_ url: URL) {
        guard canOpenProject else { return }
        do {
            let scope = ProjectSecurityScope(url)
            var project = try ReelFlowProject.read(from: url)
            guard canImportImages(appendingCount: project.photos.count, replacingExisting: true) else { return }
            if try hasUnsavedProjectChanges() {
                let alert = NSAlert()
                alert.messageText = String(localized: "保存当前项目的更改？")
                alert.addButton(withTitle: String(localized: "保存项目"))
                alert.addButton(withTitle: String(localized: "放弃更改"))
                alert.addButton(withTitle: String(localized: "取消"))
                switch alert.runModal() {
                case .alertFirstButtonReturn:
                    guard saveProjectFromUI() else { return }
                    project = try ReelFlowProject.read(from: url)
                    guard canImportImages(appendingCount: project.photos.count, replacingExisting: true) else { return }
                case .alertSecondButtonReturn:
                    break
                default:
                    return
                }
            }
            try installProject(project, scope: scope)
        } catch {
            projectErrorMessage = String(localized: "打开项目失败：\(error.localizedDescription)")
        }
    }

    @discardableResult
    func saveProjectFromUI(saveAs: Bool = false) -> Bool {
        guard !isBusy else { return false }
        do {
            if let projectFileScope, !saveAs {
                try saveProject(to: projectFileScope.url)
            } else {
                let panel = NSSavePanel()
                panel.allowedContentTypes = [.reelFlowProject]
                panel.nameFieldStringValue = projectURL?.lastPathComponent ?? "ReelFlow.reelflow"
                guard panel.runModal() == .OK, let url = panel.url else { return false }
                try saveProject(to: url)
            }
            return true
        } catch {
            projectErrorMessage = String(localized: "保存项目失败：\(error.localizedDescription)")
            return false
        }
    }

    func saveProject(to url: URL) throws {
        let scope = projectFileScope?.url == url ? projectFileScope : ProjectSecurityScope(url)
        let data = try projectSnapshot().encoded()
        try data.write(to: url, options: .atomic)
        projectFileScope = scope
        projectURL = url
        savedProjectData = data
        workflow.setIdleMessage(String(localized: "项目已保存：\(url.lastPathComponent)"))
    }

    @discardableResult
    func openProject(at url: URL) throws -> Bool {
        guard canOpenProject else { return false }
        let scope = ProjectSecurityScope(url)
        let project = try ReelFlowProject.read(from: url)
        guard canImportImages(appendingCount: project.photos.count, replacingExisting: true) else { return false }
        try installProject(project, scope: scope)
        return true
    }

    private func installProject(_ project: ReelFlowProject, scope: ProjectSecurityScope) throws {
        let photos = project.photos.map {
            let media = $0.media.resolve()
            return ProjectPhoto(id: $0.id, media: media, isMissing: !media.isAvailable)
        }
        let urls = photos.map(\.media.url)
        guard Set(urls).count == urls.count else { throw ProjectFileError.invalidReferences }

        stopAudioPreview()
        stopShutterSoundPreview()
        pendingPreviewRequest = nil
        invalidateAssetRemovalUndo()
        projectGeneration = UUID()
        projectPhotos = Dictionary(uniqueKeysWithValues: zip(urls, photos))
        imageURLs = urls

        projectMusic = project.music.media?.resolve()
        projectShutterSound = project.customShutterSound?.resolve()
        var restored = RenderEditorConfig(template: project.settings)
        restored.audioEnabled = project.music.enabled
        restored.audioFilePath = projectMusic?.url.path ?? ""
        restored.audioVolume = project.music.volume
        restored.audioLoopEnabled = project.music.loopEnabled
        restored.shutterSoundCustomFilePath = projectShutterSound?.url.path ?? ""
        restored.clampToSafeRange()
        config = restored
        audioStatusMessage = nil
        shutterSoundStatusMessage = nil
        refreshSelectedAudioDuration(force: true)

        projectFileScope = scope
        projectURL = scope.url
        savedProjectData = try? projectSnapshot().encoded()
        failedAssetIDs = []
        failedAssetNames = []
        resetPhotoPreflightAndPreview()
        failureCardCopy = nil
        recoveryAdvice = nil
        lastSuccessfulOutputURL = nil
        lastLogURL = nil
        previewSecond = 0
        outputURL = Self.defaultOutputURL()
        hasUserSelectedOutputURL = false
        workflow = ExportWorkflowModel()
        workflow.setIdleMessage(String(localized: "已打开项目：\(scope.url.lastPathComponent)"))
    }

    func chooseReplacementPhoto(for original: URL) -> URL? {
        guard !isBusy else { return nil }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let replacement = panel.url else { return nil }
        return replaceProjectPhoto(original, with: replacement) ? replacement.standardizedFileURL : nil
    }

    @discardableResult
    func replaceProjectPhoto(_ original: URL, with replacement: URL) -> Bool {
        guard !isBusy, let index = imageURLs.firstIndex(of: original),
              let photoID = projectPhotos[original]?.id else { return false }
        let media = ProjectMedia(importing: replacement)
        guard media.isAvailable, isSupportedImageURL(media.url, contentType: nil) else {
            projectErrorMessage = String(localized: "无法读取所选图片")
            return false
        }
        guard media.url == original || !imageURLs.contains(media.url) else {
            projectErrorMessage = String(localized: "所选图片已在当前项目中")
            return false
        }

        projectPhotos.removeValue(forKey: original)
        projectPhotos[media.url] = ProjectPhoto(id: photoID, media: media)
        imageURLs[index] = media.url
        removeAssetIssueMarkers(for: [media.url])
        resetPhotoPreflightAndPreview()
        workflow.setIdleMessage(String(localized: "已替换第 \(index + 1) 张图片"))
        if media.url == original {
            generatePreviewForSelectedAsset(media.url)
        }
        return true
    }

    private func resetPhotoPreflightAndPreview() {
        preflightReport = nil
        ignoredPreflightIssueKeys = []
        pendingRequestFromPreflight = nil
        preflightIssueFilter = .all
        fileListFilter = .all
        skippedAssetIDsFromPreflight = []
        skippedAssetNamesFromPreflight = []
        lastFailedRequest = nil
        previewImage = nil
        previewErrorMessage = nil
        previewStatusMessage = imageURLs.isEmpty ? String(localized: "未生成预览") : String(localized: "素材已更新，请生成预览")
    }

    private func projectSnapshot() -> ReelFlowProject {
        ReelFlowProject(
            photos: imageURLs.compactMap { url in
                guard let photo = projectPhotos[url] else { return nil }
                return ReelFlowProject.Photo(id: photo.id, media: photo.media.reference)
            },
            settings: config.template,
            music: ReelFlowProject.Music(
                media: projectMediaReference(for: config.audioFilePath, stored: projectMusic),
                enabled: config.audioEnabled,
                volume: config.audioVolume,
                loopEnabled: config.audioLoopEnabled
            ),
            customShutterSound: projectMediaReference(for: config.shutterSoundCustomFilePath, stored: projectShutterSound)
        )
    }

    private func projectMediaReference(for path: String, stored: ProjectMedia?) -> ProjectMediaReference? {
        guard !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return stored?.url == url ? stored?.reference : ProjectMediaReference(url: url)
    }

    private func hasUnsavedProjectChanges() throws -> Bool {
        let current = try projectSnapshot().encoded()
        if let savedProjectData {
            return current != savedProjectData
        }
        let defaults = RenderEditorConfig()
        let blank = ReelFlowProject(
            photos: [],
            settings: defaults.template,
            music: .init(media: nil, enabled: defaults.audioEnabled, volume: defaults.audioVolume, loopEnabled: defaults.audioLoopEnabled),
            customShutterSound: nil
        )
        return try current != blank.encoded()
    }
}
