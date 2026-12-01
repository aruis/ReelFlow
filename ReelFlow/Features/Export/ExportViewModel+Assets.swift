import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
extension ExportViewModel {
    func chooseImages() {
        guard !isBusy else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK else { return }
        let selected = normalizedImageURLs(from: panel.urls)
        guard canImportImages(appendingCount: selected.count, replacingExisting: true) else { return }

        invalidateAssetRemovalUndo()
        imageURLs = selected
        previewImage = nil
        previewSecond = 0
        previewStatusMessage = String(localized: "素材已更新，请生成预览")
        previewErrorMessage = nil
        preflightReport = nil
        ignoredPreflightIssueKeys = []
        preflightIssueFilter = .all
        skippedAssetNamesFromPreflight = []
        skippedAssetIDsFromPreflight = []
        pendingRequestFromPreflight = nil
        workflow.setIdleMessage(String(localized: "已选择 \(imageURLs.count) 张图片"))

        // Generate first preview frame automatically to avoid blank preview area after import.
        if !imageURLs.isEmpty, isSettingsValid {
            generatePreview()
        }
    }

    func addImages() {
        guard !isBusy else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true

        guard panel.runModal() == .OK else { return }
        appendImages(panel.urls, source: String(localized: "已新增"))
    }

    func importDroppedItems(_ urls: [URL]) {
        guard !isBusy else { return }
        appendImages(urls, source: String(localized: "已拖入"))
    }

    func removeImage(_ url: URL) {
        guard !isBusy else { return }
        guard let index = imageURLs.firstIndex(of: url) else { return }

        imageURLs.remove(at: index)
        removeAssetIssueMarkers(for: [url])
        preflightReport = nil
        ignoredPreflightIssueKeys = []
        preflightIssueFilter = .all
        pendingRequestFromPreflight = nil

        if imageURLs.isEmpty {
            previewImage = nil
            previewSecond = 0
            previewStatusMessage = String(localized: "未生成预览")
            previewErrorMessage = nil
            workflow.setIdleMessage(String(localized: "素材已清空"))
            return
        }

        previewImage = nil
        previewSecond = min(previewSecond, previewMaxSecond)
        previewStatusMessage = String(localized: "素材已更新，请生成预览")
        previewErrorMessage = nil
        workflow.setIdleMessage(String(localized: "已删除: \(url.lastPathComponent)"))

        if isSettingsValid {
            generatePreview()
        }
    }

    func removeImages(_ urls: [URL]) {
        guard !isBusy else { return }
        applyAssetRemoval(Set(urls))
    }

    func applyAssetRemoval(_ targets: Set<URL>) {
        let remaining = imageURLs.filter { !targets.contains($0) }
        guard remaining.count != imageURLs.count else { return }

        imageURLs = remaining
        removeAssetIssueMarkers(for: targets)
        refreshAfterAssetRemovalEdit(
            message: String(localized: "已删除 \(targets.count) 张素材")
        )
    }

    func refreshAfterAssetRemovalEdit(message: String) {
        preflightReport = nil
        ignoredPreflightIssueKeys = []
        preflightIssueFilter = .all
        pendingRequestFromPreflight = nil

        if imageURLs.isEmpty {
            previewImage = nil
            previewSecond = 0
            previewStatusMessage = String(localized: "未生成预览")
            previewErrorMessage = nil
            workflow.setIdleMessage(String(localized: "素材已清空"))
            return
        }

        previewImage = nil
        previewSecond = min(previewSecond, previewMaxSecond)
        previewStatusMessage = String(localized: "素材已更新，请生成预览")
        previewErrorMessage = nil
        workflow.setIdleMessage(message)

        if isSettingsValid {
            generatePreview()
        }
    }

    @discardableResult
    func reorderImage(_ source: URL, toInsertionIndex insertionIndex: Int) -> Bool {
        guard !isBusy, fileListFilter == .all,
              (0...imageURLs.count).contains(insertionIndex),
              let sourceIndex = imageURLs.firstIndex(of: source) else { return false }

        let destination = insertionIndex > sourceIndex ? insertionIndex - 1 : insertionIndex
        guard destination != sourceIndex else { return false }
        var reordered = imageURLs
        let moving = reordered.remove(at: sourceIndex)
        reordered.insert(moving, at: destination)
        imageURLs = reordered

        preflightReport = nil
        ignoredPreflightIssueKeys = []
        preflightIssueFilter = .all
        skippedAssetNamesFromPreflight = []
        skippedAssetIDsFromPreflight = []
        pendingRequestFromPreflight = nil
        previewImage = nil
        previewStatusMessage = String(localized: "素材顺序已更新，请生成预览")
        previewErrorMessage = nil
        workflow.setIdleMessage(String(localized: "已调整素材顺序"))
        return true
    }


