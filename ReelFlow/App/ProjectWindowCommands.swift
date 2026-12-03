import AppKit
import Combine
import SwiftUI

@MainActor
final class ProjectOpenEvents: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var requests: [URL] = []
    var reopenWorkspace: (() -> Void)?
    var visibleWorkspaces = 0
    var requestedWhatsNew = false

    #if DEBUG
    var timelineVerificationWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        openTimelineVerificationWindow()
    }
    #endif

    func application(_ application: NSApplication, open urls: [URL]) {
        let projects = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "reelflow" }
        guard !projects.isEmpty else { return }
        requests.append(contentsOf: projects)
        if visibleWorkspaces == 0 {
            reopenWorkspace?()
        }
    }

    func takeNextProject() -> URL? {
        guard !requests.isEmpty else { return nil }
        return requests.removeFirst()
    }
}

struct ProjectWorkspaceWindow: View {
    @ObservedObject var purchaseStore: PurchaseStore
    @ObservedObject var openEvents: ProjectOpenEvents
    @StateObject private var viewModel: ExportViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.controlActiveState) private var activeState
    @AppStorage(WhatsNew.seenVersionKey) private var seenVersion = ""

    init(purchaseStore: PurchaseStore, openEvents: ProjectOpenEvents) {
        self.purchaseStore = purchaseStore
        self.openEvents = openEvents
        _viewModel = StateObject(wrappedValue: ExportViewModel(
            entitlementState: { ContentView.mapEntitlementState(purchaseStore.entitlementState) }
        ))
    }

    var body: some View {
        ContentView(viewModel: viewModel, layoutMode: .app, purchaseStore: purchaseStore)
            .focusedSceneObject(viewModel)
            .onAppear {
                openEvents.visibleWorkspaces += 1
                let openWindow = openWindow
                openEvents.reopenWorkspace = { openWindow(id: "workspace") }
                openPendingProjectIfReady()
            }
            .onDisappear { openEvents.visibleWorkspaces -= 1 }
            .onChange(of: openEvents.requests) { _, _ in openPendingProjectIfReady() }
            .onChange(of: activeState, initial: true) { _, _ in
                openPendingProjectIfReady()
                offerWhatsNewIfNeeded()
            }
            .onChange(of: viewModel.isBusy) { _, _ in openPendingProjectIfReady() }
            .onChange(of: purchaseStore.entitlementState) { _, _ in openPendingProjectIfReady() }
    }

    private func offerWhatsNewIfNeeded() {
        guard activeState == .key, !openEvents.requestedWhatsNew,
              let version = WhatsNew.currentNotesVersion,
              WhatsNew.shouldShow(version, after: seenVersion) else { return }
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        guard !TimelinePreviewVerification.isActive, !arguments.contains("-ui-test-skip-whats-new") else { return }
        #endif
        openEvents.requestedWhatsNew = true
        openWindow(id: WhatsNew.windowID)
    }

    private func openPendingProjectIfReady() {
        guard activeState == .key, !viewModel.isBusy, viewModel.isEntitlementResolved,
              let url = openEvents.takeNextProject() else { return }
        viewModel.openProjectFromUI(url)
    }
}

struct ProjectWindowCommands: Commands {
    @FocusedObject private var viewModel: ExportViewModel?

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("打开项目…") { viewModel?.chooseProjectToOpen() }
                .keyboardShortcut("o")
                .disabled(viewModel?.canOpenProject != true)
            Button("保存项目") { viewModel?.saveProjectFromUI() }
                .keyboardShortcut("s")
                .disabled(viewModel?.isBusy != false)
            Button("项目另存为…") { viewModel?.saveProjectFromUI(saveAs: true) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(viewModel?.isBusy != false)
        }
    }
}
