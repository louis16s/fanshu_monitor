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
}
