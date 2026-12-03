//
//  ReelFlowUITests.swift
//  ReelFlowUITests
//
//  Created by 牧云踏歌 on 2026/2/6.
//

import XCTest
import AppKit
import Darwin

final class ReelFlowUITests: XCTestCase {
    private let uiTimeout: TimeInterval = 3
    private enum AppLanguage: String {
        case english = "en"
        case simplifiedChinese = "zh-Hans"
    }

    private func button(_ app: XCUIApplication, id: String, title: String, timeout: TimeInterval? = nil) -> XCUIElement {
        let wait = timeout ?? uiTimeout
        let byID = app.buttons.matching(identifier: id).firstMatch
        if byID.waitForExistence(timeout: wait) {
            return byID
        }
        let byTitle = app.buttons.matching(NSPredicate(format: "label == %@", title)).firstMatch
        _ = byTitle.waitForExistence(timeout: wait)
        return byTitle
    }

    private func waitEnabled(_ element: XCUIElement, timeout: TimeInterval = 2) -> Bool {
        let predicate = NSPredicate(format: "isEnabled == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    private func elementByIdentifier(_ app: XCUIApplication, id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func makeApp(language: AppLanguage = .simplifiedChinese) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-AppleLanguages", "(\(language.rawValue))",
            "-AppleLocale", language.rawValue,
            "-ApplePersistenceIgnoreState", "YES",
            "-ui-test-skip-whats-new"
        ]
        app.launchEnvironment["NSQuitAlwaysKeepsWindows"] = "NO"
        return app
    }

