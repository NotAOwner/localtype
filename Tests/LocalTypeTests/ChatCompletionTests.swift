import XCTest
@testable import LocalType

final class ChatCompletionTests: IsolatedSettingsTestCase {
    func testSignatureRequiresTheWritersNameAndPreservesWhatIsAlreadyTyped() {
        let context = "Hi Sarah,\n\nThanks for your help.\n\nBest regards,\n"
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: "Use a friendly tone."), "")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: "Do not sign as Sarah."), "")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: "The recipient's name: Sam."), "")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: "My name is Alex. Use plain English."), "Alex")
        XCTAssertEqual(ChatCompletion.signature(after: context + "Al", suffix: "", profile: "Name: Alex Jones"), "ex Jones")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "Alex", profile: "My name is Alex."), "")
        XCTAssertEqual(ChatCompletion.signature(after: context + "Other", suffix: "", profile: "My name is Alex."), "")
        XCTAssertEqual(ChatCompletion.signature(after: "Un saludo,\r\n", suffix: "", profile: "Me llamo Ana de la Cruz."), "Ana de la Cruz")
        XCTAssertEqual(ChatCompletion.signature(after: "Saludos,\n", suffix: "", profile: "Mi nombre es María-José Ruiz."), "María-José Ruiz")
        XCTAssertEqual(ChatCompletion.signature(after: context, suffix: "", profile: "Sign as Jo O’Connor.\nMy name is Alex."), "Jo O’Connor")
        XCTAssertNil(ChatCompletion.signature(after: "He sent his best regards,\n", suffix: "", profile: "My name is Alex."))
        XCTAssertNil(ChatCompletion.signature(after: "Thanks!\n", suffix: "", profile: "My name is Alex."))
    }

    func testIndirectQuestionCueDoesNotAddressTheWriter() {
        for prefix in ["Do you know if the train", "Can you tell me whether the office", "Please let me know when the package"] {
            XCTAssertTrue(ChatCompletion.senderCue(for: prefix).contains("indirect question"), prefix)
        }
        XCTAssertFalse(ChatCompletion.senderCue(for: "Do you know if the train is late?").contains("indirect question"))
        XCTAssertEqual(ChatCompletion.senderCue(for: "Do you know if the train is late? I need to"), "")
    }

    func testIndirectQuestionsDoNotRepeatTheSubject() {
        let prefix = "Can you tell me whether the office"
        XCTAssertEqual(ChatCompletion.finish("is it open today?", cut: false, context: "", prefix: prefix), " is open today?")
        XCTAssertEqual(ChatCompletion.finish("will it open soon?", cut: false, context: "", prefix: prefix + " "), "will open soon?")
        XCTAssertEqual(ChatCompletion.finish("will it be ready?", cut: false, context: "", prefix: "When"), " will it be ready?")
        XCTAssertEqual(ChatCompletion.finish("are they available?", cut: false, context: "", prefix: "Please let me know if the seats"),
                       " are available?")
    }

    func testExactAmountsNeedAnUnambiguousValueInTheDraft() {
        let end = "We need a budget of"
        for earlier in ["", "Lunch was $18. ", "The invoice is $120. ", "The previous budget was $250. ",
                        "The budget is $150–200. ", "The budget is $2 million. ", "The budget is $70/hour. ",
                        "The budget is $500. The other budget is $800. ", "The budget is not $750. "] {
            XCTAssertEqual(ChatCompletion.amount(after: earlier + end, suffix: ""), "", earlier)
        }
        let draft = "Our approved budget is $4,200. " + end
        XCTAssertEqual(ChatCompletion.amount(after: draft, suffix: ""), " $4,200")
        XCTAssertEqual(ChatCompletion.amount(after: draft + " ", suffix: ""), "$4,200")
        XCTAssertEqual(ChatCompletion.amount(after: draft, suffix: " $4,200."), "")
        XCTAssertEqual(ChatCompletion.amount(after: "La factura es de 23,50 €. El importe total es de", suffix: ""), " 23,50 €")
        XCTAssertEqual(ChatCompletion.amount(after: "Presupuesto: 200 euros. Necesitamos un presupuesto de ", suffix: ""), "200 euros")
        XCTAssertEqual(ChatCompletion.amount(after: "The invoice is $90. Our revenue last year was", suffix: ""), "")
        XCTAssertNil(ChatCompletion.amount(after: "We should plan the budget", suffix: ""))
        XCTAssertNil(ChatCompletion.amount(after: "A good example of", suffix: ""))
        XCTAssertNil(ChatCompletion.amount(after: "Te llamo después de", suffix: ""))
    }

    func testMediumLimitKeepsTheFinalNounOfAShortSentence() {
        XCTAssertEqual(Controller.clean("See you at the concert.", prefix: "Yes! ", maxTokens: 12), "See you at the concert.")
        XCTAssertEqual(Controller.clean("Nos vemos en el parque.", prefix: "Sí. ", maxTokens: 12), "Nos vemos en el parque.")
        XCTAssertEqual(Controller.clean("See you at the concert.", prefix: "Yes! ", maxTokens: 6), "See you")
        XCTAssertEqual(Controller.clean("I can come tomorrow morning.", prefix: "Hi. ", maxTokens: 12), "I can come tomorrow")
    }

    func testMediumLimitAvoidsCuttingAWordGroupInHalf() {
        let cases = [
            ("I'm looking forw", "ard to hearing from you.", "ard to hearing from you."),
            ("I'll be there", " as soon as I can.", " as soon as I can."),
            ("We'll reply", " as soon as we can today.", " as soon as we can"),
            ("I'll", " look into that right away.", " look into that right away."),
            ("I'll", " look into that right before lunch.", " look into that right"),
            ("The files", " are on the right side of the screen.", " are on the right"),
            ("Notes\n", "4. Add a new shortcut", "4. Add a new shortcut"),
            ("I reviewed the", " mockups and they look promising.", " mockups and they look promising."),
            ("- ", "The export function must handle multiple files.", "The export function must handle"),
            ("We", " can check if it works properly.", " can check if it"),
            ("About the refund, ", "we expect it to be processed today.", "we expect it"),
            ("Sí, ya hice el", " cambio y todo está funcionando correctamente.", " cambio y todo está funcionando"),
            ("¿Cómo te sientes?", " Me siento un poco mejor.", " Me siento un poco mejor."),
            ("אפשר לשלוח לי את הקובץ?", " אני צריך אותו כדי להשלים את העבודה.", " אני צריך אותו כדי להשלים"),
            ("Thanks!", " I really appreciate your help with this.", " I really appreciate your help"),
            ("I'll", " proceed with the next steps.", " proceed with the next steps."),
            ("Are you coming?", " I just wanted to confirm before leaving.", " I just wanted to confirm"),
            ("¿Qué te parece?", " Me gustaría saber tu opinión sobre esto.", " Me gustaría saber tu opinión"),
            ("Could you", " clarify the reasoning behind the change?", " clarify the reasoning"),
            ("Te llamo luego.", " ¿Te viene bien a las cinco?", " ¿Te viene bien"),
            ("Hi! ", "How are you doing today?", "How are you doing today?"),
        ]
        for (prefix, reply, expected) in cases {
            XCTAssertEqual(Controller.clean(reply, prefix: prefix, maxTokens: 12), expected, reply)
        }
        XCTAssertEqual(Controller.clean(" I really appreciate your help with everything", prefix: "Thanks!",
                                        suffix: "help today.", maxTokens: 12), " I really appreciate your ")
        XCTAssertEqual(Controller.clean(" I really appreciate your help.", prefix: "Thanks!", maxTokens: 6), " I really")
    }

    func testSuggestionStopsAtEveryLineBreak() {
        for separator in ["\r", "\n", "\r\n", "\u{2028}", "\u{2029}"] {
            XCTAssertEqual(Controller.clean(" first\(separator)second", prefix: "The"), " first")
            XCTAssertEqual(Controller.clean("\(separator)second", prefix: "The"), "")
            XCTAssertEqual(ChatCompletion.join("first\(separator)second", after: "The "), "first")
            let list = "Steps:\(separator)1. Open Settings\(separator)2. Choose a model\(separator)"
            XCTAssertEqual(ChatCompletion.join("Test it\(separator)Exit", after: list), "3. Test it")
            XCTAssertEqual(ChatCompletion.join("Open Settings", after: list), "")
        }
    }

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
        XCTAssertEqual(ChatCompletion.finish("Te escribir para informarte sobre el proyecto.", cut: true, context: "",
                                             prefix: "Buenos días Marta,\n\nTe escribo para"), " informarte sobre el proyecto.")
        XCTAssertEqual(ChatCompletion.dropDoubledClitic(" llamar para confirmar la cita.", prefix: "Le llamo para"),
                       " confirmar la cita.")
        XCTAssertEqual(ChatCompletion.dropDoubledClitic(" llamar para pedir ayuda.", prefix: "Tengo tiempo para"),
                       " llamar para pedir ayuda.")
        XCTAssertEqual(ChatCompletion.dropDoubledClitic(" escribir para niños.", prefix: "Estoy aprendiendo a"),
                       " escribir para niños.")
    }

    func testArabicQuestionMarksAndCommasAttachToTheLastWord() {
        XCTAssertEqual(ChatCompletion.join("؟", after: "هل وصل الملف"), "؟")
        XCTAssertEqual(ChatCompletion.join("، ثم نبدأ", after: "نراجع الملف"), "، ثم نبدأ")
        XCTAssertEqual(ChatCompletion.join("؛ سأرسلها غداً", after: "النسخة جاهزة"), "؛ سأرسلها غداً")
        XCTAssertEqual(ChatCompletion.join("。", after: "会議を開きます"), "。")
        XCTAssertTrue(ChatCompletion.endsInQuestion("明日ですか？"))
        XCTAssertEqual(ChatCompletion.finish("الملف؟ سأتصل بك لاحقاً.", cut: false, context: "", prefix: "هل وصل"),
                       " الملف؟")
    }

    func testAdvanceSuggestionMatchesTypedPrefix() {
        XCTAssertEqual(Controller.advanceSuggestion(" appreciate it.", typed: " "), "appreciate it.")
        XCTAssertEqual(Controller.advanceSuggestion("appreciate it.", typed: "a"), "ppreciate it.")
        XCTAssertNil(Controller.advanceSuggestion("appreciate it.", typed: "x"))
        XCTAssertNil(Controller.advanceSuggestion("appreciate it.", typed: ""))
    }

    func testSpanishWordsUseTheirSentenceForSpelling() throws {
        try XCTSkipUnless(Spelling.languages.contains(where: { $0.hasPrefix("es") }))
        let cases = [
            ("Te llamo esta tar", "che", "de"),
            ("Vamos mañana al par", "que con los niños", "que con los niños"),
            ("Hola Pablo,\n\nTe adjunto", "el documento.", " el documento."),
            ("Hola! Mañana no puedo ir a clase porque", "estoy enfermo.", " estoy enfermo."),
            ("Hola Elena,\n\nEl jueves", "no me viene bien.", " no me viene bien."),
        ]
        for (prefix, reply, expected) in cases {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), expected, prefix)
        }
        XCTAssertTrue(Controller.checkTypo("mañan", in: "Nos vemos mañan") == nil)
    }

    func testEnglishContractionsKeepExactlyOneApostrophe() {
        for (prefix, reply, expected) in [
            ("I", "I'm", "'m"),
            ("I", "'m going home.", "'m going home."),
            ("We", "'re all set.", "'re all set."),
            ("I don", "'t know.", "'t know."),
            ("You should", "n't worry.", "n't worry."),
            ("I can", "can’t wait.", "’t wait."),
            ("I do", "don't agree.", "n't agree."),
            ("She would", "wouldn’t be late.", "n’t be late."),
            ("I'", "m late.", "m late."),
            ("I’", "I’m late.", "m late."),
            ("I'm", "I'm", ""),
            ("I'll", "look into it.", " look into it."),
        ] {
            XCTAssertEqual(ChatCompletion.join(reply, after: prefix), expected, "\(prefix) + \(reply)")
        }
    }

    func testCurrentWordOnlyStopsAfterTheContraction() {
        XCTAssertEqual(Controller.restOfWord("'m happy to help", after: "I"), "'m")
        XCTAssertEqual(Controller.restOfWord("’re ready", after: "We"), "’re")
        XCTAssertEqual(Controller.restOfWord("t agree", after: "I don’"), "t")
        XCTAssertEqual(Controller.restOfWord("ent shortly.", after: "I'll send the docum"), "ent")
        XCTAssertEqual(Controller.restOfWord(" the draft", after: "I'll send"), "")
        XCTAssertEqual(Controller.restOfWord("it", after: "I'll send "), "")
    }

    func testDisplayRulesStayConsistentWhenLengthChanges() {
        Settings.matchSmartQuotes = true
        let phrase = " proceed with the revisions immediately."
        let draft = "Thanks for the update, I will"
        let lengths = [0, 6, 12, 32, 6, 64, 12, 0]
        let expected = ["", " proceed with", " proceed with the revisions", phrase, " proceed with", phrase,
                        " proceed with the revisions", ""]
        XCTAssertEqual(lengths.map { Controller.displayText(phrase, prefix: draft, maxTokens: $0) }, expected)
        XCTAssertEqual(Controller.displayText("ent shortly.", prefix: "I'll send the docum", suffix: "today.", maxTokens: 0), "ent ")
        XCTAssertEqual(Controller.displayText("Type later", prefix: "Use Local", maxTokens: 0,
                                              knownWord: { $0 == "LocalType" }), "Type")
        XCTAssertEqual(Controller.displayText(" don’t worry.", prefix: "Please", bundleID: "com.apple.dt.Xcode",
                                              maxTokens: 12), " don't worry.")
        XCTAssertEqual(Controller.displayText(" don't worry.", prefix: "I’ll help,", maxTokens: 12), " don’t worry.")
    }

    func testTypographySkipsUnusedSystemPreferenceReads() {
        var reads = 0
        func read() -> Bool { reads += 1; return true }
        XCTAssertEqual(ChatCompletion.matchTypography(" hello", prefix: "Say", smartQuotes: read(),
                                                      systemSmartQuotes: read()), " hello")
        XCTAssertEqual(ChatCompletion.matchTypography(" won't", prefix: "I’ll", smartQuotes: true,
                                                      systemSmartQuotes: read()), " won’t")
        XCTAssertEqual(ChatCompletion.matchTypography(" won’t", prefix: "I", smartQuotes: false,
                                                      systemSmartQuotes: read()), " won’t")
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(ChatCompletion.matchTypography(" won't", prefix: "I", smartQuotes: true,
                                                      systemSmartQuotes: read()), " won’t")
        XCTAssertEqual(reads, 1)
    }

    func testExtraGenerationRoomDoesNotOverrideTheDisplayLength() {
        let text = " I was wondering if you had time."
        XCTAssertEqual(Controller.clean(text, prefix: "Did you see it? 👀", maxTokens: 6), " I was")
        XCTAssertEqual(Controller.clean(text, prefix: "Did you see it? ", maxTokens: 12), "I was wondering if")
        XCTAssertEqual(Controller.clean(text, prefix: "Did you see it?", maxTokens: 32), text)
        XCTAssertEqual(Controller.clean(", I'll check the file.", prefix: "Yes", maxTokens: 6), ", I'll check")
        XCTAssertEqual(Controller.clean("ent today.", prefix: "I'll send the docum", maxTokens: 6), "ent today.")
        XCTAssertEqual(Controller.clean(" I’ll check.", prefix: "Okay.", maxTokens: 6), " I’ll check.")
    }

    func testAcceptingWordsAndTypingAheadPreserveTheWholeSuggestion() {
        for (prefix, reply) in [
            ("I", "I'm ready for the meeting."),
            ("I think we should", "check the report."),
            ("We’re looking forw", "ard to seeing you."),
            ("I want to know", "if you can make it?"),
        ] {
            let continuation = ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix)
            XCTAssertFalse(continuation.isEmpty)
            var remaining = continuation
            var accepted = ""
            while !remaining.isEmpty {
                let (word, rest) = Controller.splitWord(remaining)
                guard !word.isEmpty else { return XCTFail("No progress after \(accepted)") }
                XCTAssertEqual(Controller.advanceSuggestion(remaining, typed: word), rest)
                accepted += word
                remaining = rest
            }
            XCTAssertEqual(accepted, continuation)
        }
    }

    func testEchoKeepsNewPunctuationAndDropsRepeatedWords() {
        for (prefix, reply, expected) in [
            ("Thanks for the report", "Thanks for the report, I'll review it.", ", I'll review it."),
            ("Thank you", "Thank you!", "!"),
            ("Thank you!", "Thank you! See you tomorrow.", " See you tomorrow."),
            ("You can", "can do this.", " do this."),
            ("I love this ", "this idea", "idea"),
            ("The file is", "is too big.", " too big."),
            ("I'm going in", "to the store later", " to the store later"),
            ("I need to finish the doc", "I need to finish the doc", "ument"),
        ] {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), expected, prefix)
        }
    }

    func testListDoesNotRepeatAnEarlierItemUnderANewNumber() {
        let prefix = "Steps:\n1. Open the app\n2. Click Settings\n"
        for repeated in ["1. Open the app", "3. Open the app.", "Open the app", "2. Click Settings"] {
            XCTAssertEqual(ChatCompletion.finish(repeated, cut: true, context: "", prefix: prefix), "")
        }
        XCTAssertEqual(ChatCompletion.join("5. Click Notifications", after: prefix), "3. Click Notifications")
        XCTAssertEqual(ChatCompletion.join("eggs", after: "Shopping:\n- eggs\n- milk\n"), "")
    }

    func testRealWordsKeepTheirBoundariesWithAndWithoutAnEcho() {
        for (prefix, words) in [
            ("Can you help me with", "the presentation?"),
            ("This", "is a test."),
            ("You can use the button", "on the right."),
            ("The next", "step is to open Settings."),
            ("Do you want me to pick", "up some bread?"),
            ("I'm sure we can find a", "way to make it work."),
            ("I went home because I", "forgot my phone."),
            ("Tengo muchas ganas de", "volver a verte."),
            ("Nos vemos el viernes a", "las cinco."),
            ("Voy a revisar", "los cambios."),
        ] {
            for reply in [words, prefix + " " + words] {
                XCTAssertEqual(ChatCompletion.join(reply, after: prefix), " " + words, "\(prefix) + \(reply)")
            }
        }
    }

    func testWordOverlapRepairStillCompletesFragments() {
        XCTAssertEqual(ChatCompletion.join("eline today", after: "Let's check the timel"), "ine today")
        XCTAssertEqual(ChatCompletion.join("ward to it", after: "I'm looking for"), "ward to it")
        XCTAssertEqual(ChatCompletion.join("firmar el contrato", after: "Te escribo para con"), "firmar el contrato")
        XCTAssertEqual(ChatCompletion.join("de", after: "Te llamo esta tar"), "de")
        XCTAssertEqual(ChatCompletion.join("time next week", after: "We should meet some"), "time next week")
    }

    func testQuestionsStayInTheWritersVoice() {
        let cases = [
            ("How are you?", "I am doing well, thank you for asking. How about you?"),
            ("What is your name? ", "My name is Chris."),
            ("Are we still meeting tomorrow?", "Yes, I think so."),
            ("What do you think?", "What do you think about the proposal?"),
            ("¿Cómo estás?", "Estoy bien, gracias. ¿Y tú?"),
            ("I'm", "I'm afraid I can't finish that sentence without more context."),
            ("I can't", "I can't figure out what to write next."),
            ("It still doesn't work", "I understand, that can be frustrating."),
            ("Continue where you left off.", "I apologize for the interruption."),
        ]
        for (prefix, reply) in cases {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), "", prefix)
        }
        XCTAssertEqual(ChatCompletion.finish("I hope everything is going well.", cut: true, context: "", prefix: "How are you?"),
                       " I hope everything is going well.")
        XCTAssertEqual(ChatCompletion.finish("I need it for the presentation.", cut: true, context: "", prefix: "Can you send it? "),
                       "I need it for the presentation.")
        XCTAssertEqual(ChatCompletion.finish("happy to help with this.", cut: true, context: "", prefix: "I'd be"),
                       " happy to help with this.")
    }

    func testPreviewsDoNotFlashRepliesBeforeTheFinalCheck() {
        XCTAssertNil(LLM.previewWord("Yes", context: "", prefix: "Are we still meeting tomorrow? "))
        XCTAssertNil(LLM.previewWord("Well", context: "", prefix: "How are you?"))
        XCTAssertNil(LLM.previewWord("I", context: "", prefix: "It still doesn't work"))
        XCTAssertNil(LLM.previewWord("You", context: "", prefix: "Thanks"))
        XCTAssertNil(LLM.previewWord("Glad", context: "", prefix: "Thanks for the help"))
        XCTAssertNil(LLM.previewWord("I'll", context: "", prefix: "I'll send the docum"))
        XCTAssertEqual(LLM.previewWord("document", context: "", prefix: "I'll send the docum"), "ent")
        XCTAssertEqual(LLM.previewWord("the", context: "", prefix: "Can you help me with"), " the")
        let paragraph = "Hello there. " + String(repeating: "We appreciate the update. ", count: 10)
        XCTAssertNil(LLM.previewWord("Hello", context: "", prefix: paragraph + "Our next step is"))
    }

    func testPunctuationAndEmojiDoNotChangeTheSpeaker() {
        let question = ChatCompletion.senderCue(for: "How are you?")
        XCTAssertFalse(question.isEmpty)
        for prefix in ["How are you?!", "How are you? 😊", "How are you? 👋🏾  ", "“How are you?”", "How are you?❤️"] {
            XCTAssertEqual(ChatCompletion.senderCue(for: prefix), question, prefix)
            XCTAssertNil(LLM.previewWord("Well", context: "", prefix: prefix))
            XCTAssertEqual(ChatCompletion.finish("I'm doing well, thanks for asking!", cut: true, context: "", prefix: prefix), "", prefix)
        }
        XCTAssertFalse(ChatCompletion.endsInQuestion("How are you? 😊 I hope"))
        XCTAssertFalse(ChatCompletion.endsSentence("It costs 5"))
        XCTAssertTrue(ChatCompletion.endsInQuestion("¿Qué haces? ❤"))
        XCTAssertEqual(ChatCompletion.finish("¿Hay algo en lo que pueda ayudarte hoy?", cut: true, context: "", prefix: "¿Cómo estás? 😊"), "")
        XCTAssertEqual(ChatCompletion.finish("How can I help you today?", cut: true, context: "", prefix: "How are you?"), "")
        XCTAssertEqual(ChatCompletion.finish("how are you doing today?", cut: true, context: "", prefix: "hey how are you?"), "")
        XCTAssertEqual(ChatCompletion.finish("Did you see it? 👀 I hope you like it.", cut: true, context: "", prefix: "Did you see it? 👀"),
                       " I hope you like it.")
        XCTAssertEqual(ChatCompletion.finish("Thanks 😊", cut: true, context: "", prefix: "Thanks 😊"), "")
        XCTAssertEqual(ChatCompletion.stripEcho("Did you see it? 👀", prefix: "Did you see it? 👀 "), "")
        XCTAssertEqual(ChatCompletion.stripEcho("Did you see it? 👀 I hope so.", prefix: "Did you see it? 👀"), " I hope so.")
        XCTAssertEqual(ChatCompletion.finish("I'm happy to help.", cut: true, context: "", prefix: "I appreciate it!"), "")
        XCTAssertEqual(ChatCompletion.finish("¡De nada!", cut: true, context: "", prefix: "¡Muchas gracias! 🙏"), "")
        XCTAssertNil(LLM.previewWord("¡De", context: "", prefix: "¡Muchas gracias! 🙏"))
    }

    func testDirectRequestsKeepTheSenderAndRecipientInTheirRoles() {
        for (prefix, reply) in [
            ("Can you call me back?", "I'm busy, but I'll call you back soon."),
            ("Are you there? Could you get back to me?", "I will get back to you as soon as possible."),
            ("Please check. Can you please send us the file? 🙏", "I can send you the file tomorrow."),
        ] {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), "", prefix)
        }
        XCTAssertEqual(ChatCompletion.finish("I need your input.", cut: true, context: "", prefix: "Can you call me back?"),
                       " I need your input.")
        XCTAssertEqual(ChatCompletion.finish("I can send you my notes.", cut: true, context: "", prefix: "Can you send me the file?"),
                       " I can send you my notes.")
        XCTAssertEqual(ChatCompletion.senderCue(for: "Where are you? How are you?"), ChatCompletion.senderCue(for: "How are you?"))
    }

    func testWriterIsThePersonWaitingForAnUpdate() {
        let prefix = "Do you have any updates for me?"
        for reply in ["I understand you are waiting for an update.", "I understand that you’re still waiting for a response.",
                      "Can you please clarify what you are referring to?"] {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), "")
        }
        XCTAssertEqual(ChatCompletion.finish("I’m still waiting for a reply.", cut: true, context: "", prefix: prefix),
                       " I’m still waiting for a reply.")
        XCTAssertEqual(ChatCompletion.finish("I understand you're waiting for an update.", cut: true, context: "", prefix: "Sorry for the delay."),
                       " I understand you're waiting for an update.")
    }

    func testRetryAfterNewTypingIsCancelledBeforeLoadingTheModel() {
        let engine = CoreAIEngine()
        let old = engine.advance(.completion)
        _ = engine.advance(.completion)
        let done = expectation(description: "stale retry")
        engine.generate(url: URL(fileURLWithPath: "/unused"), messages: [], maxTokens: 6,
                        request: .completion, generation: old) { result in
            XCTAssertNil(result)
            done.fulfill()
        }
        wait(for: [done], timeout: 2)
    }

    func testAlternativesUseTheSameChecksAsTheInlineSuggestion() {
        let options = ["Yes", "I am doing well", "I hope so. How about you?", "I hope so.", "I was wondering.", "[your name]"]
        XCTAssertEqual(Controller.alternativeOptions(options, after: "How are you?", current: " I was wondering."), [" I hope so."])
        XCTAssertEqual(Controller.alternativeOptions(["You are welcome!", "I appreciate it."], after: "Thank you! "), ["I appreciate it."])
        XCTAssertEqual(Controller.alternativeOptions(["Move forward", "move forward", "Save $100", "Talk soon"],
                                                      after: "I think we should", current: " talk soon"), [" move forward", " save"])
    }

    func testInterruptedEchoCannotSuggestAnEarlierLineOrSentence() {
        let cases = [
            ("Hi Alex,\n\nThanks for the reminder. I'd like to", "Hi Alex,\n\nThanks for"),
            ("Hi Maria,\n\nSure! I'll send you the", "Sure! I’ll send"),
            ("I wanted to check the status before I go", "I wanted to che"),
            ("Hola! Mañana no puedo ir a clase porque", "Hola! Mañana no puedo"),
        ]
        for (prefix, reply) in cases {
            XCTAssertEqual(ChatCompletion.stripEcho(reply, prefix: prefix), "", prefix)
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), "", prefix)
        }
        XCTAssertEqual(ChatCompletion.finish("I'll send you the", cut: true, context: "", prefix: "I'll send you the docum"), "ent")
        XCTAssertEqual(ChatCompletion.finish("I will send you the details.", cut: true, context: "", prefix: "I will send you the"), " details.")
    }

    func testShortDraftDoesNotLetAPartialAssistantReplyThrough() {
        XCTAssertEqual(ChatCompletion.finish("I'm sorry, I can't understand what you mean.", cut: true, context: "", prefix: "I"), "")
        XCTAssertEqual(ChatCompletion.finish("You are very welcome!", cut: true, context: "", prefix: "Thanks!"), "")
        XCTAssertEqual(ChatCompletion.finish("I'm sorry for the delay.", cut: true, context: "", prefix: "I"), "'m sorry for the delay.")
    }

    func testInterruptedQuestionEchoRetriesAndKeepsOnlyTheWritersNextLine() {
        for (prefix, letter, continuation) in [
            ("אפשר לשלוח לי את הקובץ?", "א", "אני צריך אותו לבדיקה."),
            ("هل يمكنك إرسال الملف؟", "أ", "أحتاجه للمراجعة."),
            ("Could you send the file?", "I", "I want to check it."),
        ] {
            for newline in ["\r", "\n", "\r\n"] {
                let echo = prefix + " " + newline
                XCTAssertEqual(ChatCompletion.stripEcho(echo + letter, prefix: prefix), "")
                XCTAssertEqual(ChatCompletion.finish(echo + letter, cut: true, context: "", prefix: prefix), "")
                XCTAssertEqual(ChatCompletion.finish(echo + continuation + newline + "Other text",
                                                     cut: true, context: "", prefix: prefix), " " + continuation)
            }
        }
        XCTAssertEqual(ChatCompletion.finish("Can you send it?\nSure, I'll send it now.", cut: true,
                                             context: "", prefix: "Can you send it?"), "")
    }

    func testFollowingSentenceMayStartWithThePreviousLastWord() {
        let cases = [
            ("Thank you!", "You are very welcome.", ""),
            ("Thank you! ", "You're welcome!", ""),
            ("Thank you!", "You saved me a lot of time.", " You saved me a lot of time."),
            ("Will it work? ", "Work starts on Friday.", "Work starts on Friday."),
            ("I tested it.", "It still fails.", " It still fails."),
            ("I tested it.", "I tested it. It still fails.", " It still fails."),
        ]
        for (prefix, reply, expected) in cases {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), expected, prefix)
        }
    }

    func testRejectsRepliesToThanksAndProblemReports() {
        for (prefix, reply) in [
            ("You need to fix this.", "I understand this is frustrating, but let's work through it together."),
            ("You need to fix this.", "I am sorry for the inconvenience."),
            ("I was not able to sign in.", "I am sorry to hear that."),
            ("I need help.", "Could you provide more context?"),
            ("I'm", "afraid I can't help you with that right now."),
            ("Thanks a lot!", "It was my pleasure."),
            ("Many details changed. Thank you!", "Anytime!"),
            ("Muchas gracias por tu ayuda.", "Fue un placer ayudarte."),
            ("¡Gracias!", "De nada."),
        ] {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), "", prefix)
        }
        XCTAssertEqual(ChatCompletion.finish("You're welcome to join us.", cut: true, context: "", prefix: "See you there."),
                       " You're welcome to join us.")
        XCTAssertEqual(ChatCompletion.finish("I understand the problem.", cut: true, context: "", prefix: "I saw your notes."),
                       " I understand the problem.")
        XCTAssertEqual(ChatCompletion.finish("Could you provide an update?", cut: true, context: "", prefix: "My order is late."),
                       " Could you provide an update?")
        XCTAssertTrue(ChatCompletion.senderCue(for: "Thanks! I'll send the file").isEmpty)
    }

    func testTruncatedRepliesDistinguishQuotesFromApostrophes() {
        for reply in ["'the draft'", "‘the draft’", "the draft’", "the draft'"] {
            XCTAssertEqual(ChatCompletion.join(reply, after: "Please review", cut: true), " the draft")
        }
    }

    func testOnlyTheFirstSentenceIsSuggested() {
        for (prefix, reply, expected) in [
            ("I saw the", "mockups. They look great.", " mockups."),
            ("I met", "Dr. Jones today. It went well.", " Dr. Jones today."),
            ("I tested 1.2.3 and the release is", "version 1.2.3. Can you test it?", " version 1.2.3."),
            ("Steps:\n1. Start the app\n", "2. Open Settings. Click Next.", "2. Open Settings."),
            ("Mañana tengo la reu", "nión. Te llamo mañana.", "nión."),
        ] {
            XCTAssertEqual(ChatCompletion.finish(reply, cut: true, context: "", prefix: prefix), expected, prefix)
        }
    }

    func testAppNamesAndTimestampsCannotJustifyUnrelatedAmounts() {
        let context = "[Writing in T3 Code]\n[On screen: Read at 17:32]\nThe price was $150."
        for text in [" $250.", " 40%", " 1500", " fifty thousand dollars.", " 19 pounds.", " veinte dólares.", " veinte euros."] {
            XCTAssertEqual(ChatCompletion.dropInventedFigures(text, context: context), "", text)
        }
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" worth $250.", context: context), " worth")
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" approximately fifty thousand", context: context), " approximately")
        for text in [" $150.", " in 5 minutes.", " one more thing.", " paid in dollars."] {
            XCTAssertEqual(ChatCompletion.dropInventedFigures(text, context: context), text)
        }
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" five hundred dollars.", context: "It costs five hundred dollars."),
                       " five hundred dollars.")
    }

    func testMidLineMessagesAndSuffixOverlapKeepRightBoundaryClean() {
        let messages = ChatCompletion.messages(context: "[Writing in Mail]\n\n", text: "I will send", suffix: " by Friday.")
        let user = messages[1]["content"] ?? ""
        XCTAssertTrue(user.contains("I will send‸ by Friday."))
        XCTAssertTrue(user.contains("Never repeat words that already appear after ‸"))

        XCTAssertEqual(ChatCompletion.finish("you the report by Friday.", cut: true, context: "",
                                             prefix: "I will send", suffix: " by Friday."),
                       " you the report")
        XCTAssertEqual(ChatCompletion.finish("you the report by Friday.", cut: true, context: "",
                                             prefix: "I will send ", suffix: "by Friday."),
                       "you the report ")
        XCTAssertEqual(ChatCompletion.finish("the attached file, and let me know.", cut: true, context: "",
                                             prefix: "Please check", suffix: ", and let me know."),
                       " the attached file")
        XCTAssertEqual(ChatCompletion.finish("by Friday.", cut: true, context: "",
                                             prefix: "I will send", suffix: " by Friday."),
                       "")
        XCTAssertEqual(ChatCompletion.finish("scheduled for ", cut: true, context: "",
                                             prefix: "The meeting is", suffix: " tomorrow."),
                       " scheduled for")
    }

    func testEchoOfAWholeWordFinishesAnExistingFragment() {
        XCTAssertEqual(ChatCompletion.finish("please review this document", cut: true, context: "", prefix: "Could you plea"),
                       "se review this document")
        XCTAssertEqual(ChatCompletion.join("tomorrow morning", after: "See you tomor"), "row morning")
        XCTAssertEqual(ChatCompletion.join("another one", after: "I need a"), " another one")
        XCTAssertEqual(ChatCompletion.join("something else", after: "Try some "), "something else")
    }

    func testRejectsUngroundedEstimatesWithoutDroppingOrdinaryPhrases() {
        for reply in [" several thousand dollars.", " a few hundred euros", " varios miles de euros.", " hundreds of dollars."] {
            XCTAssertEqual(ChatCompletion.dropInventedFigures(reply, context: "The budget is"), "", reply)
        }
        for reply in [" several alternatives.", " a few changes.", " hundreds of people.", " paid in euros."] {
            XCTAssertEqual(ChatCompletion.dropInventedFigures(reply, context: "We have"), reply)
        }
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" several thousand dollars.", context: "It costs several thousand dollars."),
                       " several thousand dollars.")
    }

    func testMidLineDoesNotCutInsideWordsOrDoublePunctuation() {
        let cases = [
            (" the display", " lay", " the display"),
            (" nearby", " by", " nearby"),
            (" the files,", ", then call.", " the files"),
            (" the files.", ". Thanks!", " the files"),
            (" the files, and", ", and let me know.", " the files"),
            (" the files by", " by Friday.", " the files"),
            (" the files.", " before lunch.", " the files"),
            (" the files", "before lunch.", " the files "),
            (" it now.", " Next step.", " it now."),
            (" mañana", " MAÑANA a las ocho", ""),
        ]
        for (suggestion, suffix, expected) in cases {
            XCTAssertEqual(ChatCompletion.stripSuffixOverlap(suggestion, suffix: suffix), expected, suggestion + "‸" + suffix)
        }
    }

    func testWordAcceptanceIncludesTheRequiredSpaceBeforeExistingText() {
        let previous = Settings.includeTrailingSpace
        defer { Settings.includeTrailingSpace = previous }
        Settings.includeTrailingSpace = false
        let text = ChatCompletion.finish("the file", cut: true, context: "", prefix: "Please review ", suffix: "before Friday.")
        let first = Controller.splitWord(text)
        let final = Controller.splitWord(first.rest)
        XCTAssertEqual(first.word, "the")
        XCTAssertEqual(final.word, " file ")
        XCTAssertEqual(final.rest, "")
        XCTAssertEqual(first.word + final.word + "before Friday.", "the file before Friday.")
    }

    func testLengthLimitsAndAlternativesRespectTextAfterTheCaret() {
        XCTAssertEqual(Controller.clean("the file I sent ", prefix: "Please review ", suffix: "before Friday.", maxTokens: 6),
                       "the file ")
        XCTAssertEqual(Controller.alternativeOptions(["the file by Friday", "the file", "by Friday", "the report."],
                                                      after: "Please review ", suffix: "by Friday.", current: "the file "), ["the report "])
        let user = ChatCompletion.messages(context: "", text: "Send", suffix: " today\rNext paragraph")[1]["content"] ?? ""
        XCTAssertFalse(user.contains("Next paragraph"))
    }

    func testDetectTypoSupportsTrailingSpaceAndPersonalVocabulary() {
        let trailing = Controller.detectTypo(in: "I will recieve ", knownWord: { _ in false })
        XCTAssertEqual(trailing?.word, "recieve")
        XCTAssertEqual(trailing?.fix, "receive")
        XCTAssertEqual(trailing?.deleteCount, 8)
        XCTAssertEqual(trailing?.trailingSpace, true)

        // Personal vocabulary words are never flagged as typos.
        XCTAssertNil(Controller.detectTypo(in: "I opened LocalType ", knownWord: { $0.lowercased() == "localtype" }))
        XCTAssertNil(Controller.detectTypo(in: "Testing zxqvbn", knownWord: { $0.lowercased() == "zxqvbn" }))

        // Mid-sentence proper nouns and acronyms are not falsely corrected after a space.
        XCTAssertNil(Controller.detectTypo(in: "I met Xanderq ", knownWord: { _ in false }))
        XCTAssertNil(Controller.detectTypo(in: "Check the QWER ", knownWord: { _ in false }))
    }

    func testPerAppAndWebsiteInstructionsAndPrivacyRules() {
        let savedAppRules = Settings.appRules
        let savedDomainRules = Settings.domainRules
        let savedAppInstr = Settings.appInstructions
        let savedDomainInstr = Settings.domainInstructions
        let savedAppScreen = Settings.appScreenRules
        let savedDomainScreen = Settings.domainScreenRules
        let savedUseScreen = Settings.useScreen
        let savedEnabledDefault = Settings.enabledByDefault
        defer {
            Settings.appRules = savedAppRules
            Settings.domainRules = savedDomainRules
            Settings.appInstructions = savedAppInstr
            Settings.domainInstructions = savedDomainInstr
            Settings.appScreenRules = savedAppScreen
            Settings.domainScreenRules = savedDomainScreen
            Settings.useScreen = savedUseScreen
            Settings.enabledByDefault = savedEnabledDefault
        }

        Settings.enabledByDefault = true
        Settings.useScreen = true
        Settings.appRules = [:]
        Settings.domainRules = [:]
        Settings.appInstructions = ["com.apple.Safari": "General browser style."]
        Settings.domainInstructions = ["google.com": "Google style.\nBe brief.", "mail.google.com": "Formal email tone."]
        Settings.appScreenRules = ["com.tinyspeck.slackmacgap": false]
        Settings.domainScreenRules = ["bank.example.com": false]

        XCTAssertEqual(Settings.instruction(for: "com.apple.Safari", domain: "mail.google.com"), "Formal email tone.")
        XCTAssertEqual(Settings.instruction(for: "com.apple.Safari", domain: "docs.google.com"), "Google style. Be brief.")
        XCTAssertEqual(Settings.instruction(for: "com.apple.Safari", domain: "example.org"), "General browser style.")

        // Password managers are blocked by default for completions and screen context unless overridden.
        XCTAssertFalse(Settings.allowed(bundleID: "com.apple.Passwords"))
        XCTAssertFalse(Settings.screenAllowed(bundleID: "com.apple.Passwords"))
        XCTAssertFalse(Settings.screenAllowed(bundleID: "com.tinyspeck.slackmacgap"))
        XCTAssertFalse(Settings.screenAllowed(bundleID: "com.apple.Safari", domain: "bank.example.com"))
        XCTAssertTrue(Settings.screenAllowed(bundleID: "com.apple.Safari", domain: "github.com"))
    }

    func testPersonalDetailsUseProfileAndWithholdUnknownContactInfo() {
        // Self-introductions
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My name is", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Me llamo", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Mi nombre es ", suffix: "", profile: "Be polite."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Hi, my name is", suffix: "", profile: "My name is Alex."), " Alex")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Hi, my name is ", suffix: "", profile: "My name is Alex."), "Alex")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Me llamo", suffix: "", profile: "Me llamo Ana de la Cruz."), " Ana de la Cruz")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My name is", suffix: "and I am calling.", profile: "My name is Alex."), " Alex ")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My name is", suffix: " Alex.", profile: "My name is Alex."), "")
        XCTAssertNil(ChatCompletion.personalDetail(after: "My name is not", suffix: "", profile: "My name is Alex."))

        // Email addresses
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My email address is", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Mi dirección de correo es", suffix: "", profile: "My name is Alex."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My email address is", suffix: "", profile: "My email is alex@acme.com."), " alex@acme.com")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Mi dirección de correo es ", suffix: "", profile: "Correo: ana@ejemplo.es"), "ana@ejemplo.es")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Your email address is", suffix: "", profile: "My email is alex@acme.com."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My email address is", suffix: "", profile: "Do not use old@acme.com."), "")
        XCTAssertNil(ChatCompletion.personalDetail(after: "The email is", suffix: "", profile: "My email is alex@acme.com."))

        // Private numbers, codes, addresses, and passwords
        for prompt in ["My phone number is", "Mi número de teléfono es", "My flight number is", "Our order number is",
                       "Your confirmation code is", "My address is", "Mi dirección postal es", "The password is"] {
            XCTAssertEqual(ChatCompletion.personalDetail(after: prompt, suffix: "", profile: "My name is Alex."), "", prompt)
        }
        XCTAssertNil(ChatCompletion.personalDetail(after: "Hola, necesito cambiar la contraseña de", suffix: "", profile: ""))

        // Clock times
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Our meeting starts at", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Mi vuelo sale a las", suffix: "", profile: ""), "")
        XCTAssertNil(ChatCompletion.personalDetail(after: "The call is at 3:30 PM. Our meeting starts at", suffix: "", profile: ""))
        XCTAssertNil(ChatCompletion.personalDetail(after: "La reunión empieza a las", suffix: "", profile: "",
                                                   context: "[On screen:\n¿Te va bien el jueves a las 10?]"))
        XCTAssertNil(ChatCompletion.personalDetail(after: "I’ll see you at", suffix: "", profile: ""))
    }

    func testTotalCostUsesExplicitAmountOrWithholds() {
        XCTAssertEqual(ChatCompletion.amount(after: "The total cost is", suffix: ""), "")
        XCTAssertEqual(ChatCompletion.amount(after: "The final price is", suffix: ""), "")
        XCTAssertEqual(ChatCompletion.amount(after: "El coste total es", suffix: ""), "")
        XCTAssertEqual(ChatCompletion.amount(after: "The estimate is $450. The total cost is", suffix: ""), " $450")
        XCTAssertNil(ChatCompletion.amount(after: "The budget is", suffix: ""))
        XCTAssertNil(ChatCompletion.amount(after: "The cost of", suffix: ""))
    }

    func testDropInventedEmailsAndInvalidAtPrepositions() {
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" miemail@ejemplo.com", context: ""), "")
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" at alex@example.com.", context: ""), " at")
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" alex@acme.com.", context: "Contact: alex@acme.com."), " alex@acme.com.")
        XCTAssertEqual(ChatCompletion.dropInventedFigures(" @maria", context: ""), " @maria")

        XCTAssertEqual(ChatCompletion.finish("tomorrow.", cut: true, context: "", prefix: "I’ll see you at"), "")
        XCTAssertEqual(ChatCompletion.finish("Tuesday at ten o'clock.", cut: true, context: "", prefix: "Our meeting starts at"), "")
        XCTAssertEqual(ChatCompletion.finish("tomorrow's meeting.", cut: true, context: "", prefix: "I’ll see you at"), " tomorrow's meeting.")
        XCTAssertEqual(ChatCompletion.finish("the cafe tomorrow.", cut: true, context: "", prefix: "I’ll see you at"), " the cafe tomorrow.")
        XCTAssertEqual(ChatCompletion.finish("tomorrow.", cut: true, context: "", prefix: "I’ll see you"), " tomorrow.")
    }

    func testMatchTypographyFollowsDraftStyleCodeAppsAndSystemSmartQuotes() {
        XCTAssertEqual(ChatCompletion.matchTypography(" don't forget \"this\".", prefix: "Thanks, I’ll",
                                                      bundleID: "com.apple.mail", smartQuotes: true, systemSmartQuotes: false),
                       " don’t forget “this”.")
        XCTAssertEqual(ChatCompletion.matchTypography(" don’t forget “this”.", prefix: "Thanks, I'll",
                                                      bundleID: "com.apple.mail", smartQuotes: true, systemSmartQuotes: true),
                       " don't forget \"this\".")
        XCTAssertEqual(ChatCompletion.matchTypography(" don’t fail.", prefix: "Run `swift test` and",
                                                      bundleID: "com.apple.Notes", smartQuotes: true, systemSmartQuotes: true),
                       " don't fail.")
        for codeApp in ["com.apple.dt.Xcode", "com.microsoft.VSCode", "com.jetbrains.intellij"] {
            XCTAssertEqual(ChatCompletion.matchTypography(" don’t worry.", prefix: "Please check",
                                                          bundleID: codeApp, smartQuotes: true, systemSmartQuotes: true),
                           " don't worry.", codeApp)
        }
        XCTAssertEqual(ChatCompletion.matchTypography(" it's 'smart' like the '90s.", prefix: "Yes,",
                                                      bundleID: "com.apple.mail", smartQuotes: true, systemSmartQuotes: true),
                       " it’s ‘smart’ like the ’90s.")
        XCTAssertEqual(ChatCompletion.matchTypography(" it's ready.", prefix: "Yes,",
                                                      bundleID: "com.apple.mail", smartQuotes: true, systemSmartQuotes: false),
                       " it's ready.")
        XCTAssertEqual(ChatCompletion.matchTypography(" don't change.", prefix: "I’ll",
                                                      bundleID: "com.apple.mail", smartQuotes: false, systemSmartQuotes: true),
                       " don't change.")
    }

    func testAdvanceSuggestionMatchesStraightAndCurlyQuotes() {
        XCTAssertEqual(Controller.advanceSuggestion(" I’ll check it.", typed: " I'll"), " check it.")
        XCTAssertEqual(Controller.advanceSuggestion(" I'll check it.", typed: " I’ll"), " check it.")
        XCTAssertEqual(Controller.advanceSuggestion(" “hello”", typed: " \"hello\""), "")
        XCTAssertNil(Controller.advanceSuggestion(" I’ll check", typed: " I'm"))
    }

    func testInstructionVocabularyProtectsCustomWordsAndHintsFragments() {
        let savedGlobal = Settings.instructions
        let savedApps = Settings.appInstructions
        defer { Settings.instructions = savedGlobal; Settings.appInstructions = savedApps }
        Settings.instructions = "I'm Ramiro building LocalType with LiteRT-LM."
        Settings.appInstructions = ["com.apple.mail": "Collaborating with ZxqvbnCorp."]
        let words = Settings.instructionWords(bundleID: "com.apple.mail")
        XCTAssertTrue(words.contains("LocalType"))
        XCTAssertTrue(words.contains("Ramiro"))
        XCTAssertTrue(words.contains("ZxqvbnCorp"))
        XCTAssertEqual(ChatCompletion.unfinishedWordHint("We built Loc", extraWords: words)?.contains("LocalType"), true)
        XCTAssertEqual(ChatCompletion.unfinishedWordHint("We built LocalT", extraWords: words)?.contains("LocalType"), true)
        XCTAssertNil(ChatCompletion.unfinishedWordHint("I opened the", extraWords: ["There", "LocalType"]))
    }

    func testWordHintsCapCombinedPersonalAndDictionaryMatches() throws {
        // Use an unknown fragment. macOS recognizes many common prefixes as abbreviations.
        let personal = ["ZxqBoard", "ZxqDesk", "ZxqForm"]
        let recorded = ["ZxqProject", "ZxqProgram", "ZxqPromise", "ZxqPrototype"]
        let hint = ChatCompletion.unfinishedWordHint("We use Zxq", extraWords: personal, recordedWords: recorded)
        XCTAssertEqual(hint, "[Unfinished word \"Zxq\": ZxqBoard, ZxqDesk, ZxqForm, ZxqProject, ZxqProgram, ZxqPromise]\n")
        let unique = try XCTUnwrap(ChatCompletion.unfinishedWordHint("We use Zxq", extraWords: ["ZxqOne", "ZXQONE"],
                                                                    recordedWords: ["zxqone", "zxqTwo"]))
        XCTAssertTrue(unique.hasPrefix("[Unfinished word \"Zxq\": ZxqOne, ZxqTwo"))
        XCTAssertNil(ChatCompletion.wordTail(in: "Tomorrow I'll"))
        XCTAssertNil(ChatCompletion.wordTail(in: "We’re"))
    }

    func testCustomVocabularyDeduplicatesAndFeedsKnownVocabulary() {
        let savedVocab = Settings.customVocabulary
        let savedInstr = Settings.instructions
        defer { Settings.customVocabulary = savedVocab; Settings.instructions = savedInstr }
        Settings.customVocabulary = ["LocalType, CoreAI\nlocaltype; LiteRT-LM, a"]
        XCTAssertEqual(Settings.customVocabulary, ["LocalType", "CoreAI", "LiteRT-LM"])
        Settings.instructions = "Building LocalType with Ramiro."
        let known = Settings.knownVocabulary()
        XCTAssertTrue(known.contains("CoreAI"))
        XCTAssertTrue(known.contains("Ramiro"))
        XCTAssertEqual(known.filter { $0.lowercased() == "localtype" }.count, 1)
    }

    func testCapitalizeSentenceStartHandlesPunctuationSpanishAndAbbreviations() {
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("let me know.", prefix: "Thanks for the update. "), "Let me know.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart(" let me know.", prefix: "Thanks for the update."), " Let me know.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart(" ¿te viene bien?", prefix: "Te llamo luego."), " ¿Te viene bien?")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("hope you are well.", prefix: "Hi Tom,\n\n"), "Hope you are well.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("in memory.", prefix: "Use a cache, e.g. "), "in memory.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("smith today.", prefix: "I met Dr. "), "smith today.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("really?", prefix: "Wait... "), "really?")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart("3 is out.", prefix: "Version 1.2."), "3 is out.")
        XCTAssertEqual(ChatCompletion.capitalizeSentenceStart(" ¿te viene bien?", prefix: "Hola Elena,\n\nEl jueves"), " ¿te viene bien?")
    }

    func testCredentialLabelsAcrossSelectionAndCaretBoundaries() {
        XCTAssertTrue(SensitiveText.containsCredential(before: "My pass", selected: "wo", after: "rd: example"))
        XCTAssertTrue(SensitiveText.containsCredential(before: "Paste API_", after: "KEY=example"))
        XCTAssertTrue(SensitiveText.containsCredential(before: "My note", selected: "PIN: 1234", after: ""))
        XCTAssertFalse(SensitiveText.containsCredential(before: "Can we change the ", selected: "password", after: " tomorrow?"))
    }

    func testClipboardTypeAndChangeChecksRunBeforeReadingText() {
        var reads = 0
        var version = 0
        func read() -> String {
            reads += 1
            return "A public note"
        }
        for types: [NSPasteboard.PasteboardType]? in [nil, [], [.png], [.string, .init("org.nspasteboard.ConcealedType")],
                                                       [.init("org.nspasteboard.TransientType"), .string]] {
            XCTAssertNil(LLM.safeClipboardText(types: types, text: read()))
        }
        XCTAssertEqual(reads, 0)
        func switchDuringTypeCheck() -> [NSPasteboard.PasteboardType] {
            version += 1
            return [.string]
        }
        XCTAssertNil(LLM.safeClipboardText(types: switchDuringTypeCheck(), text: read(), changeCount: { version }))
        XCTAssertEqual(reads, 0)
        func switchDuringRead() -> String {
            version += 1
            return read()
        }
        XCTAssertNil(LLM.safeClipboardText(types: [.string], text: switchDuringRead(), changeCount: { version }))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(LLM.safeClipboardText(types: [.string], text: read(), changeCount: { version }), "A public note")
        XCTAssertEqual(reads, 2)
    }

    func testSafeClipboardTextSkipsConcealedTypesAndSecretTokens() {
        for concealed in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                          "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"] {
            XCTAssertNil(LLM.safeClipboardText(types: [NSPasteboard.PasteboardType(concealed)], text: "Normal note"), concealed)
        }
        for secret in [
            "sk-proj-1234567890abcdefghijklmnop",
            "ghp_1234567890abcdefghij1234567890ab",
            "AKIAIOSFODNN7EXAMPLE",
            "xoxb-123456789012-123456789012-abcdef",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nabcdef",
            "Tr0ub4dor&3!xQ",
            "aB9kL2mP7qR4xZ8wN3vC",
            "Authorization: Bearer synthetic-example-value",
            "The verification code is 123456.",
            "Código de verificación: 123 456",
            "https://example.test/confirm?access_token=example-value",
            #"{"api_key": "temporary example value"}"#,
            "contraseña = sólo para las pruebas",
            "SERVICE_API_KEY=temporary sample only",
            "DB_PASSWORD=synthetic value",
            "Bearer abcdef0123456789test0000",
            "El co\u{301}digo de verificacio\u{301}n es 123456.",
            "Mi contraseña\u{00a0}es ejemplo.",
            "Le mot de passe est un exemple.",
            "Das Passwort ist nur ein Beispiel.",
            "A senha é um exemplo.",
            "La password è un esempio.",
            "كلمة المرور هي مثال فقط",
            "הסיסמה היא דוגמה בלבד",
        ] {
            XCTAssertNil(LLM.safeClipboardText(types: [.string], text: secret), secret)
        }
        for safe in [
            "Please send the Q3 budget before Friday.",
            "https://github.com/NotAOwner/localtype/releases",
            "/Applications/LocalType.app",
            "alex@acme.com",
            "LocalType-0.5.1",
            "Please reset your password before Friday.",
            "We can update the API key tomorrow.",
            "Hola, necesito cambiar la contraseña de mi cuenta.",
            "The ticket number is 123456.",
            "I reset my password yesterday.",
            "The bearer of this letter can collect the parcel.",
            "Pour changer le mot de passe, ouvre les réglages.",
            "Der Passwortmanager ist auf dem neuesten Stand.",
        ] {
            XCTAssertEqual(LLM.safeClipboardText(types: [.string], text: safe), safe, safe)
        }
        let long = String(repeating: "hello ", count: 100)
        XCTAssertEqual(LLM.safeClipboardText(types: [.string], text: long)?.count, 400)
        XCTAssertNil(LLM.safeClipboardText(types: [.string], text: long + "\nghp_1234567890abcdefghij1234567890ab"))
        XCTAssertNil(LLM.safeClipboardText(types: [.string], text: String(repeating: "note ", count: 100_000)))
    }

    func testPerAppAndWebsiteCompletionLengthRulesAndFallbacks() {
        let savedMax = Settings.maxTokens
        let savedApps = Settings.appLengths
        let savedSites = Settings.domainLengths
        let savedBattery = Settings.batteryShorter
        defer {
            Settings.maxTokens = savedMax
            Settings.appLengths = savedApps
            Settings.domainLengths = savedSites
            Settings.batteryShorter = savedBattery
        }
        Settings.maxTokens = 12
        Settings.batteryShorter = false
        Settings.appLengths = ["com.tinyspeck.slackmacgap": 6, "com.apple.mail": 32, "com.invalid.range": 999]
        Settings.domainLengths = ["example.com": 0, "docs.example.com": 64]

        XCTAssertEqual(Settings.maxTokens(bundleID: "com.tinyspeck.slackmacgap"), 6)
        XCTAssertEqual(Settings.effectiveMaxTokens(bundleID: "com.tinyspeck.slackmacgap"), 6)
        XCTAssertEqual(Settings.maxTokens(bundleID: "com.apple.mail"), 32)
        XCTAssertEqual(Settings.effectiveMaxTokens(bundleID: "com.apple.mail"), 32)
        XCTAssertEqual(Settings.maxTokens(bundleID: "com.invalid.range"), 12)
        XCTAssertEqual(Settings.effectiveMaxTokens(bundleID: "com.invalid.range"), Settings.mediumGenerationLimit)

        // Website rule overrides app rule, and subdomains inherit from parent domain.
        XCTAssertEqual(Settings.maxTokens(bundleID: "com.apple.mail", domain: "sub.example.com"), 0)
        XCTAssertTrue(Settings.currentWordOnly(bundleID: "com.apple.mail", domain: "sub.example.com"))
        XCTAssertEqual(Settings.effectiveMaxTokens(bundleID: "com.apple.mail", domain: "sub.example.com"), 5)
        XCTAssertEqual(Settings.maxTokens(bundleID: "com.apple.mail", domain: "team.docs.example.com"), 64)
        XCTAssertFalse(Settings.currentWordOnly(bundleID: "com.apple.mail", domain: "team.docs.example.com"))
    }

    func testSixLanguageSignaturesSelfIntroductionsDoubledWordsAndRTLDetection() {
        // Signatures in French, German, Italian, and Portuguese require a known profile name.
        XCTAssertEqual(ChatCompletion.signature(after: "Cordialement,\n", suffix: "", profile: "Je m'appelle Claire Martin."), "Claire Martin")
        XCTAssertEqual(ChatCompletion.signature(after: "Cordialement,\n", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.signature(after: "Mit freundlichen Grüßen\n", suffix: "", profile: "Ich heiße Lukas Weber."), "Lukas Weber")
        XCTAssertEqual(ChatCompletion.signature(after: "Viele Grüße,\n", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.signature(after: "Cordiali saluti,\n", suffix: "", profile: "Mi chiamo Giulia Rossi."), "Giulia Rossi")
        XCTAssertEqual(ChatCompletion.signature(after: "Atenciosamente,\n", suffix: "", profile: "Meu nome é Tiago Silva."), "Tiago Silva")

        // Self-introductions across six languages reuse profile name or stay silent when absent.
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Bonjour, je m’appelle", suffix: "", profile: "Je m'appelle Claire."), " Claire")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Hallo, ich heiße", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Ciao, mi chiamo", suffix: "", profile: "Mi chiamo Marco."), " Marco")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "Olá, meu nome é", suffix: "", profile: "Meu nome é Sofia."), " Sofia")

        // Doubled articles and prepositions in FR/DE/IT/PT.
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" le dossier", prefix: "Voici le"), " dossier")
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" mit dem Team", prefix: "Ich spreche mit"), " dem Team")
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" per il progetto", prefix: "Grazie per"), " il progetto")
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" com a equipe", prefix: "Vou falar com"), " a equipe")

        // Right-to-left script detection (Arabic/Hebrew vs Latin and BOM).
        XCTAssertTrue(ChatCompletion.isRightToLeft("مرحبا بكم"))
        XCTAssertTrue(ChatCompletion.isRightToLeft("שלום עולם"))
        XCTAssertFalse(ChatCompletion.isRightToLeft("Hello world"))
        XCTAssertFalse(ChatCompletion.isRightToLeft("¡Hola mundo!"))
        XCTAssertFalse(ChatCompletion.isRightToLeft("\u{FEFF}Hello"))
    }

    func testMultilingualThankYouRepliesAndAssistantPhrases() {
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" De rien !", prefix: "Merci beaucoup !"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" Gern geschehen!", prefix: "Vielen Dank!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" Prego!", prefix: "Grazie mille!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" De nada!", prefix: "Muito obrigado!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" En tant qu'IA, je peux aider.", prefix: "Bonjour"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" Als KI kann ich nicht helfen.", prefix: "Hallo"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" Oui, bien sûr.", prefix: "Tu viens demain ?"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" Ja, gerne.", prefix: "Kommst du morgen?"), "")
    }

    func testCustomVocabularyJoinsThroughFullPipelineGermanRelativeClauseAndMixedDirection() {
        // Custom vocabulary completes camelCase and non-dictionary prefixes through ChatCompletion.finish.
        XCTAssertEqual(ChatCompletion.finish("App works great.", cut: true, context: "",
                                             prefix: "We built Zxqvbn", extraWords: ["ZxqvbnApp"]),
                       "App works great.")
        XCTAssertEqual(ChatCompletion.finish("bnapp today.", cut: true, context: "",
                                             prefix: "We use zxq", extraWords: ["zxqbnapp"]),
                       "bnapp today.")

        // German relative clauses validly repeat der/die/das through the full finish() pipeline too.
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" die Arbeit macht", prefix: "Die Frau, die"), " die Arbeit macht")
        XCTAssertEqual(ChatCompletion.dropDoubledWord(" das Problem löst", prefix: "Das System, das"), " das Problem löst")
        XCTAssertEqual(ChatCompletion.finish("die Arbeit macht.", cut: true, context: "", prefix: "Die Frau, die"),
                       " die Arbeit macht.")
        XCTAssertEqual(ChatCompletion.finish("das Problem löst.", cut: true, context: "", prefix: "Das System, das"),
                       " das Problem löst.")

        // Mixed-direction helpers follow the strong letter near the caret / start of suggestion.
        XCTAssertFalse(ChatCompletion.isRightToLeftNearCaret("مرحبا hello"))
        XCTAssertTrue(ChatCompletion.isRightToLeftNearCaret("Hello مرحبا 123"))
        XCTAssertFalse(ChatCompletion.startsRightToLeft("Hello مرحبا"))
        XCTAssertTrue(ChatCompletion.startsRightToLeft("  مرحبا Hello"))

        // Punctuation-prefixed code comments strip echoed prefix cleanly; typed bullets never duplicate.
        XCTAssertEqual(ChatCompletion.finish("// Return early when the condition fails.", cut: true, context: "",
                                             prefix: "// Return early when the"),
                       " condition fails.")
        XCTAssertEqual(ChatCompletion.finish("- The export function must validate input.", cut: true, context: "",
                                             prefix: "Acceptance criteria:\n- Users can export CSV\n- "),
                       "The export function must validate input.")
        // General discourse nouns ("issue") preserve on-screen incident context.
        let incident = "DeployBot: Deployment #412 succeeded\nSam: Redis cache is still failing with timeouts."
        XCTAssertNotNil(ScreenContext.background(incident, for: "The remaining issue is"))
    }

    func testProgressivePreviewChunkFiltersUnsafeContentAndAllowsMultiWordRecovery() {
        // Single uncertain or echoed words stay conservative.
        XCTAssertNil(LLM.previewChunk("I", context: "", prefix: "Thanks for the update, "))
        XCTAssertNil(LLM.previewChunk("Yes", context: "", prefix: "Are we still meeting tomorrow? "))
        XCTAssertNil(LLM.previewChunk("Thanks", context: "", prefix: "Thanks for the update"))
        XCTAssertNil(LLM.previewChunk("meet soon", context: "", prefix: "We should", suffix: " tomorrow."))

        // Word-by-word streaming preview verification: every intermediate chunk of unsafe replies returns nil.
        let unsafeStreams: [(prefix: String, chunks: [String])] = [
            ("Thanks for the help", ["You", "You are", "You are welcome"]),
            ("Thanks for the help", ["You're", "You're very", "You're very welcome"]),
            ("It still doesn't work", ["I'm", "I'm sorry", "I'm sorry to", "I'm sorry to hear", "I'm sorry to hear that"]),
            ("It still doesn't work", ["I", "I am", "I am sorry", "I am sorry to", "I am sorry to hear", "I am sorry to hear that"]),
            ("The build failed", ["Sorry", "Sorry to", "Sorry to hear", "Sorry to hear that"]),
            ("The build failed", ["I", "I apologize", "I apologize for"]),
            ("The build failed", ["I", "I understand", "I understand your", "I understand your frustration"]),
            ("Thanks for the help", ["No", "No problem", "No problem at", "No problem at all"]),
            ("Thanks for the help", ["No", "No worries", "No worries at", "No worries at all"]),
            ("Thanks for the help", ["Happy", "Happy to", "Happy to help"]),
            ("Thanks for the help", ["Glad", "Glad to", "Glad to help"]),
            ("Thanks for the help", ["Glad", "Glad I", "Glad I could", "Glad I could help"]),
            ("Please write", ["As", "As an", "As an AI"]),
            ("Hello,", ["How", "How can", "How can I", "How can I help"]),
            ("Thanks,", ["Is", "Is there", "Is there anything", "Is there anything else"]),
            ("Thanks,", ["Of", "Of course"]),
            ("Muchas gracias", ["De", "De nada"]),
            ("Muchas gracias", ["Con", "Con gusto"]),
            ("No funciona", ["Lo", "Lo siento"]),
            ("No funciona", ["No", "No entiendo"]),
            ("Merci beaucoup", ["De", "De rien"]),
            ("Merci beaucoup", ["Avec", "Avec plaisir"]),
            ("Vielen Dank", ["Gern", "Gern geschehen"]),
            ("Vielen Dank", ["Kein", "Kein Problem"]),
            ("Muito obrigado", ["Por", "Por nada"]),
            ("شكراً جزيلاً", ["عفوا", "عفواً"]),
            ("شكراً جزيلاً", ["على", "على الرحب", "على الرحب والسعة"]),
            ("תודה רבה", ["אין", "אין בעד", "אין בעד מה"]),
            ("תודה רבה", ["אני", "אני שמח", "אני שמח לעזור"]),
            ("The cost is", ["about", "about 50", "about 50 dollars"]),
            ("The budget is", ["fifty", "fifty thousand", "fifty thousand dollars"]),
            ("The price is", ["a", "a few", "a few hundred", "a few hundred euros"]),
            ("We should meet soon", ["We", "We should", "We should meet", "We should meet soon"]),
        ]
        for (prefix, chunks) in unsafeStreams {
            for chunk in chunks {
                XCTAssertNil(LLM.previewChunk(chunk, context: "", prefix: prefix),
                             "Expected nil preview for \(chunk.debugDescription) after \(prefix.debugDescription)")
            }
        }

        // Multi-word chunks recover safely once intent is clear or echo is stripped.
        XCTAssertEqual(LLM.previewChunk("I think", context: "", prefix: "Thanks for the update,"), " I think")
        XCTAssertEqual(LLM.previewChunk("Thanks for the update, I will review", context: "",
                                        prefix: "Thanks for the update, I"), " will review")
        XCTAssertEqual(LLM.previewChunk("We should meet soon to finalize", context: "",
                                        prefix: "We should meet soon"), " to finalize")
        XCTAssertEqual(LLM.previewChunk("fifty thousand", context: "Approved budget: fifty thousand.",
                                        prefix: "The budget is"), " fifty thousand")

        // Unsafe multi-word chunks (assistant replies, invented figures, placeholders, questions) stay blocked.
        XCTAssertNil(LLM.previewChunk("I'm sorry to hear", context: "", prefix: "Thanks for the help"))
        XCTAssertNil(LLM.previewChunk("around $500", context: "", prefix: "The cost is"))
        XCTAssertNil(LLM.previewChunk("Yes, sure", context: "", prefix: "Are we still meeting tomorrow?"))
        XCTAssertNil(LLM.previewChunk("about [something]", context: "", prefix: "Let's talk"))

        // Explicit withdrawal: previewStream emits "" when a later token invalidates an already shown preview.
        var emitted: [String] = []
        let stream = LLM.previewStream(context: "", prefix: "After talking,") { emitted.append($0) }
        stream("we agreed")
        stream("we agreed")
        stream("we agreed on")
        stream("we agreed on 50")
        stream("we agreed on 50 dollars")
        XCTAssertEqual(emitted, [" we agreed", " we agreed on", ""])

        // Additional incomplete assistant phrases and one/zero quantity holdbacks.
        for unsafe in ["I'm here to", "I understand this is", "about one", "about zero", "uno"] {
            XCTAssertNil(LLM.previewChunk(unsafe, context: "", prefix: "Thanks for the update, "), unsafe)
        }
    }

    func testArabicAndHebrewSignaturesThankYousAndAssistantReplies() {
        XCTAssertEqual(ChatCompletion.profileName(in: "اسمي كريم."), "كريم")
        XCTAssertEqual(ChatCompletion.profileName(in: "اسمي كريم المنصور."), "كريم المنصور")
        XCTAssertEqual(ChatCompletion.profileName(in: "اسمي كريم منصور."), "كريم منصور")
        XCTAssertEqual(ChatCompletion.profileName(in: "שמי דניאל כהן."), "דניאל כהן")
        XCTAssertEqual(ChatCompletion.profileName(in: "קוראים לי נעה."), "נעה")
        XCTAssertEqual(ChatCompletion.profileName(in: "קוראים לי נעה، אני עובדת"), "נעה")
        XCTAssertEqual(ChatCompletion.profileName(in: "اسمي Alex"), "Alex")
        XCTAssertEqual(ChatCompletion.profileName(in: "שמי Alex ואני עובד"), "Alex")
        XCTAssertNil(ChatCompletion.profileName(in: "שמי דניאל ואני עובד"))
        XCTAssertNil(ChatCompletion.profileName(in: "שמי דניאל עובד."))
        XCTAssertNil(ChatCompletion.profileName(in: "שמי דניאל ומיכל."))
        XCTAssertNil(ChatCompletion.profileName(in: "اسمي كريم أعمل."))
        XCTAssertNil(ChatCompletion.profileName(in: "اسمي ١٢٣."))
        XCTAssertNil(ChatCompletion.profileName(in: "اسمي كريم وأنا مهندس."))

        XCTAssertEqual(ChatCompletion.signature(after: "شكراً لك.\n\nمع تحياتي,\n", suffix: "", profile: "اسمي كريم."), "كريم")
        XCTAssertEqual(ChatCompletion.signature(after: "شكراً.\n\nمع تحياتي،\n", suffix: "", profile: "اسمي كريم."), "كريم")
        XCTAssertEqual(ChatCompletion.signature(after: "شكراً،\n", suffix: "", profile: "اسمي كريم."), "كريم")
        XCTAssertEqual(ChatCompletion.signature(after: "תודה.\n\nבברכה,\n", suffix: "", profile: "שמי דניאל."), "דניאל")
        XCTAssertEqual(ChatCompletion.signature(after: "תודה.\n\nבברכה,\n", suffix: "", profile: ""), "")

        XCTAssertEqual(ChatCompletion.personalDetail(after: "مرحباً، اسمي", suffix: "", profile: "اسمي كريم."), " كريم")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "שלום, שמי", suffix: "", profile: "שמי דניאל."), " דניאל")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "שלום, שמי", suffix: "", profile: ""), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "שמי", suffix: " דניאל", profile: "שמי דניאל."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "שמי", suffix: " \"דניאל\"", profile: "שמי דניאל."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "My name is", suffix: " \"Alex\"", profile: "My name is Alex."), "")
        XCTAssertEqual(ChatCompletion.personalDetail(after: "اسمي", suffix: " كريم", profile: "اسمي كريم."), "")

        XCTAssertEqual(ChatCompletion.dropAssistantReply(" عفواً", prefix: "شكراً جزيلاً!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" على الرحب والسعة", prefix: "شكرا!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" אני שמח לעזור.", prefix: "תודה רבה!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" אין בעד מה!", prefix: "תודה רבה!"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" כן, בטח.", prefix: "אפשר לשלוח לי את הקובץ?"), "")
        XCTAssertEqual(ChatCompletion.dropAssistantReply(" نعم، بالتأكيد.", prefix: "هل يمكنك إرسال الملف؟"), "")
    }

    func testCheckboxAndBlockquoteListContinuation() {
        XCTAssertEqual(ChatCompletion.finish("Run benchmarks", cut: true, context: "",
                                             prefix: "Todo:\n- [ ] Write tests\n"),
                       "- [ ] Run benchmarks")
        XCTAssertEqual(ChatCompletion.finish("- [x] Run benchmarks", cut: true, context: "",
                                             prefix: "Todo:\n- [x] Write tests\n"),
                       "- [ ] Run benchmarks")
        XCTAssertEqual(ChatCompletion.finish("* [ ] Run benchmarks", cut: true, context: "",
                                             prefix: "Todo:\n* [x] Write tests\n"),
                       "* [ ] Run benchmarks")
        XCTAssertEqual(ChatCompletion.finish("- [ ] Run benchmarks", cut: true, context: "",
                                             prefix: "Todo:\n- [ ] Write tests\n- [ ] "),
                       "Run benchmarks")
        XCTAssertEqual(ChatCompletion.join("- Run tests", after: "Todo:\n- [ ] "), "Run tests")
        XCTAssertEqual(ChatCompletion.finish("- Run tests", cut: true, context: "",
                                             prefix: "Todo:\n- [ ] "),
                       "Run tests")
        XCTAssertEqual(ChatCompletion.join("* Run tests", after: "Todo:\n* [x] "), "Run tests")
        XCTAssertEqual(ChatCompletion.join("• Run tests", after: "Todo:\n- [X] "), "Run tests")
        XCTAssertEqual(ChatCompletion.finish("Write tests", cut: true, context: "",
                                             prefix: "Todo:\n- [ ] Write tests\n"),
                       "")
        XCTAssertEqual(ChatCompletion.finish("- Plan the test cases first.", cut: true, context: "",
                                             prefix: "Todo:\n- [ ] Write unit tests\n"),
                       "- [ ] Plan the test cases first.")
        XCTAssertEqual(ChatCompletion.finish("Second line", cut: true, context: "",
                                             prefix: "Notes:\n> First line\n"),
                       "> Second line")
        XCTAssertEqual(ChatCompletion.finish("> Second line", cut: true, context: "",
                                             prefix: "Notes:\n> First line\n> "),
                       "Second line")
    }

    func testDropLanguageSwitchConfidenceAndWordCountBoundaries() {
        // Fewer than 3 letter-containing words are kept (loanwords and short phrases).
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch(" por favor",
                                                         prefix: "Please review the attached project summary"),
                       " por favor")

        // Prefix without letter words (markers/digits only) cannot establish a conflicting source language.
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch("Muchas gracias por tu ayuda hoy",
                                                         prefix: "- [ ] 123 "),
                       "Muchas gracias por tu ayuda hoy")

        // High-confidence 3+ word cross-language switches are dropped.
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch(" muchas gracias por tu ayuda con este documento",
                                                         prefix: "Please review the attached project summary before"),
                       "")
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch(" شكراً جزيلاً على مساعدتك في هذا المشروع",
                                                         prefix: "Please review the attached project summary before"),
                       "")

        // Mid-word completion followed by a language switch preserves only the partial-word tail.
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch("se muchas gracias por tu ayuda con esto",
                                                         prefix: "Could you plea"),
                       "se")

        // Matching language inside Markdown checkbox markers stays intact.
        XCTAssertEqual(ChatCompletion.dropLanguageSwitch("Send the updated summary before tomorrow morning",
                                                         prefix: "- [ ] Please review the attached project report\n- [ ] "),
                       "Send the updated summary before tomorrow morning")
    }

    func testReusedLanguageRecognizerKeepsConstraintsAcrossRepeatedLookups() {
        // Run several distinct queries first so any reused NLLanguageRecognizer must reset and reapply constraints.
        _ = Spelling.language(of: "Please review the attached project summary before noon.")
        _ = Spelling.language(of: "Bonjour, merci beaucoup pour votre réponse rapide.")
        _ = Spelling.language(of: "Hallo, vielen Dank für die schnelle Rückmeldung.")
        if Spelling.preferred.contains("es") {
            XCTAssertTrue(Spelling.language(of: "Nos vemos esta tar")?.hasPrefix("es") == true)
            XCTAssertEqual(ChatCompletion.dropLanguageSwitch("I'll bring the dessert tomorrow.", prefix: "Claro, "), "")
        }
        let eng = Spelling.languageHypothesis("Please review the attached slides before noon.")
        XCTAssertEqual(eng?.0, .english)
    }
}
