import XCTest

/// Adds the real widget to the simulator's Home Screen.
final class WidgetUITests: XCTestCase {
    func testAppAndWidget() {
        let app = XCUIApplication()
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        sleep(15)
        snap("app")
        XCUIDevice.shared.press(.home)
        sleep(2)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).press(forDuration: 2)
        springboard.buttons["Edit"].firstMatch.tap()
        springboard.buttons["Add Widget"].firstMatch.tap()
        let field = springboard.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Phwoto")
        let result = springboard.collectionViews.cells.matching(NSPredicate(format: "label CONTAINS 'Phwoto'")).firstMatch
        // A newly installed widget takes a while to reach the gallery, and an open search doesn't refresh.
        for _ in 0..<10 where !result.waitForExistence(timeout: 8) {
            field.typeText(XCUIKeyboardKey.delete.rawValue)
            field.typeText("o")
        }
        XCTAssertTrue(result.exists, "widget should be in the gallery")
        snap("gallery search")
        result.tap()
        sleep(4)
        snap("gallery")
        springboard.buttons.matching(NSPredicate(format: "label CONTAINS 'Add Widget'")).firstMatch.tap()
        sleep(3)
        springboard.buttons["Done"].firstMatch.tap()
        sleep(8)
        snap("home")
        let next = springboard.buttons["Next photo"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 10), "widget should be showing a photo")
        next.tap()
        sleep(5)
        snap("after next")

        next.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -1)).press(forDuration: 1.5)
        springboard.buttons["Edit Widget"].firstMatch.tap()
        sleep(3)
        snap("settings")
        springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'All Photos'")).firstMatch.tap()
        let search = springboard.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10), "the search list should open")
        sleep(2)
        snap("search list")
        search.tap()
        search.typeText("20")
        let year = springboard.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES '20[0-9][0-9].*'")).firstMatch
        XCTAssertTrue(year.waitForExistence(timeout: 10), "typing should suggest years")
        sleep(1)
        snap("typeahead")
        year.tap()
        sleep(3)
        snap("chosen")
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
