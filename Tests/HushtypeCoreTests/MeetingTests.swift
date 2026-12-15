import XCTest
@testable import HushtypeCore

final class SpeechRegionTests: XCTestCase {
    private let rate = 16_000

    private func tone(_ seconds: Double, amplitude: Float = 0.2) -> [Float] {
        (0..<Int(seconds * Double(rate))).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(rate)) }
    }

    private func silence(_ seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * Double(rate)))
    }

    func testSplitsAtPauses() {
        var finder = SpeechRegionFinder()
        let audio = silence(1) + tone(2) + silence(1.5) + tone(1.5) + silence(1.5)
        let regions = finder.consume(audio) + finder.flush()
        XCTAssertEqual(regions.count, 2)
        // The first stretch starts a little before the speech and ends a little after it.
        let first = regions[0]
        XCTAssertEqual(Double(first.lowerBound) / Double(rate), 0.75, accuracy: 0.05)
        XCTAssertEqual(Double(first.upperBound) / Double(rate), 3.3, accuracy: 0.05)
        XCTAssertEqual(Double(regions[1].lowerBound) / Double(rate), 4.25, accuracy: 0.05)
    }

    func testShortPausesStayInOneStretch() {
        // Words with brief gaps between them belong together until the stretch has some length.
        var finder = SpeechRegionFinder()
        let audio = tone(0.8) + silence(0.6) + tone(0.8) + silence(0.6) + tone(0.8) + silence(1.5)
        let regions = finder.consume(audio) + finder.flush()
        XCTAssertEqual(regions.count, 1)
    }

    func testLongSpeechIsCutAtTheQuietestPoint() {
        var finder = SpeechRegionFinder()
        // 18 s of talk, a soft dip (not quite a pause), then more talk.
        let audio = tone(18) + tone(0.15, amplitude: 0.03) + tone(10)
        let regions = finder.consume(audio) + finder.flush()
        XCTAssertGreaterThanOrEqual(regions.count, 2)
        XCTAssertEqual(Double(regions[0].upperBound) / Double(rate), 18.0, accuracy: 0.1)
    }

    func testSameResultInSmallPieces() {
        let audio = silence(0.5) + tone(2) + silence(1) + tone(1) + silence(0.2)
        var whole = SpeechRegionFinder()
        let expected = whole.consume(audio) + whole.flush()
        var pieces = SpeechRegionFinder()
        var regions: [Range<Int>] = []
        var index = 0
        while index < audio.count {
            let end = min(audio.count, index + 1_234)
            regions += pieces.consume(Array(audio[index..<end]))
            index = end
        }
        regions += pieces.flush()
        XCTAssertEqual(regions, expected)
    }

    func testIgnoresClicks() {
        var finder = SpeechRegionFinder()
        let regions = finder.consume(silence(1) + tone(0.1) + silence(2)) + finder.flush()
        XCTAssertTrue(regions.isEmpty)
    }

    func testLongSpeechIsCut() {
        var finder = SpeechRegionFinder()
        let regions = finder.consume(tone(60)) + finder.flush()
        XCTAssertGreaterThanOrEqual(regions.count, 3)
        for region in regions {
            XCTAssertLessThanOrEqual(Double(region.count) / Double(rate), SpeechRegionFinder.hardMaxSeconds + 0.6)
        }
        // Nothing is lost between stretches.
        for (a, b) in zip(regions, regions.dropFirst()) {
            XCTAssertLessThanOrEqual(b.lowerBound, a.upperBound)
        }
    }

    func testCutterReturnsTheAudio() {
        var cutter = SpeechRegionCutter()
        let speech = tone(1.5)
        var regions: [SpeechRegionCutter.Region] = []
        for piece in [silence(3), speech, silence(3)] { regions += cutter.push(piece) }
        regions += cutter.flush()
        XCTAssertEqual(regions.count, 1)
        let region = regions[0]
        XCTAssertEqual(region.startSeconds, 2.75, accuracy: 0.05)
        // The region's samples are the stream's samples at that position.
        let offset = Int(3 * Double(rate)) - region.start
        XCTAssertEqual(region.samples[offset + 100], speech[100], accuracy: 1e-6)
    }
}

