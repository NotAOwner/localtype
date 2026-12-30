import XCTest
@testable import LocalType

final class ScreenContextTests: XCTestCase {
    func testScreenReadUsesOnlyTheMatchingWindowUnderTheCaret() {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        let caret = CGPoint(x: 295, y: 470)
        let windows = [(frame, "Inbox"), (frame, "Draft"), (frame.offsetBy(dx: 920, dy: 0), "Draft")]
        XCTAssertEqual(ScreenContext.windowIndex(in: windows, caret: caret, title: "Draft"), 1)
        XCTAssertNil(ScreenContext.windowIndex(in: windows, caret: caret, title: nil))
        XCTAssertNil(ScreenContext.windowIndex(in: windows, caret: caret, title: "Other"))
        XCTAssertNil(ScreenContext.windowIndex(in: windows, caret: CGPoint(x: -1, y: -1), title: "Draft"))
        XCTAssertNil(ScreenContext.windowIndex(in: [(frame, "Chat"), (frame, "Chat")], caret: caret, title: "Chat"))
        XCTAssertEqual(ScreenContext.windowIndex(in: [(frame, nil)], caret: caret, title: "Notes"), 0)
        XCTAssertEqual(ScreenContext.windowIndex(in: windows, caret: nil, title: nil), 0)
    }

    @MainActor
    func testLosingPermissionDiscardsTheCachedWindow() async {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        let caret = CGPoint(x: 295, y: 470)
        var permitted = true
        let screen = ScreenContext(readWindow: { _, _, title in
            XCTAssertEqual(title, "Inbox")
            return (frame, [.init(text: "Private message", rect: CGRect(x: 260, y: 80, width: 150, height: 14))])
        }, hasPermission: { permitted })
        await withCheckedContinuation { continuation in
            screen.prepare(pid: 7, caret: caret, title: "Inbox", timeout: 1) { continuation.resume() }
        }
        XCTAssertNotNil(screen.lastFrameCenter)
        permitted = false
        XCTAssertNil(screen.text(pid: 7, caret: caret, title: "Inbox", field: nil, excluding: ""))
        XCTAssertNil(screen.lastFrameCenter)
        permitted = true
        XCTAssertNil(screen.text(pid: 7, caret: caret, title: "Inbox", field: nil, excluding: ""))
    }

    @MainActor
    func testAnotherWindowWithTheSameTitleGetsANewCapture() async {
        let left = CGPoint(x: -100, y: 200), right = CGPoint(x: 400, y: 200)
        let screen = ScreenContext(readWindow: { _, point, _ in
            let second = point == right
            return (CGRect(x: second ? 0 : -900, y: 0, width: 900, height: 500),
                    [.init(text: second ? "Second window" : "First window",
                           rect: CGRect(x: second ? 200 : -700, y: 80, width: 150, height: 14))])
        }, hasPermission: { true })
        await withCheckedContinuation { continuation in
            screen.prepare(pid: 7, caret: left, title: "Chat", timeout: 1) {}
            screen.prepare(pid: 7, caret: right, title: "Chat", timeout: 1) { continuation.resume() }
        }
        XCTAssertEqual(screen.text(pid: 7, caret: right, title: "Chat", field: nil, excluding: ""), "Second window")
    }

    @MainActor
    func testColdRecognitionRetriesOnceAndOnlyCachesTheFreshImage() async {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        let caret = CGPoint(x: 295, y: 470)
        let start = Date()
        var reads = 0
        let screen = ScreenContext(readWindow: { _, _, _ in
            await MainActor.run {
                reads += 1
                let message = reads == 1 ? "An expired message" : "The latest message"
                return (frame, [.init(text: message, rect: CGRect(x: 260, y: 80, width: 150, height: 14))])
            }
        }, hasPermission: { true }, now: { reads == 0 ? start : start.addingTimeInterval(30) })
        for _ in 0..<2 {
            await withCheckedContinuation { continuation in
                screen.prepare(pid: 7, caret: caret, title: "Test", timeout: 1) { continuation.resume() }
            }
            XCTAssertEqual(screen.text(pid: 7, caret: caret, title: "Test", field: nil, excluding: ""), "The latest message")
            XCTAssertEqual(reads, 2)
        }
    }

