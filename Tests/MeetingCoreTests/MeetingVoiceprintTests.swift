import XCTest

@testable import MeetingCore

final class MeetingVoiceprintTests: XCTestCase {
    private func range(_ start: Double, _ end: Double) throws -> MeetingTimeRange {
        try MeetingTimeRange(start: start, end: end)
    }

    private func cue(_ person: String, _ start: Double, _ end: Double) throws -> MeetingSpeakerCue {
        MeetingSpeakerCue(participantID: "teams:\(person.lowercased())", displayName: person, range: try range(start, end))
    }

    /// People share most of the voice space over a call codec, as real embeddings do.
    private let voices: [String: [Float]] = [
        "Alex": [1, 0.1, 0, 0, 0.5], "Sam": [0, 1, 0.1, 0, 0.5], "Kim": [0.1, 0, 1, 0, 0.5], "Pat": [0, 0, 0, 1, -0.2],
    ]

    /// Windows of a chunk where `who(t)` speaks at time t.
    private func chunk(_ start: Double, _ end: Double, _ who: (Double) -> String) throws -> [MeetingVoiceWindow] {
        try MeetingVoiceprints.windows(duration: end - start).enumerated().map { index, window in
            let middle = start + (window.lowerBound + window.upperBound) / 2
            var voice = voices[who(middle)]!
            voice[index % 5] += 0.15  // no two windows are identical
            return MeetingVoiceWindow(
                range: try range(start + window.lowerBound, start + window.upperBound), embedding: voice)
        }
    }

    private func segment(_ start: Double, _ end: Double, _ text: String) throws -> MeetingTranscriptSegment {
        MeetingTranscriptSegment(source: .system, range: try range(start, end), text: text, isFinal: true)
    }

    func testWindowsCoverAChunk() {
        XCTAssertEqual(MeetingVoiceprints.windows(duration: 0.5), [0..<0.5])
        let windows = MeetingVoiceprints.windows(duration: 3)
        XCTAssertEqual(windows.first, 0..<1.2)
        XCTAssertEqual(windows.last!.upperBound, 3)
        XCTAssertTrue(MeetingVoiceprints.windows(duration: 0).isEmpty)
    }

    /// The reported failure: the host's cue lingers over everybody, and one name covered the meeting.
    func testALingeringCueDoesNotTakeOverOtherPeoplesLines() throws {
        let cues = [
            try cue("Alex", 0, 60), try cue("Sam", 20.5, 25), try cue("Kim", 40.5, 45),
            try cue("Sam", 70, 76), try cue("Kim", 80, 86),
        ]
        let lines = [
            try segment(0, 10, "Who wants to feed the penguins first?"),
            try segment(20, 25, "My bucket is already full."),
            try segment(30, 35, "Great, then open the gate."),
            try segment(40, 45, "I still have to find my boots."),
            try segment(70, 76, "The smallest one is hiding again."),
            try segment(80, 86, "I can see it behind the rock."),
        ]
        let speakers = ["Alex", "Sam", "Alex", "Kim", "Sam", "Kim"]
        let chunks = try zip(lines, speakers).map { line, name in
            try chunk(line.range.start, line.range.end) { _ in name }
        }
        let result = try XCTUnwrap(MeetingVoiceprints.attribute(chunks, cues: cues))
        XCTAssertEqual(result.names, ["teams:alex": "Alex", "teams:sam": "Sam", "teams:kim": "Kim"])

        var session = MeetingSession(title: "T")
        try lines.forEach { try session.upsert($0) }
        try cues.forEach { try session.recordSpeakerCue($0) }
        let matched = MeetingDiarization(
            engine: "test", audioSeconds: 60, processingSeconds: 1, turns: result.turns, clusterNames: result.names)
        XCTAssertEqual(lines.map { MeetingSpeakerLabeler(session: session, diarization: matched).label(for: $0) }, speakers)

        // Blind clustering that merged the voices named every line after the host.
        let merged = MeetingDiarization(
            engine: "test", audioSeconds: 60, processingSeconds: 1,
            turns: lines.map { MeetingSpeakerTurn(clusterID: "S1", range: $0.range) })
        XCTAssertEqual(MeetingSpeakerLabeler(session: session, diarization: merged).label(for: lines[3]), "Alex")

        // The user's names still win.
        session.nameSpeakerCluster("teams:kim", as: "Kimberly")
        try session.nameSegment(lines[1].id, as: "Guest")
        let labeler = MeetingSpeakerLabeler(session: session, diarization: matched)
        XCTAssertEqual(labeler.label(for: lines[3]), "Kimberly")
        XCTAssertEqual(labeler.label(for: lines[1]), "Guest")
    }

