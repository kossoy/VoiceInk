import Foundation
import NaturalLanguage
import os

/// An immutable vocabulary snapshot for a transcription or enhancement request.
struct RecordingVocabulary: Sendable {
    private static let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "VocabularyCorrection")

    let savedTerms: [String]
    let terms: [String]
    /// Saved terms come first in `terms`; the rest are names read from the screen.
    private let savedTermCount: Int

    init(savedTerms: [String] = [], screenNames: [String] = []) {
        self.savedTerms = Self.uniqueTerms(savedTerms)
        // Saved spellings win collisions and retain priority when providers limit hints.
        // `savedTerms` is already unique, so it stays the prefix of `terms`.
        terms = screenNames.isEmpty ? self.savedTerms : Self.uniqueTerms(self.savedTerms + screenNames)
        savedTermCount = self.savedTerms.count
    }

    static func normalizedTerm(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func termIdentity(_ value: String) -> String {
        normalizedTerm(value).precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func uniqueTerms(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.compactMap { value in
            let term = normalizedTerm(value)
            guard !term.isEmpty, seen.insert(termIdentity(term)).inserted else { return nil }
            return term
        }
    }

    /// Correct the final model output off the main actor using this run's prepared terms.
    func correctTranscription(_ text: String) async throws -> String {
        try Task.checkCancellation()
        #if OKLABS
        // Upstream removed its toggle; retain the fork's verbatim-output default.
        guard OKLabsSettings.appliesVocabularyCorrection else { return text }
        #endif
        guard !terms.isEmpty, !text.isEmpty else { return text }
        let saved = Array(terms.prefix(savedTermCount))
        let screen = Array(terms.dropFirst(savedTermCount))
        let correction = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let started = Date()
            let output = PhoneticVocabularyMatcher(vocabulary: saved, screenNames: screen).correct(text)
            try Task.checkCancellation()
            Self.logger.debug(
                "Phonetic correction changed=\(output != text, privacy: .public) terms=\(saved.count + screen.count, privacy: .public) elapsed=\(Date().timeIntervalSince(started), format: .fixed(precision: 3), privacy: .public)s"
            )
            return output
        }
        let output = try await withTaskCancellationHandler {
            try await correction.value
        } onCancel: {
            correction.cancel()
        }
        try Task.checkCancellation()
        return output
    }

    /// Uses only the system name tagger; no downloaded model or custom name rules.
    static func screenNames(in text: String, language: String?) -> [String] {
        guard !text.isEmpty else { return [] }
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        if let language, !language.isEmpty, language != "auto",
            let code = Locale(identifier: language).language.languageCode?.identifier
        {
            let tagLanguage = NLLanguage(rawValue: code)
            if NLTagger.availableTagSchemes(for: .word, language: tagLanguage).contains(.nameType) {
                tagger.setLanguage(tagLanguage, range: text.startIndex..<text.endIndex)
            }
        }
        var names: [String] = []
        tagger.enumerateTags(
            in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { tag, range in
            guard !Task.isCancelled else { return false }
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                names.append(String(text[range]))
            }
            return true
        }
        return names
    }
}
