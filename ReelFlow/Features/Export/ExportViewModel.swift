import AVFoundation
import Combine
import CoreGraphics
import SwiftUI
import UniformTypeIdentifiers

extension PhotoOrientationStrategy {
    var displayName: String {
        switch self {
        case .followAsset:
            return String(localized: "按素材方向")
        case .forceLandscape:
            return String(localized: "强制横图")
        case .forcePortrait:
            return String(localized: "强制竖图")
        }
    }
}

extension PreflightIssue {
    var ignoreKey: String {
        "\(assetID?.uuidString ?? String(index))|\(severity.rawValue)|\(message)"
    }
}

@MainActor
final class ExportViewModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    struct EntitlementAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    enum EntitlementState: String, Equatable {
        case loading
        case free
        case pro
    }

    enum FileListFilter: String, CaseIterable, Identifiable {
        case all
        case problematic
        case mustFix
        case normal

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all:
                return String(localized: "全部")
            case .problematic:
                return String(localized: "仅问题")
            case .mustFix:
                return String(localized: "仅必须修复")
            case .normal:
                return String(localized: "仅正常")
            }
        }
    }

    enum PreflightIssueFilter: String, CaseIterable, Identifiable {
        case all
        case mustFix
        case review

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all:
                return String(localized: "全部问题")
            case .mustFix:
                return String(localized: "仅必须修复")
            case .review:
                return String(localized: "仅建议关注")
            }
        }
    }

    struct FlowStep: Identifiable {
        let id: String
        let title: String
        let done: Bool
    }

    enum PrimaryActionID {
        case importImages
        case generatePreview
        case chooseOutput
        case exportMP4
        case exportAgain
    }

    struct PrimaryAction {
        let id: PrimaryActionID
        let title: String
        let buttonSubtitle: String?
        let summaryTitle: String?
        let summarySubtitle: String?
        let isDisabled: Bool
    }

    @Published var imageURLs: [URL] = [] {
        didSet { rememberProjectPhotos() }
    }
    @Published var projectURL: URL?
    @Published var projectGeneration = UUID()
    @Published var projectErrorMessage: String?
    var projectPhotos: [URL: ProjectPhoto] = [:]
    var activePhotoURLsByID: [UUID: URL] = [:]
    var projectMusic: ProjectMedia?
    var projectShutterSound: ProjectMedia?
    var projectFileScope: ProjectSecurityScope?
    var savedProjectData: Data?
    @Published var outputURL: URL?
    @Published var previewImage: CGImage?
    @Published var previewSecond: Double = 0
    @Published var previewStatusMessage: String = String(localized: "未生成预览")
    @Published var previewErrorMessage: String?
    @Published var failedAssetNames: [String] = []
    @Published var failedAssetIDs: Set<UUID> = []
    @Published var preflightReport: PreflightReport?
    @Published var ignoredPreflightIssueKeys: Set<String> = []
    @Published var skippedAssetNamesFromPreflight: [String] = []
    @Published var skippedAssetIDsFromPreflight: Set<UUID> = []
    @Published var fileListFilter: FileListFilter = .all
    @Published var preflightIssueFilter: PreflightIssueFilter = .all
    @Published var config = RenderEditorConfig()
    @Published var audioStatusMessage: String?
    @Published var shutterSoundStatusMessage: String?
    @Published var selectedAudioDuration: TimeInterval?
    @Published var audioWaveformSamples: [CGFloat] = []
    @Published var isAudioPreviewPlaying = false
    @Published var isShutterSoundPreviewPlaying = false
    @Published var entitlementAlert: EntitlementAlert?
    @Published var recoveryAdvice: RecoveryAdvice?
    @Published var failureCardCopy: FailureCardCopy?
    @Published var workflow = ExportWorkflowModel()

    let entitlementStateProvider: @MainActor () -> EntitlementState
    let makeEngine: (RenderSettings) -> any RenderingEngineClient
    var exportTask: Task<Void, Never>?
    var previewTask: Task<Void, Never>?
    var lastFailedRequest: ExportRequest?
    var pendingRequestFromPreflight: ExportRequest?
    var pendingPreviewRequest: (urls: [URL], second: Double, useProxySettings: Bool)?
    var lastLogURL: URL?
    var lastSuccessfulOutputURL: URL?
    var autoPreviewRefreshEnabled = true
    var timelinePreviewEnabled = true
    var previewAudioPlayer: AVAudioPlayer?
    var shutterSoundPreviewPlayer: AVAudioPlayer?
    var audioDurationTask: Task<Void, Never>?
    var audioWaveformTask: Task<Void, Never>?
    var lastAudioDurationLookupKey = ""
    var hasUserSelectedOutputURL = false
    let assetRemovalUndoHistory = AssetRemovalUndoHistory()

    init(
        entitlementState: @escaping @MainActor () -> EntitlementState = { .free },
        makeEngine: @escaping (RenderSettings) -> any RenderingEngineClient = { settings in
        RenderEngine(settings: settings)
    }
    ) {
        self.entitlementStateProvider = entitlementState
        self.makeEngine = makeEngine
        super.init()
        outputURL = Self.defaultOutputURL()
        hasUserSelectedOutputURL = false
        if let outputURL {
            workflow.setIdleMessage(String(localized: "默认导出路径已设置：\(outputURL.lastPathComponent)（可修改）"))
        }
        applyUITestScenarioIfNeeded()
        refreshSelectedAudioDuration(force: true)
    }

    convenience init(
        hasProAccess: @escaping @MainActor () -> Bool,
        makeEngine: @escaping (RenderSettings) -> any RenderingEngineClient = { settings in
            RenderEngine(settings: settings)
        }
    ) {
        self.init(
            entitlementState: { hasProAccess() ? .pro : .free },
            makeEngine: makeEngine
        )
    }

    var isBusy: Bool {
        workflow.isBusy
    }

    var isExporting: Bool {
        workflow.isExporting
    }

    var isPreviewGenerating: Bool {
        workflow.state == .previewing
    }

    var progress: Double {
        workflow.progress
    }

    var statusMessage: String {
        workflow.statusMessage
    }

    var validationMessage: String? {
        invalidSettingsMessage
    }

    var hasFailureCard: Bool {
        workflow.state == .failed && recoveryAdvice != nil && failureCardCopy != nil
    }

    var hasSuccessCard: Bool {
        workflow.state == .succeeded && lastSuccessfulOutputURL != nil
    }

    var latestLogPath: String? {
        lastLogURL?.path
    }

    var latestOutputFilename: String? {
        lastSuccessfulOutputURL?.lastPathComponent
    }

    var latestOutputURL: URL? {
        lastSuccessfulOutputURL
    }

    var canRetryLastExport: Bool {
        !isBusy && lastFailedRequest != nil
    }

    var hasBlockingPreflightIssues: Bool {
        preflightReport?.hasBlockingIssues == true
    }

    var filteredPreflightIssues: [PreflightIssue] {
        guard let report = preflightReport else { return [] }
        let visibleIssues = report.issues.filter { !ignoredPreflightIssueKeys.contains($0.ignoreKey) }
        switch preflightIssueFilter {
        case .all:
            return visibleIssues
        case .mustFix:
            return visibleIssues.filter { $0.severity == .mustFix }
        case .review:
            return visibleIssues.filter { $0.severity == .shouldReview }
        }
    }

    var ignoredIssueCount: Int {
        ignoredPreflightIssueKeys.count
    }

    var ignoredPreflightIssues: [PreflightIssue] {
        guard let report = preflightReport else { return [] }
        return report.issues.filter { ignoredPreflightIssueKeys.contains($0.ignoreKey) }
    }

    var actionAvailability: ExportActionAvailability {
        ExportActionAvailability(
            workflowState: workflow.state,
            hasRetryTask: lastFailedRequest != nil
        )
    }

    var hasSelectedImages: Bool {
        !imageURLs.isEmpty
    }

    var hasOutputPath: Bool {
        outputURL != nil
    }

    var hasPreviewFrame: Bool {
        previewImage != nil
    }

    var canRunPreview: Bool {
        actionAvailability.canGeneratePreview && hasSelectedImages && validationMessage == nil
    }

    var canRunExport: Bool {
        actionAvailability.canStartExport && hasSelectedImages && validationMessage == nil
    }

    var entitlementState: EntitlementState {
        entitlementStateProvider()
    }

    var isEntitlementResolved: Bool {
        entitlementState != .loading
    }

    var hasProAccess: Bool {
        entitlementState == .pro
    }

    var activeWatermark: WatermarkSettings? {
        entitlementState == .free ? .reelFlowFreeTier : nil
    }

    var currentRenderSettings: RenderSettings {
        config.renderSettings.applying(watermark: activeWatermark)
    }

    var photoImportLimit: Int? {
        entitlementState == .free ? PlanLimits.freePhotoLimit : nil
    }

    var photoImportSummary: String {
        if let photoImportLimit {
            return String(localized: "\(imageURLs.count)/\(photoImportLimit) 张")
        }
        return String(localized: "\(imageURLs.count) 张")
    }

    var remainingPhotoImportSlots: Int? {
        guard let photoImportLimit else { return nil }
        return max(photoImportLimit - imageURLs.count, 0)
    }

    var isNearPhotoImportLimit: Bool {
        guard let photoImportLimit else { return false }
        return imageURLs.count >= max(photoImportLimit - 4, 1) && imageURLs.count < photoImportLimit
    }

    var isAtPhotoImportLimit: Bool {
        guard let photoImportLimit else { return false }
        return imageURLs.count >= photoImportLimit
    }

    var photoImportStatusMessage: String {
        if entitlementState == .loading {
            return String(localized: "正在检查购买状态…")
        }
        guard let remainingPhotoImportSlots else {
            return String(localized: "Pro 已解锁：可继续导入更多照片。")
        }
        if isAtPhotoImportLimit {
            return String(localized: "已到免费版 \(PlanLimits.freePhotoLimit) 张上限，升级 Pro 可继续添加。")
        }
        if isNearPhotoImportLimit {
            return String(localized: "还可再导入 \(remainingPhotoImportSlots) 张，升级 Pro 可解锁无限图片导入。")
        }
        return String(localized: "免费版当前最多支持 \(PlanLimits.freePhotoLimit) 张照片。")
    }

    var planStatusMessage: String {
        switch entitlementState {
        case .loading:
            return String(localized: "正在检查购买状态…")
        case .pro:
            return String(localized: "ReelFlow Pro 已解锁：无限图片导入，导出无水印。")
        case .free:
            return String(localized: "免费版支持最多 \(PlanLimits.freePhotoLimit) 张照片，导出会带 ReelFlow 标记。")
        }
    }

    var flowSteps: [FlowStep] {
        [
            FlowStep(id: "select-images", title: String(localized: "选择图片"), done: hasSelectedImages),
            FlowStep(id: "preview", title: String(localized: "（可选）生成预览"), done: hasPreviewFrame || hasSelectedImages),
            FlowStep(id: "export", title: String(localized: "导出 MP4（必要时选择路径）"), done: hasSuccessCard)
        ]
    }

    var selectedAudioFilename: String? {
        let path = config.audioFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    var selectedShutterSoundFilename: String? {
        switch config.shutterSoundSource {
        case .preset:
            return config.shutterSoundPreset.displayName
        case .custom:
            let path = config.shutterSoundCustomFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    var nextActionHint: String {
        if !hasSelectedImages {
            return String(localized: "下一步：点击左侧“导入图片”或直接拖入素材。")
        }
        if validationMessage != nil {
            return String(localized: "下一步：先修正参数校验错误，再继续。")
        }
        if !hasPreviewFrame {
            return String(localized: "可选：点击“生成预览”确认画面；也可直接导出 MP4。")
        }
        if isExporting {
            return String(localized: "正在导出，请等待完成。")
        }
        return String(localized: "已就绪：点击顶部“导出 MP4”即可完成首次导出。")
    }

    var primaryAction: PrimaryAction? {
        if !hasSelectedImages {
            return PrimaryAction(
                id: .importImages,
                title: String(localized: "导入图片"),
                buttonSubtitle: String(localized: "从本地选择素材，开始生成视频"),
                summaryTitle: nil,
                summarySubtitle: String(localized: "从本地选择素材，开始生成视频"),
                isDisabled: isBusy
            )
        }

        if validationMessage != nil {
            return nil
        }

        if hasSuccessCard {
            return PrimaryAction(
                id: .exportAgain,
                title: String(localized: "再次导出"),
                buttonSubtitle: nil,
                summaryTitle: nil,
                summarySubtitle: nil,
                isDisabled: !canRunExport
            )
        }

        if !hasPreviewFrame {
            return PrimaryAction(
                id: .generatePreview,
                title: String(localized: "生成预览"),
                buttonSubtitle: String(localized: "先确认画面效果，再决定是否导出"),
                summaryTitle: String(localized: "当前设置已更新，可先生成预览。"),
                summarySubtitle: String(localized: "建议先确认画面效果，再执行导出。"),
                isDisabled: !canRunPreview
            )
        }

        if outputURL == nil {
            return PrimaryAction(
                id: .chooseOutput,
                title: String(localized: "选择导出位置"),
                buttonSubtitle: String(localized: "导出前需要先指定保存目录"),
                summaryTitle: String(localized: "导出前还缺少保存位置。"),
                summarySubtitle: String(localized: "导出前需要先指定保存目录"),
                isDisabled: !actionAvailability.canSelectOutput
            )
        }

        return PrimaryAction(
            id: .exportMP4,
            title: String(localized: "导出 MP4"),
            buttonSubtitle: nil,
            summaryTitle: nil,
            summarySubtitle: nil,
            isDisabled: !canRunExport
        )
    }

    var orderedImageURLsForDisplay: [URL] {
        let problematic = problematicAssetURLs
        return imageURLs.sorted { lhs, rhs in
            if problematic.contains(lhs) != problematic.contains(rhs) {
                return problematic.contains(lhs)
            }
            return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
        }
    }

    var filteredImageURLsForDisplay: [URL] {
        switch fileListFilter {
        case .all:
            return orderedImageURLsForDisplay
        case .problematic:
            let problematic = problematicAssetURLs
            return orderedImageURLsForDisplay.filter { problematic.contains($0) }
        case .mustFix:
            let mustFix = mustFixAssetURLs
            return orderedImageURLsForDisplay.filter { mustFix.contains($0) }
        case .normal:
            let problematic = problematicAssetURLs
            return orderedImageURLsForDisplay.filter { !problematic.contains($0) }
        }
    }

    var problematicAssetURLs: Set<URL> {
        let issues = preflightReport?.issues ?? []
        let issueURLs = issues.lazy
            .filter { !self.ignoredPreflightIssueKeys.contains($0.ignoreKey) }
            .compactMap { self.assetURL(for: $0) }
        let otherProblemURLs = imageURLs.filter {
            isProjectPhotoMissing($0) || hasAssetFailure($0) || wasAssetSkipped($0)
        }
        return Set(issueURLs).union(otherProblemURLs)
    }

    var mustFixAssetURLs: Set<URL> {
        let issues = preflightReport?.blockingIssues ?? []
        let issueURLs = issues.lazy
            .filter { !self.ignoredPreflightIssueKeys.contains($0.ignoreKey) }
            .compactMap { self.assetURL(for: $0) }
        return Set(issueURLs).union(imageURLs.filter { isProjectPhotoMissing($0) })
    }

    func hasAssetFailure(_ url: URL) -> Bool {
        projectPhotos[url].map { failedAssetIDs.contains($0.id) } ?? false
    }

    func wasAssetSkipped(_ url: URL) -> Bool {
        projectPhotos[url].map { skippedAssetIDsFromPreflight.contains($0.id) } ?? false
    }

    func assetURL(for issue: PreflightIssue) -> URL? {
        if let assetID = issue.assetID {
            return activePhotoURLsByID[assetID]
        }
        guard imageURLs.indices.contains(issue.index) else { return nil }
        return imageURLs[issue.index]
    }

    func preflightIssueTags(for url: URL) -> [String] {
        let issues = preflightReport?.issues.filter {
            assetURL(for: $0) == url && !ignoredPreflightIssueKeys.contains($0.ignoreKey)
        } ?? []

        var tags: [String] = []
        if isProjectPhotoMissing(url) {
            tags.append(String(localized: "素材缺失"))
        } else if issues.contains(where: { $0.severity == .mustFix }) {
            tags.append(String(localized: "必须修复"))
        }
        if issues.contains(where: { $0.severity == .shouldReview }) {
            tags.append(String(localized: "建议关注"))
        }
        return tags
    }

    var configSignature: String {
        [
            "\(config.outputWidth)",
            "\(config.outputHeight)",
            "\(config.fps)",
            String(format: "%.3f", config.imageDuration),
            String(format: "%.3f", config.transitionDuration),
            config.orientationStrategy.rawValue,
            config.frameStylePreset.rawValue,
            String(format: "%.3f", config.canvasBackgroundGray),
            String(format: "%.3f", config.canvasPaperWhite),
            String(format: "%.3f", config.canvasStrokeGray),
            String(format: "%.3f", config.canvasTextGray),
            String(format: "%.2f", config.horizontalMargin),
            String(format: "%.2f", config.topMargin),
            String(format: "%.2f", config.bottomMargin),
            String(format: "%.2f", config.innerPadding),
            config.plateEnabled ? "1" : "0",
            String(format: "%.2f", config.plateHeight),
            String(format: "%.2f", config.plateBaselineOffset),
            String(format: "%.2f", config.plateFontSize),
            config.plateFontStyle.rawValue,
            config.platePlacement.rawValue,
            config.plateEditorMode.rawValue,
            config.plateSimpleElements.map {
                "\($0.key.rawValue):\($0.enabled ? 1 : 0):\($0.prefix)"
            }.joined(separator: ","),
            config.plateTemplateText,
            config.enableCrossfade ? "1" : "0",
            String(format: "%.3f", config.transitionDipDuration),
            config.enableKenBurns ? "1" : "0",
            config.kenBurnsIntensity.rawValue,
            "\(config.prefetchRadius)",
            "\(config.prefetchMaxConcurrent)",
            config.audioEnabled ? "1" : "0",
            config.audioFilePath,
            String(format: "%.3f", config.audioVolume),
            config.audioLoopEnabled ? "1" : "0",
            entitlementState.rawValue
        ].joined(separator: "|")
    }

    func presentFreeTierImportLimitAlert(incomingCount: Int, resultingCount: Int, replacingExisting: Bool) {
        let actionText = replacingExisting ? String(localized: "导入这批素材") : String(localized: "继续添加这些素材")
        let title = String(localized: "免费版最多支持 \(PlanLimits.freePhotoLimit) 张照片")
        let message = String(localized: "\(actionText)后会达到 \(resultingCount) 张，因此本次不会导入任何新素材。升级 ReelFlow Pro 可解锁无限图片导入，并移除导出水印。")
        entitlementAlert = EntitlementAlert(title: title, message: message)
        workflow.setIdleMessage(String(localized: "免费版最多支持 \(PlanLimits.freePhotoLimit) 张照片；本次有 \(incomingCount) 张未导入。"))
    }

}

struct ExportRequest {
    let imageURLs: [URL]
    let outputURL: URL
    let settings: RenderSettings
}