    @MainActor
    func testAWindowChangeDuringCaptureDoesNotReuseOrLoseTheNextRequest() async {
        let frame = CGRect(x: 0, y: 0, width: 900, height: 500)
        let caret = CGPoint(x: 295, y: 470)
        let screen = ScreenContext(readWindow: { pid, _, _ in
            (frame, [.init(text: "Window \(pid)", rect: CGRect(x: 260, y: 80, width: 150, height: 14))])
        }, hasPermission: { true })
        var completed = 0
        await withCheckedContinuation { continuation in
            screen.prepare(pid: 7, caret: caret, title: nil, timeout: 1) { completed += 1 }
            screen.screenMayHaveChanged()
            screen.prepare(pid: 8, caret: caret, title: nil, timeout: 1) { continuation.resume() }
        }
        XCTAssertEqual(completed, 1)
        XCTAssertNil(screen.text(pid: 7, caret: caret, title: nil, field: nil, excluding: ""))
        XCTAssertEqual(screen.text(pid: 8, caret: caret, title: nil, field: nil, excluding: ""), "Window 8")
        screen.screenMayHaveChanged()
        XCTAssertNil(screen.text(pid: 8, caret: caret, title: nil, field: nil, excluding: ""))
    }

    @MainActor
    func testNoScreenReadWithoutPermission() {
        let screen = ScreenContext(readWindow: { _, _, _ in
            XCTFail("Read a window without permission")
            return nil
        }, hasPermission: { false })
        var completed = 0
        screen.prepare(pid: 7, caret: .zero, title: nil, timeout: 1) { completed += 1 }
        XCTAssertEqual(completed, 1)
        XCTAssertNil(screen.lastFrameCenter)
    }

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

    func testWideEditorStillExcludesSidebarAndMixedColumns() {
        let merged = ScreenContext.Line(text: "Other chat · private details", rect: CGRect(x: 6, y: 145, width: 700, height: 12))
        let text = ScreenContext.select([sidebar, message, merged], window: CGRect(x: 0, y: 0, width: 900, height: 500),
                                        caret: CGPoint(x: 205, y: 470), field: CGRect(x: 165, y: 455, width: 730, height: 30),
                                        typed: "Sure", limit: 1200)
        XCTAssertEqual(text, message.text)
    }

    func testScreenTextHonorsAnExactLengthLimit() {
        let window = CGRect(x: 0, y: 0, width: 900, height: 500)
        func select(_ limit: Int) -> String? {
            ScreenContext.select([message], window: window, caret: .zero, field: nil, typed: "", limit: limit)
        }
        XCTAssertNil(select(-1))
        XCTAssertNil(select(0))
        XCTAssertNil(select(message.text.count - 1))
        XCTAssertEqual(select(message.text.count), message.text)
    }

