import XCTest
@testable import OverlayUI

final class SettingsNavigationTests: XCTestCase {
    func testSearchUsesLabelsAndProviderAliases() {
        XCTAssertEqual(SettingsPage.results("  "), SettingsPage.allCases)
        XCTAssertEqual(SettingsPage.results("API  KEY"), [.models])
        XCTAssertEqual(SettingsPage.results("latency"), [.general])
        XCTAssertEqual(SettingsPage.results("OpenRouter"), [.models, .voice])
        XCTAssertEqual(SettingsPage.results("voice language"), [.voice])
        XCTAssertEqual(SettingsPage.results("screen recording"), [.permissions])
        XCTAssertEqual(SettingsPage.results("codex"), [.models, .review])
        XCTAssertTrue(SettingsPage.results("no-such-setting").isEmpty)
    }

    func testHistorySupportsBackForwardAndNewSelection() {
        var nav = SettingsNavigation(page: .general)
        nav.previous()
        nav.select(.models)
        nav.select(.models)
        nav.select(.voice)
        nav.previous()
        XCTAssertEqual(nav.page, .models)
        nav.previous()
        XCTAssertEqual(nav.page, .general)
        XCTAssertTrue(nav.back.isEmpty)
        nav.next()
        XCTAssertEqual(nav.page, .models)
        nav.select(.sessions)
        nav.next()
        XCTAssertEqual(nav.page, .sessions)
        XCTAssertTrue(nav.forward.isEmpty)
    }
}
