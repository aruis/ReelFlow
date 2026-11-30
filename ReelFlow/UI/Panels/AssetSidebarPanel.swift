import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AssetSidebarPanel: View {
    enum PlanPresentationState {
        case loading
        case free
        case pro
    }

    private struct SidebarGridLayout {
        let columns: [GridItem]
        let dropLayout: AssetGridDropLayout
        let thumbnailHeight: CGFloat
        let fileNameLineLimit: Int
    }

    @Environment(\.undoManager) private var undoManager
    @ObservedObject var viewModel: ExportViewModel
    @Binding var selectedAssetURL: URL?
    @Binding var selectedAssetURLs: Set<URL>
    @Binding var isAssetDropTarget: Bool
    let planPresentationState: PlanPresentationState
    @State private var reorderDrag: AssetReorderDrag?
    @State private var insertionIndex: Int?
    @State private var focusedAssetURL: URL?
    private let sidebarGridSpacing: CGFloat = 10
    private let sidebarGridPadding: CGFloat = 12
    private let singleColumnMinimumWidth: CGFloat = 210
    private let twoColumnMinimumWidth: CGFloat = 150

    var body: some View {
        ScrollViewReader { proxy in
            ZStack {
                if viewModel.imageURLs.isEmpty {
                    emptyAssetDropView
                } else {
                    GeometryReader { geometry in
                        let layout = sidebarGridLayout(for: geometry.size.width)
                        assetScrollView(layout: layout, viewportHeight: geometry.size.height)
                    }
                }
            }
            .onChange(of: selectedAssetURL) { _, newValue in
                guard let newValue, sidebarFilteredAssets.contains(newValue) else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    proxy.scrollTo(newValue, anchor: .center)
                }
                focusAsset(newValue)
            }
        }
        .background(isAssetDropTarget ? Color.accentColor.opacity(0.12) : Color.clear)
        .animation(.easeInOut(duration: 0.12), value: isAssetDropTarget)
        .onDrop(of: [UTType.fileURL], isTargeted: $isAssetDropTarget, perform: handleAssetDrop(providers:))
        .onDeleteCommand { deleteSelectedAsset() }
        .background {
            AssetSidebarKeyMonitor(onKeyDown: handleKeyDown)
                .allowsHitTesting(false)
        }
        .onChange(of: viewModel.imageURLs) { _, _ in clearReorderDrag() }
        .onChange(of: canReorderAssets) { _, enabled in
            if !enabled { clearReorderDrag() }
        }
        .onDisappear(perform: clearReorderDrag)
        .safeAreaInset(edge: .bottom) {
            if shouldShowAssetBottomBar {
                assetBottomBar
            }
        }
    }

    private func assetScrollView(layout: SidebarGridLayout, viewportHeight: CGFloat) -> some View {
        let urls = sidebarFilteredAssets
        let dropLayout = layout.dropLayout
        return ScrollView {
            LazyVGrid(columns: layout.columns, spacing: sidebarGridSpacing) {
                ForEach(urls, id: \.self) { url in
                    assetThumbnailItem(
                        url: url,
                        cardHeight: dropLayout.itemHeight,
                        thumbnailHeight: layout.thumbnailHeight,
                        fileNameLineLimit: layout.fileNameLineLimit
                    )
                    .id(url)
                }
            }
            .padding(sidebarGridPadding)
            .frame(minHeight: viewportHeight, alignment: .top)
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if let insertionIndex {
                    let marker = dropLayout.markerFrame(at: insertionIndex)
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: marker.width, height: marker.height)
                        .offset(x: marker.minX, y: marker.minY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .onDrop(
                of: [AssetReorderDrag.typeIdentifier],
                delegate: AssetReorderDropDelegate(
                    layout: dropLayout,
                    assets: urls,
                    drag: $reorderDrag,
                    insertionIndex: $insertionIndex,
                    canReorder: canReorderAssets
                ) { source, destination in
                    guard canReorderAssets, viewModel.imageURLs == urls,
                          viewModel.reorderImage(source, toInsertionIndex: destination) else { return }
                    selectedAssetURL = source
                    selectedAssetURLs = [source]
                }
            )
            .accessibilityElement(children: .contain)
        }
        .accessibilityIdentifier("asset_grid_scroll")
    }

    private func clearReorderDrag() {
        reorderDrag = nil
        insertionIndex = nil
    }

    private var emptyAssetDropView: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.stack")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Button("导入图片") {
                viewModel.addImages()
            }
            .buttonStyle(.borderedProminent)
            VStack(spacing: 4) {
                Text("支持拖入图片或文件夹")
                if planPresentationState == .free {
                    Text("免费版最多导入 \(PlanLimits.freePhotoLimit) 张，升级 Pro 可解锁无限图片导入")
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 18)
    }

    private var assetBottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if planPresentationState == .free {
                quotaStatusStrip
            }
            ViewThatFits(in: .horizontal) {
                assetBottomBarRegular
                assetBottomBarCompact
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var shouldShowAssetBottomBar: Bool {
        !viewModel.imageURLs.isEmpty
    }

    private var assetBottomBarRegular: some View {
        HStack(spacing: 8) {
            if !viewModel.imageURLs.isEmpty {
                filterToggleButtons(compact: false)
            }

            Spacer(minLength: 0)

            assetSummaryLabels(showProblemCount: true)

            addImagesButton
        }
    }

    private var assetBottomBarCompact: some View {
        HStack(spacing: 6) {
            if !viewModel.imageURLs.isEmpty {
                filterToggleButtons(compact: true)
            }

            Spacer(minLength: 0)

            assetSummaryLabels(showProblemCount: false)

            addImagesButton
        }
    }

    private var addImagesButton: some View {
        Group {
            if !viewModel.imageURLs.isEmpty {
                Button {
                    viewModel.addImages()
                } label: {
                    Label("添加图片", systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .help("添加图片")
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }

    private func assetSummaryLabels(showProblemCount: Bool) -> some View {
        Group {
            if !viewModel.imageURLs.isEmpty {
                HStack(spacing: 4) {
                    Text(assetSelectionSummaryText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)

                    if showProblemCount, viewModel.problematicAssetURLs.count > 0 {
                        Text(String(localized: "\(viewModel.problematicAssetURLs.count) 问题"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .lineLimit(1)
            }
        }
    }

    private var quotaStatusStrip: some View {
        HStack(spacing: 8) {
            Label(viewModel.photoImportSummary, systemImage: "person.crop.rectangle.stack")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(quotaTint)

            Text(viewModel.photoImportStatusMessage)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(quotaTint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier("photo_quota_strip")
        .accessibilityValue(viewModel.photoImportStatusMessage)
    }

    private var assetSelectionSummaryText: String {
        let totalCount = viewModel.imageURLs.count
        let selectedCount = selectedAssetURLs.count
        guard selectedCount > 0 else {
            return "\(totalCount)"
        }
        return "\(selectedCount)/\(totalCount)"
    }

    private var quotaTint: Color {
        if viewModel.isAtPhotoImportLimit {
            return .orange
        }
        if viewModel.isNearPhotoImportLimit {
            return .yellow
        }
        return .secondary
    }

    private func assetThumbnailItem(
        url: URL,
        cardHeight: CGFloat,
        thumbnailHeight: CGFloat,
        fileNameLineLimit: Int
    ) -> some View {
        let fileName = url.lastPathComponent
        let tags = viewModel.preflightIssueTags(for: url)
        let isMissing = viewModel.isProjectPhotoMissing(url)
        let hasFailure = viewModel.hasAssetFailure(url)
        let isMustFix = tags.contains(String(localized: "必须修复"))
        let isSelected = selectedAssetURLs.contains(url)
        let isFocused = isSelected && focusedAssetURL == url

        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if isMissing {
                    VStack(spacing: 3) {
                        Image(systemName: "exclamationmark.triangle")
                        Text("素材缺失")
                            .font(.caption)
                    }
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    AssetThumbnailView(url: url, height: thumbnailHeight)
                }

                if !isMissing && (!tags.isEmpty || hasFailure || viewModel.wasAssetSkipped(url)) {
                    Circle()
                        .fill(isMustFix || hasFailure ? .red : .orange)
                        .frame(width: 8, height: 8)
                        .padding(6)
                }
            }
            .frame(maxWidth: .infinity, minHeight: thumbnailHeight, maxHeight: thumbnailHeight)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .clipped()

            Text(fileName)
                .font(.caption2)
                .lineLimit(fileNameLineLimit)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    isFocused
                    ? Color.accentColor.opacity(0.22)
                    : (isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(
                    isFocused ? Color.accentColor : (isSelected ? Color.accentColor : Color.secondary.opacity(0.18)),
                    lineWidth: isFocused ? 2.2 : (isSelected ? 1.5 : 1)
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .frame(height: cardHeight, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: fileName))
        .accessibilityIdentifier("asset_card_\(accessibilityToken(for: fileName))")
        .accessibilityValue(Text(verbatim: isFocused ? "focused" : (isSelected ? "selected" : "idle")))
        .onTapGesture {
            handleAssetTap(url)
        }
        .contextMenu {
            Button(isMissing ? String(localized: "重新定位素材…") : String(localized: "替换图片…")) {
                if let replacement = viewModel.chooseReplacementPhoto(for: url) {
                    selectedAssetURLs = [replacement]
                    selectedAssetURL = replacement
                }
            }
            .disabled(viewModel.isBusy)
            Button("删除") {
                deleteSelectedAsset(targets: isSelected ? selectedAssetURLs : [url])
            }
        }
        .onDrag {
            guard canReorderAssets else { return NSItemProvider() }
            let drag = AssetReorderDrag(source: url)
            insertionIndex = nil
            reorderDrag = drag
            return drag.itemProvider()
        }
        .help(assetTagLine(url: url, issueTags: tags))
    }

    private func deleteSelectedAsset(targets: Set<URL>? = nil) {
        let previousSelection = selectedAssetURLs
        let previousPrimary = selectedAssetURL
        let defaultTargets = previousSelection.isEmpty ? Set(previousPrimary.map { [$0] } ?? []) : previousSelection
        let removalTargets = targets ?? defaultTargets

        let selection = $selectedAssetURLs
        let primary = $selectedAssetURL
        let updateSelectionAfterRemoval = { [weak viewModel] in
            guard let viewModel else { return }
            let remaining = selection.wrappedValue.subtracting(removalTargets)
            selection.wrappedValue = remaining
            if let current = primary.wrappedValue, viewModel.imageURLs.contains(current) { return }
            primary.wrappedValue = viewModel.imageURLs.first(where: remaining.contains)
                ?? (viewModel.fileListFilter == .all
                    ? viewModel.imageURLs.first
                    : viewModel.filteredImageURLsForDisplay.first)
        }
        guard viewModel.removeImages(removalTargets, undoManager: undoManager, onUndoOrRedo: { restoring in
            if restoring {
                selection.wrappedValue = previousSelection
                primary.wrappedValue = previousPrimary
            } else {
                updateSelectionAfterRemoval()
            }
        }) else { return }
        NSApp.keyWindow?.makeFirstResponder(nil)
        updateSelectionAfterRemoval()
    }

    private func handleAssetDrop(providers: [NSItemProvider]) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }

        let lock = NSLock()
        let group = DispatchGroup()
        var dropped: [URL] = []

        for provider in fileProviders {
            group.enter()
            provider.loadObject(ofClass: NSURL.self) { item, _ in
                defer { group.leave() }
                guard let item = item as? URL else { return }
                lock.lock()
                dropped.append(item)
                lock.unlock()
            }
        }

        group.notify(queue: .main) {
            viewModel.importDroppedItems(dropped)
        }

        return true
    }

    private var sidebarFilteredAssets: [URL] {
        sidebarBaseAssets
    }

    private var sidebarBaseAssets: [URL] {
        if viewModel.fileListFilter == .all {
            return viewModel.imageURLs
        }
        return viewModel.filteredImageURLsForDisplay
    }

    private var canReorderAssets: Bool {
        viewModel.fileListFilter == .all && selectedAssetURLs.count <= 1 && !viewModel.isBusy
    }

    private func sidebarGridLayout(for availableWidth: CGFloat) -> SidebarGridLayout {
        let contentWidth = max(availableWidth - sidebarGridPadding * 2, 0)
        let twoColumnThreshold = twoColumnMinimumWidth * 2 + sidebarGridSpacing
        let usesTwoColumns = contentWidth >= twoColumnThreshold
        let columnCount = usesTwoColumns ? 2 : 1
        let totalSpacing = sidebarGridSpacing * CGFloat(max(0, columnCount - 1))
        let itemWidth = max(
            usesTwoColumns ? twoColumnMinimumWidth : singleColumnMinimumWidth,
            (contentWidth - totalSpacing) / CGFloat(columnCount)
        )

        return SidebarGridLayout(
            columns: Array(
                repeating: GridItem(.fixed(itemWidth), spacing: sidebarGridSpacing),
                count: columnCount
            ),
            dropLayout: AssetGridDropLayout(
                columns: columnCount,
                itemWidth: itemWidth,
                itemHeight: usesTwoColumns ? 104 : 132,
                spacing: sidebarGridSpacing,
                padding: sidebarGridPadding
            ),
            thumbnailHeight: usesTwoColumns ? 72 : 94,
            fileNameLineLimit: usesTwoColumns ? 1 : 2
        )
    }

    private func assetTagLine(url: URL, issueTags: [String]) -> String {
        var tags = issueTags
        if viewModel.hasAssetFailure(url) {
            tags.append(String(localized: "导出失败"))
        }
        if viewModel.wasAssetSkipped(url) {
            tags.append(String(localized: "已跳过"))
        }
        let tagText = tags.joined(separator: " · ")
        return tags.isEmpty ? url.path : "\(tagText)\n\(url.path)"
    }

    private func filterToggleButtons(compact: Bool) -> some View {
        HStack(spacing: 4) {
            filterButton(
                title: String(localized: "全部"),
                icon: "line.3.horizontal.decrease.circle",
                help: String(localized: "显示全部素材"),
                filter: .all,
                compact: compact
            )
            filterButton(
                title: String(localized: "问题"),
                icon: "exclamationmark.triangle",
                help: String(localized: "仅显示问题素材"),
                filter: .problematic,
                compact: compact
            )
            filterButton(
                title: String(localized: "必修"),
                icon: "xmark.octagon",
                help: String(localized: "仅显示必须修复"),
                filter: .mustFix,
                compact: compact
            )
            filterButton(
                title: String(localized: "正常"),
                icon: "checkmark.circle",
                help: String(localized: "仅显示正常素材"),
                filter: .normal,
                compact: compact
            )
        }
    }

    private func filterButton(
        title: String,
        icon: String,
        help: String,
        filter: ExportViewModel.FileListFilter,
        compact: Bool
    ) -> some View {
        let isActive = viewModel.fileListFilter == filter
        return Button {
            viewModel.fileListFilter = filter
        } label: {
            Group {
                if compact {
                    Image(systemName: icon)
                        .font(.caption)
                        .frame(width: 18, height: 18)
                } else {
                    Label(title, systemImage: icon)
                        .font(.caption)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .frame(minHeight: 20)
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .focusable(false)
        .tint(isActive ? .accentColor : .gray.opacity(0.35))
        .help(help)
    }

    private func handleAssetTap(_ url: URL) {
        let modifierFlags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        NSApp.keyWindow?.makeFirstResponder(nil)
        if modifierFlags.contains(.command) {
            if selectedAssetURLs.contains(url) {
                selectedAssetURLs.remove(url)
                if selectedAssetURL == url {
                    selectedAssetURL = selectedAssetURLs.first
                }
            } else {
                selectedAssetURLs.insert(url)
                selectedAssetURL = url
            }
            return
        }
        selectedAssetURLs = [url]
        selectedAssetURL = url
        focusAsset(url)
    }

    private func focusAsset(_ url: URL) {
        focusedAssetURL = url
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run {
                if focusedAssetURL == url {
                    focusedAssetURL = nil
                }
            }
        }
    }

    private func selectAllVisibleAssets() {
        guard !sidebarFilteredAssets.isEmpty else { return }
        selectedAssetURLs = Set(sidebarFilteredAssets)
        selectedAssetURL = sidebarFilteredAssets.first
    }

    private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
        if event.keyCode == 53, reorderDrag != nil {
            clearReorderDrag()
        }
        guard !(event.window?.firstResponder is NSTextView) else { return event }

        let characters = event.charactersIgnoringModifiers ?? ""
        let commandPressed = event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command)
        let isDeleteKey = event.keyCode == 51 || event.keyCode == 117 || characters == "\u{8}"

        if commandPressed, characters.lowercased() == "a" {
            selectAllVisibleAssets()
            return nil
        }

        if !commandPressed, isDeleteKey {
            deleteSelectedAsset()
            return nil
        }

        return event
    }

    private func accessibilityToken(for value: String) -> String {
        value.replacingOccurrences(of: "[^A-Za-z0-9]+", with: "_", options: .regularExpression)
    }
}
