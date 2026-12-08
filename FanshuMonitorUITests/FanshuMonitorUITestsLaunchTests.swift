//
//  FanshuMonitorUITestsLaunchTests.swift
//  FanshuMonitorUITests
//
//  
//

import XCTest

final class FanshuMonitorUITestsLaunchTests: XCTestCase {

    override class var runsForEachTargetApplicationUIConfiguration: Bool {
        false
    }

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testLaunch() throws {
        let app = XCUIApplication()
        app.launchEnvironment["FANSHU_TEST_MODE"] = "1"
        app.launch()
        XCTAssertEqual(app.windows.count, 0, "The menu-bar app must not open a standalone monitor window")

        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Launch Screen"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    func testMenuBarSettingsWindowShowsContent() {
        let app = XCUIApplication()
        app.launchEnvironment["FANSHU_TEST_MODE"] = "1"
        app.launch()

        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()

        let settings = app.buttons.matching(NSPredicate(format: "label IN %@", ["Settings", "设置"])).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.click()

        let launchAtLogin = app.descendants(matching: .any)["settings.launch-at-login.toggle"].firstMatch
        XCTAssertTrue(launchAtLogin.waitForExistence(timeout: 5), "Settings must render its General page")

        let close = app.windows.buttons.matching(identifier: XCUIIdentifierCloseWindow).firstMatch
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        close.click()
        XCTAssertTrue(launchAtLogin.waitForNonExistence(timeout: 5))

        if !settings.isHittable {
            item.click()
        }
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.click()
        XCTAssertTrue(launchAtLogin.waitForExistence(timeout: 5), "Reopened Settings must render its General page")
    }
}
