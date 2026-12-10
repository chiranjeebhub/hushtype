import XCTest
@testable import HushtypeCore

final class TranscriptCleanerTests: XCTestCase {
    func testRequestShape() throws {
        let request = try TranscriptCleaner(apiKey: "sk-ant-test")
            .makeRequest(transcript: "um so the meeting is at 5 no 6", vocabulary: ["Hushtype"])
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "sk-ant-test")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "anthropic-version"))

        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "claude-haiku-5-5")
        XCTAssertNil(body["temperature"])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.first?["content"] as? String)
        XCTAssertTrue(content.contains("<transcript>\num so the meeting is at 5 no 6\n</transcript>"))
        XCTAssertTrue(content.contains("<dictionary>\nHushtype\n</dictionary>"))
    }

    func testRequestStreamsAndCachesSystemPrompt() throws {
        let request = try TranscriptCleaner(apiKey: "k").makeRequest(transcript: "hello there", vocabulary: [])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["stream"] as? Bool, true)
        let system = try XCTUnwrap(body["system"] as? [[String: Any]])
        XCTAssertEqual(system.first?["text"] as? String, TranscriptCleaner.systemPrompt)
        XCTAssertNotNil(system.first?["cache_control"])
        XCTAssertLessThanOrEqual(try XCTUnwrap(body["max_tokens"] as? Int), 4096)
    }

    func testRequestCarriesContext() throws {
        let context = DictationContext(appName: "Slack", bundleID: "com.tinyspeck.slackmacgap",
                                       textBefore: "Thanks Priyanka, I'll", textAfter: "")
        let request = try TranscriptCleaner(apiKey: "k").makeRequest(transcript: "send it tomorrow", vocabulary: [],
                                                                     context: context)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any])
        let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? String)
        XCTAssertTrue(content.contains("<app>\nSlack — com.tinyspeck.slackmacgap"))
        XCTAssertTrue(content.contains("chat app"))
        XCTAssertTrue(content.contains("<before_cursor>\nThanks Priyanka, I'll\n</before_cursor>"))
        XCTAssertFalse(content.contains("<after_cursor>"))
    }

    func testStreamEvents() {
        XCTAssertEqual(TranscriptCleaner.streamEvent(from: #"data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}"#), .text("Hi"))
        XCTAssertEqual(TranscriptCleaner.streamEvent(from: #"data: {"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{"output_tokens":1}}"#), .stop("refusal"))
        XCTAssertEqual(TranscriptCleaner.streamEvent(from: #"data: {"type":"message_stop"}"#), .end)
        XCTAssertEqual(TranscriptCleaner.streamEvent(from: #"data: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#), .error("Overloaded"))
        XCTAssertNil(TranscriptCleaner.streamEvent(from: "event: content_block_delta"))
        XCTAssertNil(TranscriptCleaner.streamEvent(from: #"data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"x"}}"#))
    }
}

final class DictationContextTests: XCTestCase {
    func testStyleFromBundleID() {
        XCTAssertEqual(WritingStyle.forApp(bundleID: "com.tinyspeck.slackmacgap"), .casual)
        XCTAssertEqual(WritingStyle.forApp(bundleID: "com.apple.mail"), .formal)
        XCTAssertEqual(WritingStyle.forApp(bundleID: "com.microsoft.VSCode"), .technical)
        XCTAssertEqual(WritingStyle.forApp(bundleID: "com.example.unknown"), .neutral)
        XCTAssertEqual(WritingStyle.forApp(bundleID: nil), .neutral)
    }

    func testUsersStyleWinsOverHushtypesPick() {
        var context = DictationContext(bundleID: "com.tinyspeck.slackmacgap")
        XCTAssertEqual(context.style, .casual)
        context.styleOverride = .formal
        XCTAssertEqual(context.style, .formal)
        XCTAssertTrue(TranscriptCleaner.contextBlock(context).contains(WritingStyle.formal.guidance))
    }

    func testNearbyTermsPicksNamesNotSentenceStarts() {
        let context = DictationContext(textBefore: "Hello team. Can Priyanka review the PR4 changes in HushtypeCore? The")
        let terms = context.nearbyTerms
        XCTAssertTrue(terms.contains("Priyanka"))
        XCTAssertTrue(terms.contains("PR4"))
        XCTAssertTrue(terms.contains("HushtypeCore"))
        XCTAssertFalse(terms.contains("Hello"))
        XCTAssertFalse(terms.contains("Can"))
        XCTAssertFalse(terms.contains("The"))
    }

    func testFitContinuesSentence() {
        let context = DictationContext(textBefore: "I think we should", textAfter: "")
        XCTAssertEqual(context.fit("Ship it on Friday."), " ship it on Friday.")
        XCTAssertEqual(context.fit("I agree."), " I agree.")
        XCTAssertEqual(context.fit("API changes first."), " API changes first.")
    }

    func testFitAfterSentenceKeepsCapitalAndAddsSpace() {
        let context = DictationContext(textBefore: "Done.", textAfter: "")
        XCTAssertEqual(context.fit("Next step is review."), " Next step is review.")
        XCTAssertEqual(DictationContext(textBefore: "Done. ").fit("Next."), "Next.")
        XCTAssertEqual(DictationContext().fit("Hello."), "Hello.")
    }

    func testFitMidSentenceDropsPeriodAndSpacesAfter() {
        let context = DictationContext(textBefore: "we can ", textAfter: "tomorrow if needed")
        XCTAssertEqual(context.fit("Meet at noon."), "meet at noon ")
    }

    func testFitLeavesSelectionReplacementAlone() {
        let context = DictationContext(textBefore: "we", textAfter: "", selectedText: "old words")
        XCTAssertEqual(context.fit("New words."), "New words.")
    }
}

final class LatencyStatsTests: XCTestCase {
    func testPercentiles() throws {
        let stats = try XCTUnwrap(LatencyStats([0.5, 0.4, 0.6, 0.3, 2.0, 0.5, 0.45, 0.55, 0.35, 0.7]))
        XCTAssertEqual(stats.count, 10)
        XCTAssertEqual(stats.median, 0.5)
        XCTAssertEqual(stats.p90, 0.7)
        XCTAssertNil(LatencyStats([]))
    }
}

final class DictationPipelineTests: XCTestCase {
    func testTranscriptPassesThroughWithoutCleaner() async throws {
        let pipeline = DictationPipeline(cleaner: nil, vocabulary: [])
        let result = try await pipeline.polish("  hello  ", releasedAt: Date())
        XCTAssertEqual(result.text, "hello")
        XCTAssertEqual(result.raw, "hello")
    }

    func testEmptyTranscriptThrowsNoSpeech() async {
        let pipeline = DictationPipeline(cleaner: nil, vocabulary: [])
        do {
            _ = try await pipeline.polish(" ", releasedAt: Date())
            XCTFail("expected noSpeech")
        } catch {
            XCTAssertEqual(error as? HushtypeError, .noSpeech)
        }
    }

    func testShortCleanPhraseSkipsClaude() async throws {
        // An empty key would throw if Claude were called; the raw text coming back proves it wasn't.
        let pipeline = DictationPipeline(cleaner: TranscriptCleaner(apiKey: ""), vocabulary: [])
        let result = try await pipeline.polish("Sounds good, see you then.", releasedAt: Date())
        XCTAssertEqual(result.text, "Sounds good, see you then.")
    }

    func testNeedsPolish() {
        XCTAssertFalse(TranscriptCleaner.needsPolish("Sounds good, see you then."))
        XCTAssertTrue(TranscriptCleaner.needsPolish("Um, can you send it over?"))
        XCTAssertTrue(TranscriptCleaner.needsPolish("Meet at 5, no, 6."))
        XCTAssertTrue(TranscriptCleaner.needsPolish("I think the the build is broken."))
        XCTAssertTrue(TranscriptCleaner.needsPolish("This is a longer sentence that has more than eight words in it."))
    }

    func testNeedsPolishByLevel() {
        let long = "This is a longer sentence that has more than eight words in it."
        // Light only polishes when there's something to take out.
        XCTAssertFalse(TranscriptCleaner.needsPolish(long, level: .light))
        XCTAssertTrue(TranscriptCleaner.needsPolish("Um, " + long, level: .light))
        // Medium skips short clean phrases, up to the limit it's given.
        XCTAssertTrue(TranscriptCleaner.needsPolish(long, level: .medium))
        XCTAssertFalse(TranscriptCleaner.needsPolish(long, level: .medium, shortPhraseWords: 16))
        // High always polishes.
        XCTAssertTrue(TranscriptCleaner.needsPolish("Sounds good.", level: .high))
    }

    func testLevelGoesInTheMessageNotTheSystemPrompt() {
        let light = TranscriptCleaner.cleanupContent(transcript: "hi", vocabulary: [], context: nil, keepVerbatim: [],
                                                     level: .light)
        let medium = TranscriptCleaner.cleanupContent(transcript: "hi", vocabulary: [], context: nil, keepVerbatim: [],
                                                      level: .medium)
        XCTAssertTrue(light.contains("<level>"))
        XCTAssertFalse(medium.contains("<level>"))
        XCTAssertTrue(OnDeviceCleaner.instructions(hasCursorText: false, hasKeepVerbatim: false, level: .high)
            .contains("Cleanup level: high"))
    }

    func testHighLevelPolishesShortPhrases() async throws {
        // At high, even a short clean phrase goes to the polisher; an empty key makes that fail,
        // which falls back to the raw text with a reason.
        let pipeline = DictationPipeline(cleaner: TranscriptCleaner(apiKey: ""), vocabulary: [], level: .high)
        let result = try await pipeline.polish("Sounds good, see you then.", releasedAt: Date())
        XCTAssertEqual(result.text, "Sounds good, see you then.")
        XCTAssertNotNil(result.fallbackReason)
    }

    func testVocabularySplitsLinesAndCommas() {
        XCTAssertEqual(DictationPipeline.vocabulary(from: "Hushtype\n  Chiranjeeb , Kubernetes\n\n"),
                       ["Hushtype", "Chiranjeeb", "Kubernetes"])
    }
}

final class APIKeyValidatorTests: XCTestCase {
    func testAnthropicRequestIsAuthenticated() {
        let anthropic = APIKeyValidator.request(for: .anthropic, key: "k")
        XCTAssertEqual(anthropic.url?.absoluteString, "https://api.anthropic.com/v1/models")
        XCTAssertEqual(anthropic.value(forHTTPHeaderField: "x-api-key"), "k")
        XCTAssertNotNil(anthropic.value(forHTTPHeaderField: "anthropic-version"))
    }

    func testStatusClassification() {
        XCTAssertEqual(APIKeyValidator.classify(status: 200), .valid)
        XCTAssertEqual(APIKeyValidator.classify(status: 401), .invalid)
        XCTAssertEqual(APIKeyValidator.classify(status: 403), .invalid)
        XCTAssertEqual(APIKeyValidator.classify(status: 503), .unreachable("HTTP 503"))
    }
}

final class CorrectionLearnerTests: XCTestCase {
    func testFindsRespelledWordInsideSurroundingText() {
        let found = CorrectionLearner.corrections(inserted: " We deploy on cubernetes today.",
                                                  edited: "Notes: We deploy on Kubernetes today. Thanks")
        XCTAssertEqual(found.map(\.to), ["Kubernetes"])
        XCTAssertEqual(found.first?.from, "cubernetes")
        XCTAssertEqual(found.first?.caseOnly, false)
    }

    func testCapitalizedNameAtTheEnd() {
        let found = CorrectionLearner.corrections(inserted: "Thanks jen", edited: "Thanks Jen, see you")
        XCTAssertEqual(found.map(\.to), ["Jen"])
        XCTAssertEqual(found.first?.caseOnly, true)
        XCTAssertEqual(found.first?.atSentenceStart, false)
    }

    func testFirstWordRespelled() {
        let found = CorrectionLearner.corrections(inserted: "Shiranjib will review it.",
                                                  edited: "Hi team. Chiranjeeb will review it.")
        XCTAssertEqual(found.map(\.to), ["Chiranjeeb"])
    }

    func testRewritesAreIgnored() {
        XCTAssertTrue(CorrectionLearner.corrections(inserted: "send the report today",
                                                    edited: "share the deck today").isEmpty)
        XCTAssertTrue(CorrectionLearner.corrections(inserted: "looks good", edited: "looks good").isEmpty)
    }

    func testSingleWordWithNothingToAnchor() {
        let found = CorrectionLearner.corrections(inserted: "hushtipe", edited: "try Hushtype now")
        XCTAssertEqual(found.map(\.to), ["Hushtype"])
    }

    func testDictationStillPresentWhileBeingFixed() {
        let analysis = CorrectionLearner.analyze(inserted: "Ask shiranjib about the cubernetes rollout.",
                                                 edited: "Ask Chiranjeeb about the Kubernetes rollout.")
        XCTAssertTrue(analysis.isPresent)
        XCTAssertEqual(analysis.corrections.map(\.to), ["Chiranjeeb", "Kubernetes"])
    }

    func testSentMessageIsNoLongerPresent() {
        let inserted = "Ask shiranjib about the rollout."
        // A chat app cleared the box after Enter, or the next message is being typed.
        XCTAssertFalse(CorrectionLearner.analyze(inserted: inserted, edited: "").isPresent)
        XCTAssertFalse(CorrectionLearner.analyze(inserted: inserted, edited: "ok thanks").isPresent)
        XCTAssertTrue(CorrectionLearner.analyze(inserted: inserted, edited: "ok thanks").corrections.isEmpty)
    }

    func testSingleRespelledWordIsPresent() {
        let analysis = CorrectionLearner.analyze(inserted: "hushtipe", edited: "Hushtype")
        XCTAssertTrue(analysis.isPresent)
        XCTAssertEqual(analysis.corrections.map(\.to), ["Hushtype"])
    }
}

final class SnippetTests: XCTestCase {
    let snippets = [
        Snippet(trigger: "my calendar link", expansion: "https://cal.com/chiranjeeb/30min"),
        Snippet(trigger: "my address", expansion: "1 Infinite Loop\nCupertino"),
        Snippet(trigger: "my work address", expansion: "2 Market St"),
    ]

    func testWholeMatch() {
        XCTAssertEqual(SnippetExpander.wholeMatch("My calendar link.", in: snippets), "https://cal.com/chiranjeeb/30min")
        XCTAssertEqual(SnippetExpander.wholeMatch("Insert my address", in: snippets), "1 Infinite Loop\nCupertino")
        XCTAssertNil(SnippetExpander.wholeMatch("Send my calendar link", in: snippets))
    }

    func testExpandInsideSentence() {
        XCTAssertEqual(SnippetExpander.expand("Book a slot here: my calendar link.", with: snippets),
                       "Book a slot here: https://cal.com/chiranjeeb/30min.")
        XCTAssertEqual(SnippetExpander.expand("Ship it to my work address, please.", with: snippets),
                       "Ship it to 2 Market St, please.")
        XCTAssertEqual(SnippetExpander.expand("Nothing to see.", with: snippets), "Nothing to see.")
    }

    func testPipelineUsesSnippetWithoutClaude() async throws {
        let pipeline = DictationPipeline(cleaner: TranscriptCleaner(apiKey: ""), vocabulary: [], snippets: snippets)
        let result = try await pipeline.polish("My calendar link", releasedAt: Date())
        XCTAssertEqual(result.text, "https://cal.com/chiranjeeb/30min")
    }
}

final class HotkeyGestureTests: XCTestCase {
    func testHoldToTalk() {
        var gesture = HotkeyGesture()
        XCTAssertEqual(gesture.keyDown(at: 0), .start)
        XCTAssertEqual(gesture.keyDown(at: 0.1), .none)
        XCTAssertEqual(gesture.keyUp(at: 2), .finish)
        XCTAssertFalse(gesture.isActive)
    }

    func testSingleTapIsCancelledAfterWindow() {
        var gesture = HotkeyGesture()
        XCTAssertEqual(gesture.keyDown(at: 0), .start)
        XCTAssertEqual(gesture.keyUp(at: 0.1), .waitForSecondTap(HotkeyGesture.doubleTapWindow))
        XCTAssertEqual(gesture.timeout(at: 0.45), .cancel)
        XCTAssertFalse(gesture.isActive)
    }

    func testDoubleTapLocksUntilNextTap() {
        var gesture = HotkeyGesture()
        _ = gesture.keyDown(at: 0)
        _ = gesture.keyUp(at: 0.1)
        XCTAssertEqual(gesture.keyDown(at: 0.3), .lock)
        XCTAssertEqual(gesture.keyUp(at: 0.4), .none)
        XCTAssertEqual(gesture.timeout(at: 0.5), .none)
        XCTAssertTrue(gesture.isLocked)
        XCTAssertEqual(gesture.otherKey(isEscape: false), .none)
        XCTAssertEqual(gesture.keyDown(at: 9), .finish)
        XCTAssertEqual(gesture.keyUp(at: 9.1), .none)
        XCTAssertFalse(gesture.isActive)
        XCTAssertEqual(gesture.keyDown(at: 12), .start)
    }

    func testEscapeCancelsHandsFree() {
        var gesture = HotkeyGesture()
        _ = gesture.keyDown(at: 0)
        _ = gesture.keyUp(at: 0.1)
        _ = gesture.keyDown(at: 0.2)
        _ = gesture.keyUp(at: 0.3)
        XCTAssertEqual(gesture.otherKey(isEscape: true), .cancel)
        XCTAssertFalse(gesture.isActive)
    }

    func testOtherKeyWhileHoldingCancels() {
        var gesture = HotkeyGesture()
        _ = gesture.keyDown(at: 0)
        XCTAssertEqual(gesture.otherKey(isEscape: false), .cancel)
        XCTAssertEqual(gesture.keyUp(at: 1), .none)
    }

    func testHandsFreeOff() {
        var gesture = HotkeyGesture(handsFreeEnabled: false)
        _ = gesture.keyDown(at: 0)
        XCTAssertEqual(gesture.keyUp(at: 0.1), .cancel)
    }
}

final class SnippetSyncTests: XCTestCase {
    func testMergeKeepsBothSidesAndTakesRemoteEdits() {
        let shared = Snippet(trigger: "my address", expansion: "old")
        var edited = shared
        edited.expansion = "new"
        let localOnly = Snippet(trigger: "my calendar link", expansion: "cal")
        let remoteOnly = Snippet(trigger: "standup template", expansion: "Yesterday:")
        let duplicate = Snippet(trigger: "My Calendar Link", expansion: "other")

        let merged = SnippetSync.merge([shared, localOnly], [edited, remoteOnly, duplicate])

        XCTAssertEqual(merged.map(\.trigger), ["my address", "my calendar link", "standup template"])
        XCTAssertEqual(merged.first?.expansion, "new")
    }
}

final class HushtypeErrorTests: XCTestCase {
    func testHTTPErrorsReadAsSentences() {
        let rejected = HushtypeError.http(service: "Anthropic", status: 401,
                                          body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
        XCTAssertEqual(rejected.localizedDescription, "Anthropic didn't accept your API key. Check it in Settings.")
        let credit = HushtypeError.http(service: "Anthropic", status: 400,
                                        body: #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low."}}"#)
        XCTAssertEqual(credit.localizedDescription, "Anthropic: Your credit balance is too low.")
        XCTAssertEqual(HushtypeError.http(service: "Anthropic", status: 529, body: "").localizedDescription,
                       "Anthropic is having trouble right now (HTTP 529). Try again shortly.")
        XCTAssertEqual(HushtypeError.http(service: "Anthropic", status: 404, body: "<html>").localizedDescription,
                       "Anthropic returned HTTP 404.")
    }
}

final class OnDeviceCleanerTests: XCTestCase {
    func testUnwrapStripsTags() {
        XCTAssertEqual(OnDeviceCleaner.unwrap("  <transcript>\nHello there.\n</transcript> "), "Hello there.")
        XCTAssertEqual(OnDeviceCleaner.unwrap("Plain text."), "Plain text.")
        XCTAssertEqual(OnDeviceCleaner.unwrap("<before_cursor>What time is it?</before_cursor"), "What time is it?")
    }

    func testAnswersAreNotCleanups() {
        XCTAssertTrue(OnDeviceCleaner.isPlausibleCleanup("Let's meet at 6 pm tomorrow.",
                                                         of: "um so let's meet at 5, no wait, 6 pm tomorrow"))
        XCTAssertFalse(OnDeviceCleaner.isPlausibleCleanup(String(repeating: "An answer to the question. ", count: 10),
                                                          of: "what is the capital of France"))
    }

    func testPunctuateAddsCapitalAndClosingMark() {
        XCTAssertEqual(OnDeviceCleaner.punctuate("let's meet at 6 pm tomorrow"), "Let's meet at 6 pm tomorrow.")
        XCTAssertEqual(OnDeviceCleaner.punctuate("what time is it in Tokyo"), "What time is it in Tokyo?")
        XCTAssertEqual(OnDeviceCleaner.punctuate("Done!"), "Done!")
        XCTAssertEqual(OnDeviceCleaner.punctuate("- milk\n- eggs"), "- milk\n- eggs")
        XCTAssertEqual(OnDeviceCleaner.punctuate("Let's meet at 6 pm tomorrow?"), "Let's meet at 6 pm tomorrow.")
        XCTAssertEqual(OnDeviceCleaner.punctuate("So let's meet at 6 pm!", heard: "so let's meet at 6 pm"), "So let's meet at 6 pm.")
        XCTAssertEqual(OnDeviceCleaner.punctuate("Can you send it?"), "Can you send it?")
    }

    func testExistingClaudeUsersKeepClaude() {
        XCTAssertEqual(CleanupEngine.preferred(hasClaudeKey: true), .claude)
    }

    /// Runs the real on-device model where Apple Intelligence is on; skipped elsewhere (CI).
    func testOnDeviceCleanupWhenAvailable() async throws {
        try XCTSkipUnless(OnDeviceCleaner.availability == .available, "Apple Intelligence isn't available here")
        let cleaner = OnDeviceCleaner()
        let samples = [
            "um so let's meet at 5, no wait, 6 pm tomorrow",
            "can you uh can you send me the the report by friday",
            "what time is it in tokyo right now",
        ]
        for sample in samples {
            let output = try await cleaner.clean(sample, vocabulary: ["Hushtype"])
            print("ON-DEVICE \(String(format: "%.2f", output?.total ?? 0))s: \(sample) -> \(output?.text ?? "(nil)")")
            XCTAssertFalse(output?.text.contains("<") ?? false)
        }
        let meeting = try await cleaner.clean(samples[0], vocabulary: [])
        XCTAssertTrue(meeting?.text.contains("6") ?? false)
        XCTAssertTrue(meeting?.text.hasSuffix(".") ?? false)
        XCTAssertFalse(meeting?.text.lowercased().contains("um") ?? true)
    }
}

final class FillerWordsTests: XCTestCase {
    func testRemovesFillersAndTheirCommas() {
        XCTAssertEqual(FillerWords.remove(from: "Um, so I think we should go."), "So I think we should go.")
        XCTAssertEqual(FillerWords.remove(from: "I think, uh, we should go."), "I think, we should go.")
        XCTAssertEqual(FillerWords.remove(from: "We should go, uh."), "We should go.")
        XCTAssertEqual(FillerWords.remove(from: "Hello. Erm, how are you?"), "Hello. How are you?")
    }

    func testLeavesWordsThatOnlyLookLikeFillers() {
        XCTAssertEqual(FillerWords.remove(from: "Grab the umbrella ahead of the ER visit."),
                       "Grab the umbrella ahead of the ER visit.")
        XCTAssertEqual(FillerWords.remove(from: "She said uh-huh."), "She said uh-huh.")
    }

    func testOnlyFillersLeavesNothing() {
        XCTAssertEqual(FillerWords.remove(from: "Um."), "")
    }

    func testPipelineRemovesFillersWithoutPolishing() async throws {
        let pipeline = DictationPipeline(cleaner: nil, vocabulary: [], removeFillers: true)
        let result = try await pipeline.polish("Um, send it tomorrow.", releasedAt: Date())
        XCTAssertEqual(result.text, "Send it tomorrow.")
        let kept = try await DictationPipeline(cleaner: nil, vocabulary: []).polish("Um, send it tomorrow.", releasedAt: Date())
        XCTAssertEqual(kept.text, "Um, send it tomorrow.")
    }
}

final class PastePacingTests: XCTestCase {
    func testRecognizesRemoteAndVMApps() {
        XCTAssertTrue(PastePacing.isRemote(bundleID: "com.microsoft.rdc.macos"))
        XCTAssertTrue(PastePacing.isRemote(bundleID: "com.parallels.desktop.console"))
        XCTAssertTrue(PastePacing.isRemote(bundleID: "com.apple.ScreenSharing"))
        XCTAssertFalse(PastePacing.isRemote(bundleID: "com.apple.Notes"))
        XCTAssertFalse(PastePacing.isRemote(bundleID: nil))
    }
}

final class ContinuationTests: XCTestCase {
    func testFollowOnDictationJoinsThePreviousOne() {
        XCTAssertEqual(DictationContext(textBefore: "I'll send the report").fit("Tomorrow morning."), " tomorrow morning.")
        XCTAssertEqual(DictationContext(textBefore: "That's done.").fit("Next, the budget."), " Next, the budget.")
    }
}

final class SpokenFormattingTests: XCTestCase {
    func testNewLineAndParagraphAtPhraseBoundaries() {
        XCTAssertEqual(SpokenFormatting.apply("Hi Sam, new line, thanks for the update."),
                       "Hi Sam,\nThanks for the update.")
        XCTAssertEqual(SpokenFormatting.apply("Thanks. New paragraph. Best, Chiranjeeb"),
                       "Thanks.\n\nBest, Chiranjeeb")
        XCTAssertEqual(SpokenFormatting.apply("First point. Newline. Second point."), "First point.\nSecond point.")
    }

    func testLeavesEverydaySpeechAlone() {
        XCTAssertEqual(SpokenFormatting.apply("We launched a new line of products."),
                       "We launched a new line of products.")
        XCTAssertEqual(SpokenFormatting.apply("I need a new line."), "I need a new line.")
        XCTAssertEqual(SpokenFormatting.apply("The stock hit a close quote today."), "The stock hit a close quote today.")
    }

    func testQuotesComeInPairs() {
        XCTAssertEqual(SpokenFormatting.apply("He said, open quote, hello there, close quote."),
                       "He said, \"hello there\".")
        XCTAssertEqual(SpokenFormatting.apply("She said open quote yes unquote and left"), "She said \"yes\" and left")
    }

    func testPipelineFormatsWithoutPolishing() async throws {
        let pipeline = DictationPipeline(cleaner: nil, vocabulary: [])
        let result = try await pipeline.polish("Hi Sam, new line, see you soon.", releasedAt: Date())
        XCTAssertEqual(result.text, "Hi Sam,\nSee you soon.")
    }
}

final class DictationResultTests: XCTestCase {
    func testOldHistoryStillDecodes() throws {
        let json = #"[{"id":"7F1E2C3A-1111-2222-3333-444455556666","raw":"hi","cleaned":"Hi.","date":0,"timings":{"transcribe":0.1,"total":0.2},"kind":"dictation"}]"#
        let items = try JSONDecoder().decode([DictationResult].self, from: Data(json.utf8))
        XCTAssertEqual(items.first?.text, "Hi.")
        XCTAssertNil(items.first?.audioFile)
    }

    func testTranscribingAgainKeepsEarlierVersions() {
        var item = DictationResult(raw: "one", cleaned: "One.", timings: DictationTimings(transcribe: 0, total: 0))
        for index in 2...8 {
            item = item.replacingText(raw: "v\(index)", cleaned: "V\(index).", engineName: "Apple", language: "en")
        }
        XCTAssertEqual(item.text, "V8.")
        XCTAssertEqual(item.earlierTexts, ["V7.", "V6.", "V5.", "V4.", "V3."])
        XCTAssertEqual(item.engineName, "Apple")
    }
}
