//
//  FanshuMonitorUITestsLaunchTests.swift
//  FanshuMonitorUITests
//
//  
//

import CoreGraphics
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
    func testMenuBarSettingsWindowShowsContent() throws {
        try requireUnlockedDesktop()
        let app = XCUIApplication()
        app.launchEnvironment["FANSHU_TEST_MODE"] = "1"
        app.launch()

        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        item.click()

        let settings = app.buttons["panel.settings.button"].firstMatch
        let settingsAppeared = settings.waitForExistence(timeout: 5)
        try requireUnlockedDesktop()
        XCTAssertTrue(settingsAppeared)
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

    private func requireUnlockedDesktop() throws {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool == true else { return }
        throw NSError(
            domain: "FanshuMonitorUITests.Desktop",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Menu bar interaction requires an unlocked macOS desktop"]
        )
    }
}