    func testALineWithTwoVoicesIsCutBetweenSentences() throws {
        let cues = [try cue("Alex", 0, 10), try cue("Sam", 20, 28), try cue("Alex", 40, 52), try cue("Sam", 46, 52)]
        let chunks = [
            try chunk(0, 10) { _ in "Alex" }, try chunk(20, 28) { _ in "Sam" },
            try chunk(40, 52) { $0 < 45.8 ? "Alex" : "Sam" },
        ]
        let result = try XCTUnwrap(MeetingVoiceprints.attribute(chunks, cues: cues))
        let line = try segment(40, 52, "Could you water the plants on Sunday, please? Sure, I will bring the big can.")
        var session = MeetingSession(title: "T")
        try session.upsert(line)
        try session.finish(at: 60)
        let diarization = MeetingDiarization(
            engine: "test", audioSeconds: 30, processingSeconds: 1, turns: result.turns, clusterNames: result.names)
        let text = MeetingTranscriptExport.text(session, diarization: diarization)
        XCTAssertTrue(text.contains("Alex: Could you water the plants on Sunday, please?"), text)
        XCTAssertTrue(text.contains("Sam: Sure, I will bring the big can."), text)
    }

    func testAPersonWithoutASampleIsNamedByElimination() throws {
        // Pat only ever talks while Alex's cue is up, so there is no clean sample of Pat.
        let cues = [try cue("Alex", 0, 50), try cue("Sam", 60, 66), try cue("Pat", 40, 45)]
        let chunks = [
            try chunk(0, 10) { _ in "Alex" }, try chunk(40, 45) { _ in "Pat" }, try chunk(60, 66) { _ in "Sam" },
        ]
        let result = try XCTUnwrap(MeetingVoiceprints.attribute(chunks, cues: cues))
        XCTAssertEqual(Set(result.turns.filter { $0.range.start >= 40 && $0.range.end <= 45 }.map(\.clusterID)), ["teams:pat"])
    }

    func testTooFewSamplesLeaveTheWorkToBlindClustering() throws {
        XCTAssertNil(MeetingVoiceprints.attribute([try chunk(0, 10) { _ in "Alex" }], cues: []))
        XCTAssertNil(MeetingVoiceprints.attribute(
            [try chunk(0, 10) { _ in "Alex" }], cues: [try cue("Alex", 0, 10), try cue("Sam", 30, 40)]))
    }

    func testShortLinesTakeTheNearestBlindCluster() throws {
        let turns = [
            MeetingSpeakerTurn(clusterID: "S1", range: try range(0, 5)),
            MeetingSpeakerTurn(clusterID: "S2", range: try range(10, 15)),
        ]
        let chunks = [
            try chunk(0, 5) { _ in "Alex" }, try chunk(10, 15) { _ in "Sam" },
            try chunk(20, 21) { _ in "Sam" }, try chunk(30, 31) { _ in "Pat" },
        ]
        let filled = MeetingVoiceprints.fillingGaps(in: turns, from: chunks)
        XCTAssertEqual(filled.count, 3)  // Pat resembles nobody and stays unlabelled
        XCTAssertEqual(filled.last?.clusterID, "S2")
        XCTAssertEqual(filled.last?.range, try range(20, 21))
    }

    func testSentencesEndAtPunctuationAndInterruptions() {
        XCTAssertEqual(
            MeetingLineSplitter.sentences("Yes. Recipe 2.5 needs salt, so maybe- Fine! Где ложка?"),
            ["Yes.", "Recipe 2.5 needs salt, so maybe-", "Fine!", "Где ложка?"])
    }

    func testOlderDiarizationFilesStillLoad() throws {
        let old = #"{"schemaVersion":1,"engine":"e","createdAt":0,"audioSeconds":1,"processingSeconds":1,"turns":[]}"#
        let decoded = try JSONDecoder().decode(MeetingDiarization.self, from: Data(old.utf8))
        XCTAssertNil(decoded.clusterNames)
        XCTAssertNil(decoded.localSpeech)
        XCTAssertNoThrow(try decoded.validate())
    }
}