final class SpeechLevelGateTests: XCTestCase {
    func testQuietVoicesAreLeftOut() {
        var gate = SpeechLevelGate()
        for level: Float in [-20, -18, -22, -19] { XCTAssertTrue(gate.admit(level: level)) }
        XCTAssertFalse(gate.admit(level: -45), "someone across the room")
        XCTAssertTrue(gate.admit(level: -30), "a softer sentence from the same person")
    }

    func testLevelIgnoresPauses() {
        let loud = (0..<8_000).map { 0.1 * sin(Float($0) * 0.1) }
        let withPause = loud + [Float](repeating: 0, count: 8_000)
        XCTAssertEqual(SpeechLevelGate.level(withPause), SpeechLevelGate.level(loud), accuracy: 1)
        XCTAssertEqual(SpeechLevelGate.level(loud), -23, accuracy: 1)
    }

    func testFinalConfigMakesLongerStretches() {
        let tone = (0..<(16_000 * 3)).map { 0.2 * sin(Float($0) * 0.086) }
        let gap = [Float](repeating: 0, count: 16_000)
        let audio = tone + gap + tone + gap + tone + gap + gap + gap
        var live = SpeechRegionFinder()
        var final = SpeechRegionFinder(config: .final)
        XCTAssertEqual((live.consume(audio) + live.flush()).count, 3)
        XCTAssertEqual((final.consume(audio) + final.flush()).count, 1)
    }
}

final class MeetingTranscriptTests: XCTestCase {
    func testEchoFromSpeakersIsDropped() {
        let them = MeetingSegment(speaker: .them, start: 10, end: 14, text: "Can everyone see my screen now?")
        let echo = MeetingSegment(speaker: .me, start: 10.2, end: 14.1, text: "everyone see my screen now")
        let reply = MeetingSegment(speaker: .me, start: 15, end: 16, text: "Yes, I can see it.")
        let merged = MeetingTranscript.merged([echo, reply, them])
        XCTAssertEqual(merged.map(\.text), [them.text, reply.text])
    }

    func testSameRoomCopyOnTheCallIsDropped() {
        // The other person sits beside you: their mic hears you, and the call plays it back later.
        let mine = MeetingSegment(speaker: .me, start: 22.0, end: 27, text: "So now this should be recorded properly and it should be transcribed, right?", level: 0)
        let copy = MeetingSegment(speaker: .them, start: 22.4, end: 27.3, text: "So now uh this should be recorded probably and it should be transcribed.", level: -12)
        XCTAssertEqual(MeetingTranscript.merged([mine, copy]).map(\.speaker), [.me])
    }

    func testLongStretchesAreCheckedSentenceBySentence() {
        // A long stretch on your mic holds your words and a sentence that leaked from the call.
        var mine = MeetingTranscript.sentences("He has now started. Can you hear me? This is because of my mic.",
                                               start: 3, end: 15, speaker: .me)
        XCTAssertEqual(mine.count, 3)
        XCTAssertEqual(mine[0].start, 3)
        XCTAssertEqual(mine[2].end, 15, accuracy: 0.001)
        for index in mine.indices { mine[index].level = index == 2 ? -14 : 0 }
        let call = MeetingSegment(speaker: .them, start: 10, end: 14, text: "This is because of my mic.", level: 0)
        let merged = MeetingTranscript.merged(mine + [call])
        XCTAssertEqual(merged.filter { $0.speaker == .me }.map(\.text), ["He has now started.", "Can you hear me?"])
        XCTAssertTrue(merged.contains(call))
    }

    func testSentencesTakeTheirTimesFromTokens() {
        let tokens: [(text: String, start: Double, end: Double)] = [
            (" Hello", 0.2, 0.6), (" there.", 0.6, 1.0), (" Can", 2.0, 2.2), (" you", 2.2, 2.4), (" hear?", 2.4, 2.9),
        ]
        let lines = MeetingTranscript.sentences("Hello there. Can you hear?", start: 10, end: 13, speaker: .them, tokens: tokens)
        XCTAssertEqual(lines.map(\.start), [10.2, 12.0])
        XCTAssertEqual(lines.map(\.end), [11.0, 12.9])
    }

