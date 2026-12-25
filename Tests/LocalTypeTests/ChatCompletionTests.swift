import XCTest
@testable import LocalType

final class ChatCompletionTests: XCTestCase {
    func testMessagesUseSingleTurnWithoutUnrelatedExamples() {
        let messages = ChatCompletion.messages(context: "[Writing in Mail]\n\n", text: "Thanks for the update.")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"], "system")
        XCTAssertEqual(messages[1]["role"], "user")
        let system = messages[0]["content"] ?? ""
        XCTAssertFalse(system.contains("barbecue"))
        XCTAssertFalse(system.contains("Ana Torres"))
        XCTAssertFalse(system.contains("dentist"))
        let user = messages[1]["content"] ?? ""
        XCTAssertTrue(user.contains("Continue the writer's text at ‸"))
        XCTAssertTrue(user.hasSuffix("Thanks for the update. ‸"))
    }

    func testJoinStripsMultilineAndLongEchoes() {
        let prefix = "Hi David,\n\nThanks for the reminder. I'd like to"
        let reply = "Hi David,\n\nThanks for the reminder. I'd like to discuss changes first."
        XCTAssertEqual(ChatCompletion.join(reply, after: prefix), " discuss changes first.")
    }

    func testJoinStripsEchoBeforeSignOffNewline() {
        let prefix = "Muchas gracias por todo.\n\nUn saludo,\n"
        let reply = "Un saludo,\nRamiro"
        XCTAssertEqual(ChatCompletion.join(reply, after: prefix), "Ramiro")
    }

    func testJoinStripsSingleWordEchoes() {
        XCTAssertEqual(ChatCompletion.join("Yes! I'm really looking forward to it.", after: "Yes! "),
                       "I'm really looking forward to it.")
        XCTAssertEqual(ChatCompletion.join("banana split", after: "banana"), " split")
    }

    func testDropAssistantReplyCatchesPoliteChatbotReplies() {
        XCTAssertEqual(
            ChatCompletion.dropAssistantReply("You're very welcome. Happy to assist.",
                                              prefix: "Thanks again for your help with the slides."),
            ""
        )
        XCTAssertEqual(
            ChatCompletion.dropAssistantReply("No problem at all.", prefix: "Thanks for the update. "),
            ""
        )
    }

    func testContinueListIncrementsRepeatedStepNumber() {
        let prefix = "Steps:\n1. Open the app\n2. Click Settings\n"
        XCTAssertEqual(ChatCompletion.finish("2. Click Notifications", cut: true, context: "", prefix: prefix),
                       "3. Click Notifications")
    }

    func testCutRunOnKeepsUILabelsAndCutsRunOnSentences() {
        XCTAssertEqual(ChatCompletion.cutRunOn("3. Click Notifications.", prefix: "Steps:\n1. Open the app\n2. Click Settings\n"),
                       "3. Click Notifications.")
        XCTAssertEqual(ChatCompletion.cutRunOn(" open Settings", prefix: "Please"), " open Settings")
        XCTAssertEqual(ChatCompletion.cutRunOn("y You're welcome!", prefix: "Thanks for the repl"), "y")
        XCTAssertEqual(ChatCompletion.cutRunOn("nión Mañana tengo clase", prefix: "Mañana tengo la reu"), "nión")
    }

    func testDropDoubledCliticRemovesRepeatedSpanishPronoun() {
        XCTAssertEqual(ChatCompletion.dropDoubledClitic(" te preguntar sobre el proyecto.",
                                                        prefix: "Buenos días Marta,\n\nTe escribo para"),
                       " preguntar sobre el proyecto.")
        XCTAssertEqual(ChatCompletion.dropDoubledClitic(" preguntarte sobre el proyecto.",
                                                        prefix: "Buenos días Marta,\n\nTe escribo para"),
                       " preguntarte sobre el proyecto.")
    }

    func testAdvanceSuggestionMatchesTypedPrefix() {
        XCTAssertEqual(Controller.advanceSuggestion(" appreciate it.", typed: " "), "appreciate it.")
        XCTAssertEqual(Controller.advanceSuggestion("appreciate it.", typed: "a"), "ppreciate it.")
        XCTAssertNil(Controller.advanceSuggestion("appreciate it.", typed: "x"))
        XCTAssertNil(Controller.advanceSuggestion("appreciate it.", typed: ""))
    }
}
