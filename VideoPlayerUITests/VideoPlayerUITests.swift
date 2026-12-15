//
//  VideoPlayerUITests.swift
//  VideoPlayerUITests
//
//  Created by hara ryuto   on 2025/06/16.
//

import XCTest

final class VideoPlayerUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testMainTabs() throws {
      let app = XCUIApplication()
      app.launch()
      let tabs = app.tabBars.firstMatch
      XCTAssertTrue(tabs.waitForExistence(timeout: 10))
      XCTAssertEqual(tabs.buttons.count, 4)
      for name in ["ファイル", "オフライン", "設定", "ホーム"] {
        let tab = tabs.buttons[name]
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.tap()
        XCTAssertTrue(tab.isSelected)
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 5))
      }
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
