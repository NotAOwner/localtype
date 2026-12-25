import XCTest
@testable import LocalType

final class ScreenContextTests: XCTestCase {
    private let sidebar = ScreenContext.Line(text: "Unrelated sidebar chat", rect: CGRect(x: 8, y: 105, width: 140, height: 14))
    private let message = ScreenContext.Line(text: "Coffee later?", rect: CGRect(x: 270, y: 110, width: 100, height: 14))

    private func selection(_ lines: [ScreenContext.Line]) -> String? {
        ScreenContext.select(lines, window: CGRect(x: 0, y: 0, width: 900, height: 500),
                             caret: CGPoint(x: 295, y: 470), field: CGRect(x: 260, y: 455, width: 600, height: 30),
                             typed: "Sure", limit: 1200)
    }

    func testShortConversationExcludesSidebar() {
        XCTAssertEqual(selection([sidebar, message]), "Coffee later?")
    }

    func testEmptyConversationDoesNotFallBackToOtherChats() {
        XCTAssertNil(selection([sidebar]))
    }

    func testReplyBoxIsExcludedEvenIfOCRMisreadIt() {
        let ownText = ScreenContext.Line(text: "5ure", rect: CGRect(x: 270, y: 462, width: 40, height: 14))
        XCTAssertEqual(selection([sidebar, message, ownText]), "Coffee later?")
    }

    func testLatestMessageSkipsStatusAndComposerChrome() {
        let screen = "Laura\niMessage\nToday 18:20\nAre you still coming to the concert on Friday?\nDelivered"
        XCTAssertEqual(ScreenContext.latestMessage(in: screen), "Are you still coming to the concert on Friday?")
        let whatsapp = "Mamá\nen línea\n¿Vienes a comer el domingo? Hago paella 🥘 12:03\n¿Traes tú el postre? 12:04"
        XCTAssertEqual(ScreenContext.latestMessage(in: whatsapp), "¿Traes tú el postre? 12:04")
    }
}
