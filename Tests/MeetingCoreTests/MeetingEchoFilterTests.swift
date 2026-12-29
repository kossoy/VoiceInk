import XCTest
@testable import MeetingCore

final class MeetingEchoFilterTests: XCTestCase {
    private func seg(
        _ source: MeetingAudioSource, _ start: TimeInterval, _ end: TimeInterval, _ text: String
    ) throws -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            source: source,
            range: try MeetingTimeRange(start: start, end: end),
            text: text,
            isFinal: true
        )
    }

    func testFiltersAcousticEchoWithProxyRoutingLag() throws {
        let system = try seg(.system, 10.0, 16.0, "Let's ship the release build after QA signs off.")
        let echo = try seg(.microphone, 10.25, 16.30, "Let's ship the release build after QA signs off.")
        let visible = MeetingEchoFilter.visibleSegments(from: [system, echo])
        XCTAssertEqual(visible, [system])
    }

    func testFiltersFuzzyAsrTypoAndRussianEcho() throws {
        let system = try seg(.system, 20.0, 26.0, "Давайте проверим конфигурацию Syncthing на сервере завтра.")
        let echo = try seg(.microphone, 20.3, 26.2, "Давайте проверим конфигурация SyncTing на сервере")
        XCTAssertTrue(MeetingEchoFilter.isEcho(echo, against: [system, echo]))
    }

    func testPreservesRealDoubleTalk() throws {
        let system = try seg(.system, 30.0, 38.0, "We should review the quarterly budget numbers before Friday.")
        let me = try seg(.microphone, 32.0, 36.0, "Hold on, I think we already sent that report yesterday.")
        let visible = MeetingEchoFilter.visibleSegments(from: [system, me])
        XCTAssertEqual(visible, [system, me])
    }

    func testPreservesSameWordsSpokenLaterOutsideWindow() throws {
        let system = try seg(.system, 10.0, 14.0, "Deploy the staging branch first.")
        let meLater = try seg(.microphone, 25.0, 29.0, "Deploy the staging branch first.")
        let visible = MeetingEchoFilter.visibleSegments(from: [system, meLater])
        XCTAssertEqual(visible, [system, meLater])
    }

    func testPreservesShortOneWordBackchannels() throws {
        let system = try seg(.system, 40.0, 45.0, "Yeah, okay, да, we can do that right now.")
        let yeah = try seg(.microphone, 41.0, 42.0, "Yeah.")
        let da = try seg(.microphone, 43.0, 43.5, "Да")
        let visible = MeetingEchoFilter.visibleSegments(from: [system, yeah, da])
        XCTAssertEqual(visible, [system, yeah, da])
    }

    func testTwoWordContiguousEchoFilteredButDistantWordsPreserved() throws {
        let system = try seg(
            .system, 50.0, 60.0,
            "First we check the database schema, then after lunch we run the migration scripts in production."
        )
        let contiguousEcho = try seg(.microphone, 51.0, 53.0, "database schema")
        let distantCoincidence = try seg(.microphone, 54.0, 56.0, "First production")
        let visible = MeetingEchoFilter.visibleSegments(from: [system, contiguousEcho, distantCoincidence])
        XCTAssertEqual(visible, [system, distantCoincidence])
    }

    func testExportsExcludeEchoWhileSessionKeepsRawSegments() throws {
        var session = MeetingSession(title: "Sync")
        let system = try seg(.system, 1.0, 5.0, "Please check the deployment logs today.")
        let echo = try seg(.microphone, 1.2, 5.3, "Please check the deployment logs today.")
        let realMe = try seg(.microphone, 6.0, 9.0, "Sure, I will look right after this call.")
        try session.upsert(system)
        try session.upsert(echo)
        try session.upsert(realMe)
        try session.finish(at: 10.0)

        // Raw ASR segments remain intact in the session checkpoint.
        XCTAssertEqual(session.finalSegments.count, 3)

        let plain = MeetingTranscriptExport.text(session)
        XCTAssertTrue(plain.contains("Others: Please check the deployment logs today."))
        XCTAssertFalse(plain.contains("Me: Please check the deployment logs today."))
        XCTAssertTrue(plain.contains("Me: Sure, I will look right after this call."))

        let md = MeetingTranscriptExport.markdown(session)
        XCTAssertFalse(md.contains("**[00:00:01.200] Me**"))
        XCTAssertTrue(md.contains("**[00:00:06.000] Me**"))

        let jsonData = try MeetingTranscriptExport.json(session)
        let decoded = try JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]]
        XCTAssertEqual(decoded?.count, 2)
    }

    // MARK: - Cleaned microphone

    private func cleaned(_ start: TimeInterval, _ end: TimeInterval, _ text: String) throws -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(
            source: .microphone, range: try MeetingTimeRange(start: start, end: end), text: text, isFinal: true,
            echoCancelled: true)
    }

    /// The same words are normal in a conversation; only the raw microphone made them suspicious.
    func testCleanedMicrophoneKeepsRepliesThatRepeatTheCall() throws {
        let system = try seg(.system, 10, 16, "Sounds right. The parrot sings well on a rainy Tuesday. Lovely work.")
        let replies = [
            try cleaned(11, 12, "Sounds right."), try cleaned(12, 14, "Lovely, my parrot naps on Tuesday."),
            try cleaned(14, 15, "Tuesday"),
        ]
        XCTAssertEqual(MeetingEchoFilter.visibleSegments(from: [system] + replies), [system] + replies)
    }

    func testCleanedMicrophoneStillHidesAVerbatimLeftover() throws {
        let system = try seg(.system, 10, 16, "We should review the budget numbers before Friday.")
        let leak = try cleaned(11, 14, "review the budget numbers before Friday")
        XCTAssertEqual(MeetingEchoFilter.visibleSegments(from: [system, leak]), [system])
    }

    func testRawLineWithoutLocalSpeechIsHiddenWhateverItsWords() throws {
        let system = try seg(.system, 10, 16, "The violet kettle is boiling.")
        let misheard = try seg(.microphone, 10, 22, "Five little metal boats.")
        let own = try seg(.microphone, 22, 34, "My umbrella is in the garage.")
        let speech = [try MeetingTimeRange(start: 10, end: 10.74), try MeetingTimeRange(start: 25, end: 27)]
        let all = [system, misheard, own]
        XCTAssertEqual(MeetingEchoFilter.visibleSegments(from: all), all)
        XCTAssertEqual(MeetingEchoFilter.visibleSegments(from: all, localSpeech: speech), [system, own])
    }
}
