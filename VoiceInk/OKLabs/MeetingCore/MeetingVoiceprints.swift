import Foundation

/// A short stretch of system audio with the voice embedding computed for it.
public struct MeetingVoiceWindow: Equatable, Sendable {
    public let range: MeetingTimeRange
    public let embedding: [Float]

    public init(range: MeetingTimeRange, embedding: [Float]) {
        self.range = range
        self.embedding = embedding
    }
}

/// Who speaks when, from what each participant's voice sounds like.
///
/// Blind clustering merges similar voices over call codecs: five people became two clusters, and
/// the majority vote then put one name on nearly every line. Teams' speaking cues already say who
/// takes part, but not exactly when: they start late, linger after the last word, and overlap.
/// So the cues only provide samples. Stretches where Teams marks a single person give that
/// person's voiceprint, and every window is then matched against the voiceprints.
///
/// Embeddings are used in memory only and never stored.
public enum MeetingVoiceprints {
    public static let windowSeconds: TimeInterval = 1.2
    public static let hopSeconds: TimeInterval = 0.4

    /// Teams shows a speaker up to about this long after they start.
    static let cueDelay: TimeInterval = 0.75
    /// Windows with a single active cue that a participant needs to get a voiceprint.
    static let minimumSamples = 3
    /// Similarity taken off a participant Teams does not mark as speaking at that moment.
    static let inactivePenalty: Float = 0.12
    /// Similarity added right after a participant's cue starts; a lingering cue gets nothing.
    static let onsetBonus: Float = 0.08
    static let onsetSeconds: TimeInterval = 2
    /// Cost of changing the speaker between neighbouring windows.
    static let switchPenalty: Float = 0.15
    /// Below this similarity a voice is nobody we have a sample of.
    static let unknownSimilarity: Float = 0.15
    /// A short line without cues must resemble a known voice at least this much.
    static let gapSimilarity: Float = 0.3

    public struct Result: Equatable, Sendable {
        public let turns: [MeetingSpeakerTurn]
        /// Cluster ID (the cue's participant ID) -> display name.
        public let names: [String: String]
    }

    /// Windows covering one chunk, in seconds from its start.
    public static func windows(duration: TimeInterval) -> [Range<TimeInterval>] {
        guard duration > 0 else { return [] }
        var result: [Range<TimeInterval>] = []
        var start: TimeInterval = 0
        repeat {
            result.append(start..<min(duration, start + windowSeconds))
            start += hopSeconds
        } while start < duration - hopSeconds
        return result
    }

    /// - Parameter chunks: per system-audio chunk, its windows in time order.
    /// - Returns: nil when the cues give samples of fewer than two voices; use blind clustering then.
    public static func attribute(_ chunks: [[MeetingVoiceWindow]], cues: [MeetingSpeakerCue]) -> Result? {
        let windows = chunks.flatMap { $0 }.map { (center: center($0), voice: normalized($0.embedding)) }
        let active = windows.map { window in
            Set(cues.filter {
                window.center >= $0.range.start - cueDelay && window.center <= $0.range.end
            }.map(\.participantID))
        }
        var prints: [String: [Float]] = [:]
        for id in Set(cues.map(\.participantID)) {
            let own = windows.indices.filter { active[$0] == [id] }
            if own.count >= minimumSamples { prints[id] = mean(own.map { windows[$0].voice }) }
        }
        guard prints.count >= 2 else { return nil }
        let ids = prints.keys.sorted()

        // The samples are impure (a cue can outlast its speaker by many seconds). Hand every window
        // to the best match among the people marked at that moment, and average again.
        for _ in 0..<8 {
            var members: [String: [[Float]]] = [:]
            for (i, window) in windows.enumerated() where active[i].isSubset(of: ids) {
                // Someone without a voiceprint may be the one talking; that must not blur the others.
                let candidates = ids.filter(active[i].contains)
                if let best = candidates.max(by: { dot(prints[$0]!, window.voice) < dot(prints[$1]!, window.voice) }) {
                    members[best, default: []].append(window.voice)
                }
            }
            for (id, voices) in members where voices.count >= 2 { prints[id] = mean(voices) }
        }

        var turns: [MeetingSpeakerTurn] = []
        for chunk in chunks where !chunk.isEmpty {
            let path = bestPath(chunk, ids: ids, prints: prints, cues: cues)
            turns += Self.turns(chunk, path.map { $0 < ids.count ? ids[$0] : nil }, cues: cues, known: Set(ids))
        }
        var names: [String: String] = [:]
        for cue in cues { names[cue.participantID] = cue.displayName }
        let used = Set(turns.map(\.clusterID))
        return Result(turns: turns, names: names.filter { used.contains($0.key) })
    }

