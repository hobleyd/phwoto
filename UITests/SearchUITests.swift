import XCTest

final class SearchUITests: XCTestCase {
    /// Needs some photos in the simulator, and photo access already allowed.
    func testChoosingASuggestion() {
        let app = XCUIApplication()
        app.launch()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        sleep(10)
        field.tap()
        field.typeText("20")
        let suggestion = app.descendants(matching: .any).matching(NSPredicate(format: "label MATCHES '20.., date, .* photos?'")).firstMatch
        XCTAssertTrue(suggestion.waitForExistence(timeout: 10))
        snap("suggestions")
        let year = String(suggestion.label.prefix(4))
        suggestion.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "matching “\(year)”")).firstMatch.waitForExistence(timeout: 5))
        sleep(2)
        snap("chosen")
        XCTAssertFalse(suggestion.exists, "suggestions should close")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Photo from'")).firstMatch.isHittable)
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