    func testDecimalsDontSplitSentences() {
        XCTAssertEqual(MeetingTranscript.sentences("Latency is 2.5 seconds now.", start: 0, end: 2, speaker: .me).count, 1)
    }

    func testNeighboursVoiceOnMyMicGoesToThem() {
        // The other person beside you: your mic hears them first, but the call's copy stays.
        let air = MeetingSegment(speaker: .me, start: 8.0, end: 10, text: "If I keep it here then it's better.")
        let call = MeetingSegment(speaker: .them, start: 8.3, end: 10.2, text: "If I keep it here then it's better.")
        XCTAssertEqual(MeetingTranscript.merged([air, call]).map(\.speaker), [.them])
    }

    func testFarQuieterSentenceIsLeftOut() {
        // A short word from someone across the room, much quieter than the call's usual voice.
        let lines = [MeetingSegment(speaker: .them, start: 8, end: 10, text: "Can you also hear me?", level: 3),
                     MeetingSegment(speaker: .them, start: 10.5, end: 11, text: "Yep.", level: -16),
                     MeetingSegment(speaker: .me, start: 12, end: 13, text: "That's fine.", level: -3),
                     MeetingSegment(speaker: .me, start: 14, end: 15, text: "No level yet.")]
        XCTAssertEqual(MeetingTranscript.merged(lines).map(\.text), ["Can you also hear me?", "That's fine.", "No level yet."])
    }

    func testPunctuationOnlyLinesAreDropped() {
        let lines = [MeetingSegment(speaker: .me, start: 0, end: 1, text: " ."),
                     MeetingSegment(speaker: .them, start: 2, end: 3, text: "?"),
                     MeetingSegment(speaker: .me, start: 4, end: 5, text: "OK.")]
        XCTAssertEqual(MeetingTranscript.merged(lines).map(\.text), ["OK."])
    }

    func testRealOverlapIsKept() {
        let them = MeetingSegment(speaker: .them, start: 0, end: 4, text: "So the launch is on Friday")
        let me = MeetingSegment(speaker: .me, start: 3, end: 5, text: "Wait, I thought it was Monday")
        XCTAssertEqual(MeetingTranscript.merged([them, me]).count, 2)
    }

    func testTurnsJoinCloseLines() {
        let segments = [
            MeetingSegment(speaker: .me, start: 0, end: 2, text: "Hello"),
            MeetingSegment(speaker: .me, start: 2.5, end: 4, text: "everyone."),
            MeetingSegment(speaker: .them, start: 5, end: 6, text: "Hi!"),
            MeetingSegment(speaker: .them, start: 20, end: 21, text: "Later point."),
        ]
        let turns = MeetingTranscript.turns(segments)
        XCTAssertEqual(turns.map(\.text), ["Hello everyone.", "Hi!", "Later point."])
    }

    func testTimestampAndExport() {
        XCTAssertEqual(MeetingTranscript.timestamp(65), "1:05")
        XCTAssertEqual(MeetingTranscript.timestamp(3_725), "1:02:05")
        let meeting = Meeting(title: "Design sync", duration: 125, status: .ready,
                              segments: [MeetingSegment(speaker: .them, start: 61, end: 63, text: "Ship it.")],
                              engineName: "Parakeet")
        XCTAssertEqual(MeetingTranscript.plainText(meeting), "[1:01] Them: Ship it.")
        let markdown = MeetingTranscript.markdown(meeting)
        XCTAssertTrue(markdown.hasPrefix("# Design sync"))
        XCTAssertTrue(markdown.contains("**Them** · 1:01"))
        XCTAssertTrue(MeetingTranscript.assistantPrompt(meeting).contains("<transcript>\n[1:01] Them: Ship it.\n</transcript>"))
    }

    func testMeetingRoundTrips() throws {
        let meeting = Meeting(title: "Standup", segments: [MeetingSegment(speaker: .me, start: 1, end: 2, text: "Done")],
                              micFile: "me.caf", systemFile: "them.caf")
        let decoded = try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(meeting))
        XCTAssertEqual(decoded, meeting)
        XCTAssertEqual(decoded.wordCount, 1)
    }
}