    /// Blind clustering skips turns shorter than a second, so "Hello." had no voice at all. Gives
    /// chunks without any turn to the cluster they sound most like.
    public static func fillingGaps(in turns: [MeetingSpeakerTurn], from chunks: [[MeetingVoiceWindow]]) -> [MeetingSpeakerTurn] {
        var members: [String: [[Float]]] = [:]
        for window in chunks.flatMap({ $0 }) {
            let time = center(window)
            let ids = Set(turns.filter { $0.range.start <= time && $0.range.end >= time }.map(\.clusterID))
            if ids.count == 1 { members[ids.first!, default: []].append(normalized(window.embedding)) }
        }
        let prints = members.mapValues(mean)
        var result = turns
        for chunk in chunks {
            guard let first = chunk.first, let last = chunk.last,
                let range = try? MeetingTimeRange(start: first.range.start, end: last.range.end),
                !turns.contains(where: { MeetingDiarization.overlap($0.range, range) > 0 })
            else { continue }
            let voice = mean(chunk.map { normalized($0.embedding) })
            var best: (id: String, similarity: Float)?
            for (id, print) in prints.sorted(by: { $0.key < $1.key }) {
                let similarity = dot(print, voice)
                if similarity > best?.similarity ?? gapSimilarity { best = (id, similarity) }
            }
            if let best { result.append(MeetingSpeakerTurn(clusterID: best.id, range: range)) }
        }
        return result
    }

    /// Viterbi over one chunk; state `ids.count` is a voice without a voiceprint.
    private static func bestPath(
        _ chunk: [MeetingVoiceWindow], ids: [String], prints: [String: [Float]], cues: [MeetingSpeakerCue]
    ) -> [Int] {
        let states = ids.count + 1
        var total = [Float](repeating: 0, count: states)
        var back: [[Int]] = []
        for (step, window) in chunk.enumerated() {
            let time = center(window), voice = normalized(window.embedding)
            let current = cues.filter { time >= $0.range.start - cueDelay && time <= $0.range.end }
            var score = ids.map { id -> Float in
                let own = current.filter { $0.participantID == id }
                var value = dot(prints[id]!, voice)
                if own.isEmpty, !current.isEmpty { value -= inactivePenalty }
                if own.contains(where: { time <= $0.range.start + onsetSeconds }) { value += onsetBonus }
                return value
            }
            score.append(unknownSimilarity)
            if step == 0 { total = score; continue }
            let best = total.indices.max { total[$0] < total[$1] }!
            var from = [Int](repeating: 0, count: states)
            var next = total
            for state in 0..<states {
                from[state] = total[state] >= total[best] - switchPenalty ? state : best
                next[state] = max(total[state], total[best] - switchPenalty) + score[state]
            }
            back.append(from)
            total = next
        }
        var path = [total.indices.max { total[$0] < total[$1] }!]
        for from in back.reversed() { path.append(from[path.last!]) }
        return path.reversed()
    }