    private func terminateReelFlowProcesses() {
        NSRunningApplication
            .runningApplications(withBundleIdentifier: "net.ximatai.ReelFlow")
            .forEach { app in
                if app.terminate() {
                    return
                }

                if app.forceTerminate() {
                    return
                }

                _ = kill(app.processIdentifier, SIGKILL)
            }
    }

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        terminateReelFlowProcesses()

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
        terminateReelFlowProcesses()
    }

    @MainActor
    func testPrimarySecondaryActionGroupsAndInitialButtonState() throws {
        let app = makeApp()
        app.launch()

        let moreMenu = elementByIdentifier(app, id: "toolbar_more_menu")
        let primaryAction = elementByIdentifier(app, id: "preview_output_primary_action")
        let cancel = elementByIdentifier(app, id: "preview_output_cancel_action")

        XCTAssertFalse(primaryAction.exists)
        XCTAssertFalse(cancel.exists)
        XCTAssertTrue(moreMenu.waitForExistence(timeout: uiTimeout))
    }

    @MainActor
    func testFailureScenarioShowsFailureCard() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "failure"]
        app.launch()

        XCTAssertTrue(app.buttons["failure_primary_action"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.buttons["failure_open_log"].waitForExistence(timeout: uiTimeout))
        XCTAssertFalse(app.staticTexts["workflow_status_message"].exists)
    }

    @MainActor
    func testSuccessScenarioShowsSuccessSheet() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "success"]
        app.launch()

        XCTAssertTrue(elementByIdentifier(app, id: "success_sheet").waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(button(app, id: "success_sheet_open_directory", title: "打开文件夹").waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(button(app, id: "success_sheet_open_log", title: "查看日志").waitForExistence(timeout: uiTimeout))
        XCTAssertFalse(app.staticTexts["workflow_status_message"].exists)
    }

    @MainActor
    func testFailureRecoveryActionCanReachSuccessSheet() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "failure_then_success"]
        app.launch()

        let retryButton = app.buttons["failure_primary_action"]
        XCTAssertTrue(retryButton.waitForExistence(timeout: uiTimeout))
        retryButton.tap()

        XCTAssertTrue(elementByIdentifier(app, id: "success_sheet").waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(button(app, id: "success_sheet_open_directory", title: "打开文件夹").waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(button(app, id: "success_sheet_open_log", title: "查看日志").waitForExistence(timeout: uiTimeout))
    }

    @MainActor
    func testInvalidScenarioBlocksPrimaryActionAndShowsStatus() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "invalid"]
        app.launch()

        let validationMessage = elementByIdentifier(app, id: "settings_validation_message")

        XCTAssertTrue(validationMessage.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue((validationMessage.value as? String)?.contains("已启用音频") == true)
        XCTAssertFalse(elementByIdentifier(app, id: "preview_output_primary_action").exists)
    }

    @MainActor
    func testFirstRunReadyScenarioAllowsExport() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "first_run_ready"]
        app.launch()

        let export = button(app, id: "preview_output_primary_action", title: "导出 MP4")
        let previewRefreshDebugSignal = elementByIdentifier(app, id: "preview_refresh_debug_signal")

        XCTAssertTrue(export.exists)
        XCTAssertTrue(waitEnabled(export))
        XCTAssertTrue(previewRefreshDebugSignal.waitForExistence(timeout: uiTimeout))
        let refreshSignal = previewRefreshDebugSignal.value as? String
        XCTAssertTrue(refreshSignal?.contains("|singleFrame|debounced") == true)
        XCTAssertFalse(app.staticTexts["workflow_status_message"].exists)
    }

    @MainActor
    func testPreflightLocateSwitchesBackToAllAssetsAndFocusesTarget() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "preflight_navigation"]
        app.launch()

        let locateFirstIssue = elementByIdentifier(app, id: "preflight_locate_first_issue")
        XCTAssertTrue(locateFirstIssue.waitForExistence(timeout: uiTimeout))
        locateFirstIssue.tap()

        let plainAsset = elementByIdentifier(app, id: "asset_card_plain_sample_jpg")
        let reviewAsset = elementByIdentifier(app, id: "asset_card_review_sample_jpg")
        let reviewIssue = elementByIdentifier(app, id: "preflight_issue_review_sample_jpg")

        XCTAssertTrue(plainAsset.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(reviewAsset.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(["selected", "focused"].contains(reviewAsset.value as? String))
        XCTAssertEqual(reviewIssue.value as? String, "selected")
    }

    private func sidebarAsset(_ app: XCUIApplication, _ number: Int) -> XCUIElement {
        elementByIdentifier(app, id: "asset_card_reelflow_sidebar_asset_\(number)_jpg")
    }

    @MainActor
    func testSidebarDragReordersOnDropAndDiscardsOutsideDrop() {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "asset_reorder"]
        app.launch()
        let first = sidebarAsset(app, 1)
        let second = sidebarAsset(app, 2)
        let third = sidebarAsset(app, 3)
        XCTAssertTrue(third.waitForExistence(timeout: uiTimeout))

        func drag(_ source: XCUIElement, to target: XCUICoordinate) {
            source.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.25, thenDragTo: target)
        }
        func coordinate(_ asset: XCUIElement, y: CGFloat) -> XCUICoordinate {
            asset.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y))
        }
        func expectOrder(_ leading: XCUIElement, _ middle: XCUIElement, _ trailing: XCUIElement) {
            let aligned = NSPredicate { _, _ in
                leading.frame.midY < middle.frame.midY && middle.frame.midY < trailing.frame.midY
            }
            expectation(for: aligned, evaluatedWith: app)
            waitForExpectations(timeout: uiTimeout)
        }

        expectOrder(first, second, third)
        drag(first, to: coordinate(second, y: 0.8))
        expectOrder(second, first, third)
        drag(second, to: coordinate(third, y: 0.8))
        expectOrder(first, third, second)
        drag(second, to: coordinate(first, y: 0.2))
        expectOrder(second, first, third)
        drag(second, to: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.2)))
        expectOrder(second, first, third)
    }

    @MainActor
    func testSidebarCommandZRestoresSingleAndNonconsecutiveSelection() {
        let app = makeApp(language: .english)
        app.launchArguments += ["-ui-test-scenario", "asset_removal"]
        app.launch()
        let second = sidebarAsset(app, 2)
        let fifth = sidebarAsset(app, 5)
        let ninth = sidebarAsset(app, 9)
        XCTAssertTrue(second.waitForExistence(timeout: uiTimeout))

        second.click()
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(second.waitForNonExistence(timeout: uiTimeout))
        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(second.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(["selected", "focused"].contains(second.value as? String))

        let scrollView = app.scrollViews["asset_grid_scroll"]
        scrollView.scroll(byDeltaX: 0, deltaY: -400)
        XCUIElement.perform(withKeyModifiers: .command) { fifth.click() }
        scrollView.scroll(byDeltaX: 0, deltaY: -600)
        XCUIElement.perform(withKeyModifiers: .command) { ninth.click() }
        XCTAssertTrue(["selected", "focused"].contains(ninth.value as? String))
        app.typeKey(.delete, modifierFlags: [])
        XCTAssertTrue(ninth.waitForNonExistence(timeout: uiTimeout))

        app.typeKey("z", modifierFlags: .command)
        XCTAssertTrue(ninth.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(["selected", "focused"].contains(ninth.value as? String))
        scrollView.scroll(byDeltaX: 0, deltaY: 400)
        XCTAssertTrue(["selected", "focused"].contains(fifth.value as? String))
        scrollView.scroll(byDeltaX: 0, deltaY: 600)
        XCTAssertTrue(["selected", "focused"].contains(second.value as? String))
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            makeApp().launch()
        }
    }

    @MainActor
    func testFreeTierScenarioShowsQuotaAndWatermarkNotices() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "first_run_ready", "-ui-test-pro-access", "disabled"]
        app.launch()

        let planBanner = elementByIdentifier(app, id: "plan_status_banner")
        let quotaStrip = elementByIdentifier(app, id: "photo_quota_strip")
        let exportNotice = elementByIdentifier(app, id: "free_tier_export_notice")

        XCTAssertTrue(planBanner.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(quotaStrip.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(exportNotice.waitForExistence(timeout: uiTimeout))
        XCTAssertTrue((quotaStrip.value as? String)?.contains("免费版") == true)
    }

    @MainActor
    func testProScenarioHidesFreeTierNotices() throws {
        let app = makeApp()
        app.launchArguments += ["-ui-test-scenario", "first_run_ready", "-ui-test-pro-access", "enabled"]
        app.launch()

        XCTAssertTrue(elementByIdentifier(app, id: "plan_status_banner").waitForExistence(timeout: uiTimeout))
        XCTAssertFalse(elementByIdentifier(app, id: "photo_quota_strip").exists)
        XCTAssertFalse(elementByIdentifier(app, id: "free_tier_export_notice").exists)
        XCTAssertFalse(elementByIdentifier(app, id: "plan_upgrade_button").exists)
        XCTAssertFalse(elementByIdentifier(app, id: "plan_restore_button").exists)
    }

    @MainActor
    func testEnglishSuccessScenarioShowsEnglishLabels() throws {
        let app = makeApp(language: .english)
        app.launchArguments += ["-ui-test-scenario", "success"]
        app.launch()

        XCTAssertTrue(elementByIdentifier(app, id: "success_sheet").waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.buttons["Open Folder"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.buttons["View Log"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: uiTimeout))
    }

    @MainActor
    func testEnglishFreeTierScenarioShowsEnglishQuotaCopy() throws {
        let app = makeApp(language: .english)
        app.launchArguments += ["-ui-test-scenario", "first_run_ready", "-ui-test-pro-access", "disabled"]
        app.launch()

        let upgradeButton = button(app, id: "plan_upgrade_button", title: "Upgrade to Pro")
        XCTAssertTrue(upgradeButton.waitForExistence(timeout: uiTimeout))
        XCTAssertEqual(upgradeButton.label, "Upgrade to Pro")
    }

    @MainActor
    func testEnglishAdvancedSettingsShowReviewedCopy() throws {
        let app = makeApp(language: .english)
        app.launchArguments += ["-ui-test-scenario", "first_run_ready", "-ui-test-pro-access", "enabled"]
        app.launch()

        let advancedTab = elementByIdentifier(app, id: "settings_tab_advanced")
        XCTAssertTrue(advancedTab.waitForExistence(timeout: uiTimeout))
        advancedTab.tap()

        XCTAssertTrue(app.staticTexts["Transition Duration"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.staticTexts["Border Gray Level"].waitForExistence(timeout: uiTimeout))
        XCTAssertTrue(app.staticTexts["Audio Track"].waitForExistence(timeout: uiTimeout))
    }
}