    func appendImages(_ urls: [URL], source: String) {
        let scopes = urls.map(ProjectSecurityScope.init)
        defer { withExtendedLifetime(scopes) {} }
        let incoming = normalizedImageURLs(from: urls)
        guard !incoming.isEmpty else {
            workflow.setIdleMessage(String(localized: "未检测到可用图片"))
            return
        }

        var existing = Set(imageURLs.map(\.standardizedFileURL))
        var appended: [URL] = []

        for url in incoming {
            let normalized = url.standardizedFileURL
            if existing.insert(normalized).inserted {
                appended.append(normalized)
            }
        }

        guard !appended.isEmpty else {
            workflow.setIdleMessage(String(localized: "未新增素材（已存在）"))
            return
        }

        guard canImportImages(appendingCount: appended.count, replacingExisting: false) else { return }

        imageURLs.append(contentsOf: appended)
        reconcileAssetRemovalUndo(afterAppending: appended)
        preflightReport = nil
        ignoredPreflightIssueKeys = []
        preflightIssueFilter = .all
        skippedAssetNamesFromPreflight = []
        skippedAssetIDsFromPreflight = []
        pendingRequestFromPreflight = nil
        previewImage = nil
        previewSecond = min(previewSecond, previewMaxSecond)
        previewStatusMessage = String(localized: "素材已更新，请生成预览")
        previewErrorMessage = nil
        workflow.setIdleMessage(String(localized: "\(source) \(appended.count) 张，共 \(imageURLs.count) 张"))

        if isSettingsValid {
            generatePreview()
        }
    }

    func canImportImages(appendingCount: Int, replacingExisting: Bool) -> Bool {
        guard let photoImportLimit else { return true }

        let resultingCount = replacingExisting ? appendingCount : imageURLs.count + appendingCount
        guard resultingCount > photoImportLimit else { return true }

        presentFreeTierImportLimitAlert(
            incomingCount: appendingCount,
            resultingCount: resultingCount,
            replacingExisting: replacingExisting
        )
        return false
    }

    func normalizedImageURLs(from urls: [URL]) -> [URL] {
        var collected: [URL] = []
        var seen = Set<URL>()

        for rawURL in urls {
            let url = rawURL.standardizedFileURL
            collectImageURLs(from: url, into: &collected, seen: &seen)
        }

        return collected
    }

    func collectImageURLs(from url: URL, into result: inout [URL], seen: inout Set<URL>) {
        guard seen.insert(url).inserted else { return }

        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentTypeKey])
        if values?.isDirectory == true {
            guard let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentTypeKey],
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for case let fileURL as URL in enumerator {
                let standardized = fileURL.standardizedFileURL
                let fileValues = try? standardized.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentTypeKey])
                guard fileValues?.isRegularFile == true else { continue }
                guard isSupportedImageURL(standardized, contentType: fileValues?.contentType) else { continue }
                result.append(standardized)
            }
            return
        }

        guard values?.isRegularFile == true else { return }
        guard isSupportedImageURL(url, contentType: values?.contentType) else { return }
        result.append(url)
    }

    func isSupportedImageURL(_ url: URL, contentType: UTType?) -> Bool {
        if let contentType, contentType.conforms(to: .image) {
            return true
        }
        if let inferred = UTType(filenameExtension: url.pathExtension.lowercased()) {
            return inferred.conforms(to: .image)
        }
        return false
    }

    var timelinePreviewFrames: TimelineFrames? {
        guard !imageURLs.isEmpty else { return nil }
        if let frames = timelinePlayback.renderer?.frames { return frames }
        let settings = currentRenderSettings
        let timeline = TimelineEngine(itemCount: imageURLs.count, settings: settings)
        return TimelineFrames(timeline: timeline, fps: settings.fps)
    }

    var previewMaxSecond: Double {
        timelinePreviewFrames?.duration ?? 0
    }
}