    private static func turns(
        _ chunk: [MeetingVoiceWindow], _ speakers: [String?], cues: [MeetingSpeakerCue], known: Set<String>
    ) -> [MeetingSpeakerTurn] {
        var result: [MeetingSpeakerTurn] = []
        var first = 0
        for i in 1...chunk.count {
            // Silent windows are left out, so a pause also ends a turn.
            let continues = i < chunk.count && speakers[i] == speakers[i - 1]
                && chunk[i].range.start <= chunk[i - 1].range.end
            if continues { continue }
            var start = chunk[first].range.start, end = chunk[i - 1].range.end
            // Windows overlap; the voice changes halfway between their centers.
            if first > 0, chunk[first].range.start <= chunk[first - 1].range.end {
                start = max(start, (center(chunk[first - 1]) + center(chunk[first])) / 2)
            }
            if i < chunk.count, chunk[i].range.start <= chunk[i - 1].range.end {
                end = min(end, (center(chunk[i - 1]) + center(chunk[i])) / 2)
            }
            if let range = try? MeetingTimeRange(start: start, end: max(start, end)),
                let speaker = speakers[i - 1] ?? unsampled(in: range, cues: cues, known: known)
            {
                result.append(MeetingSpeakerTurn(clusterID: speaker, range: range))
            }
            first = i
        }
        return result
    }

    /// A voice that matches nobody, while Teams marks exactly one person we have no sample of.
    private static func unsampled(in range: MeetingTimeRange, cues: [MeetingSpeakerCue], known: Set<String>) -> String? {
        let ids = Set(cues.filter { $0.range.start - cueDelay < range.end && $0.range.end > range.start }.map(\.participantID))
            .subtracting(known)
        return ids.count == 1 ? ids.first : nil
    }

    private static func center(_ window: MeetingVoiceWindow) -> TimeInterval { (window.range.start + window.range.end) / 2 }

    private static func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

    private static func normalized(_ v: [Float]) -> [Float] {
        let norm = dot(v, v).squareRoot()
        return norm > 0 ? v.map { $0 / norm } : v
    }

    private static func mean(_ voices: [[Float]]) -> [Float] {
        var sum = voices[0]
        for voice in voices.dropFirst() { for i in sum.indices { sum[i] += voice[i] } }
        return normalized(sum)
    }
}

/// Cuts a line between voices when only the turns are known, not the time of each word.
///
/// People hand over between sentences, and speech is about as long as its text, so every sentence
/// goes to the voice that covers most of its estimated time.
public enum MeetingLineSplitter {
    public static func split(text: String, range: MeetingTimeRange, turns: [MeetingSpeakerTurn]) -> [MeetingLinePart]? {
        let spoken = turns.compactMap { turn -> (id: String, start: Double, end: Double)? in
            let start = max(turn.range.start, range.start), end = min(turn.range.end, range.end)
            return end > start ? (turn.clusterID, start, end) : nil
        }.sorted { $0.start < $1.start }
        guard Set(spoken.map(\.id)).count > 1 else { return nil }
        let sentences = sentences(text)
        guard sentences.count > 1 else { return nil }

        // Text runs over speech only; pauses between turns take no text.
        let seconds = spoken.reduce(0) { $0 + $1.end - $1.start }
        let lengths = sentences.map { Double($0.count) + 2 }
        let scale = seconds / lengths.reduce(0, +)
        var position = 0.0
        var parts: [(id: String, text: String)] = []
        for (sentence, length) in zip(sentences, lengths) {
            let from = position, to = position + length * scale
            position = to
            var covered: [String: Double] = [:]
            var turnStart = 0.0
            for turn in spoken {
                let turnEnd = turnStart + turn.end - turn.start
                covered[turn.id, default: 0] += max(0, min(to, turnEnd) - max(from, turnStart))
                turnStart = turnEnd
            }
            let id = covered.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }!.key
            if parts.last?.id == id { parts[parts.count - 1].text += " " + sentence } else { parts.append((id, sentence)) }
        }
        return parts.count > 1 ? parts.map { MeetingLinePart(text: $0.text, clusterID: $0.id) } : nil
    }

    /// Sentences, also ended by the dash a transcriber writes when someone is interrupted.
    static func sentences(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        let characters = Array(text)
        for (i, character) in characters.enumerated() {
            current.append(character)
            let atBreak = i + 1 == characters.count || characters[i + 1].isWhitespace
            let ends = ".!?…。？！".contains(character) || (character == "-" && i > 0 && !characters[i - 1].isWhitespace)
            if ends, atBreak || "。？！".contains(character) {
                result.append(current)
                current = ""
            }
        }
        result.append(current)
        return result.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