    func testExpiredChatIsNotReusedWhileWaitingForNewMessages() {
        let start = Date(), caret = CGPoint(x: 25, y: 30)
        let capture = ScreenContext.Capture(pid: 7, frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                                            title: "Chat", date: start, lines: [message], changes: 1)
        XCTAssertTrue(capture.matches(pid: 7, caret: caret, title: "Chat", changes: 1, now: start.addingTimeInterval(1)))
        XCTAssertFalse(capture.matches(pid: 7, caret: caret, title: "Chat", changes: 1, now: start.addingTimeInterval(5)))
        XCTAssertFalse(capture.matches(pid: 7, caret: caret, title: "Chat", changes: 2, now: start))
        XCTAssertFalse(capture.matches(pid: 7, caret: caret, title: "Another chat", changes: 1, now: start))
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

    func testLatestQuestionCanBeShorterThanThePreviousMessage() {
        XCTAssertEqual(ScreenContext.latestMessage(in: "Coffee later?"), "Coffee later?")
        XCTAssertEqual(ScreenContext.latestMessage(in: "I'm looking for a laptop. Is 16 GB enough?"), "Is 16 GB enough?")
        XCTAssertEqual(ScreenContext.latestMessage(in: "Let's meet on Friday\nOutside?\nRead at 14:02\nReply in thread"), "Outside?")
        XCTAssertEqual(ScreenContext.latestMessage(in: "¿Puedes venir a comer?\n¿Y mañana?\nVisto 18:20"), "¿Y mañana?")
        XCTAssertEqual(ScreenContext.latestMessage(in: "Could you send the invoice?\nThanks in advance,\nJanet\nSent from my iPhone"),
                       "Could you send the invoice?")
    }

    func testScreenTextDropsDuplicatePreviewsAndInterfaceLabels() {
        let screen = "Chats\nCoffee later?\nLaura\nMeet at the station?\nCoffee later?\nRead at 14:02\nReply in thread"
        XCTAssertEqual(ScreenContext.background(screen, for: "Sure, ")?.text, "Meet at the station?\nCoffee later?")
        XCTAssertNil(ScreenContext.background("iMessage\nToday 11:58\nDelivered\nReply in thread\nAdd a comment", for: "Hello"))
    }

    func testBackgroundYieldsToTheDraftTopic() {
        let screen = "Can you review the budget tomorrow?"
        XCTAssertNil(ScreenContext.background(screen, for: "My train has been"))
        XCTAssertNil(ScreenContext.background(screen, for: "I booked a table at"))
        XCTAssertNil(ScreenContext.background(screen, for: "Hola, necesito cambiar la contraseña de"))
        XCTAssertNil(ScreenContext.background(screen, for: "My train is"))
        XCTAssertNil(ScreenContext.background(screen, for: "My train has been delayed. "))
        XCTAssertNil(ScreenContext.background(screen, for: "About my flight, I need to"))
        XCTAssertEqual(ScreenContext.background(screen, for: "I checked the budget and")?.text, screen)
        XCTAssertEqual(ScreenContext.background(screen, for: "Of course, I can")?.text, screen)
        XCTAssertEqual(ScreenContext.background(screen, for: "I had a look at the")?.text, screen)
    }

    func testLatestSentenceKeepsShortUpdatesAndSkipsButtonsAndNames() {
        let messages = "Can we meet on Tuesday?\nTomorrow morning.\nMarta Ruiz 10:42\nWrite a reply…"
        XCTAssertEqual(ScreenContext.background(messages, for: "Great, ")?.latest, "Tomorrow morning.")
        let code = "Should I commit the changes?\nAll changes saved\nOpen pull request\nSend a message"
        XCTAssertEqual(ScreenContext.background(code, for: "Yes, ")?.latest, "Should I commit the changes?")
    }

    func testOutgoingQuestionNeedsASharedTopicButAShortReplyDoesNot() {
        let screen = "Could you send me the training budget?"
        for draft in ["How are you? 😊", "Can you call me back?", "Can you help me with this document?",
                      "¿Cómo estás?", "Where is my train?", "My train is"] {
            XCTAssertNil(ScreenContext.background(screen, for: draft), draft)
        }
        XCTAssertEqual(ScreenContext.background(screen, for: "Which budget do you mean?")?.latest, screen)
        XCTAssertEqual(ScreenContext.background(screen, for: "Of course, ")?.latest, screen)
    }

    func testShortReplyCueUsesTheIncomingQuestionOnly() {
        let question = "Are you still coming to the concert on Friday?"
        XCTAssertTrue(ScreenContext.replyCue(for: "Yes! ", latest: question).contains("concert"))
        XCTAssertEqual(ScreenContext.replyCue(for: "Which concert?", latest: question), "")
        XCTAssertEqual(ScreenContext.replyCue(for: "I already have the tickets", latest: question), "")
        XCTAssertEqual(ScreenContext.replyCue(for: "Yes! ", latest: "See you at the concert."), "")
        XCTAssertTrue(ScreenContext.replyCue(for: "Claro, ", latest: "¿Traes tú el postre?").contains("postre"))
        let slack = "Hey! Did anyone review the onboarding mockups?\nI'll look at them after lunch"
        XCTAssertTrue(ScreenContext.replyCue(for: "I had a look at the", latest: "I'll look at them after lunch", screen: slack).contains("mockups"))
        let reddit = "I use Docker and light ML. Is 16 GB enough or should I get 24?"
        XCTAssertTrue(ScreenContext.replyCue(for: "honestly for that workload", latest: "Is 16 GB enough or should I get 24?", screen: reddit).contains("Docker"))
    }

    func testLatestMessageUsesOnlyTheDraftTopicInAMixedChat() {
        let file = "The file is ready to share."
        let plans = "We're going to the cinema on Sunday."
        for chat in [file + "\n" + plans, plans + "\n" + file] {
            let background = ScreenContext.background(chat, for: "Can you send me the file?")
            XCTAssertEqual(background?.text, file)
            XCTAssertEqual(background?.latest, file)
        }
        let prices = "I checked the budget.\n\(plans)\nThe new budget is ready."
        let background = ScreenContext.background(prices, for: "I reviewed the budget and")
        XCTAssertEqual(background?.text, "I checked the budget.\nThe new budget is ready.")
        XCTAssertEqual(background?.latest, "The new budget is ready.")
    }
}
