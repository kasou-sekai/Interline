@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import NaturalLanguage
import Speech

nonisolated struct TranscriptionUpdate: Sendable {
    let segmentKey: Int64
    let timestamp: TimeInterval
    let text: String
    let isFinal: Bool
    /// The speech engine's mean token confidence when it supplies one. Keeping
    /// this metadata separate from the displayed text lets later stages be
    /// cautious without silently rewriting a transcript.
    let confidence: Double?
    /// Complete-sentence alternatives ranked by the speech engine. They are
    /// hints for a contextual review, never text to display directly.
    let alternatives: [String]

    init(
        segmentKey: Int64,
        timestamp: TimeInterval,
        text: String,
        isFinal: Bool,
        confidence: Double? = nil,
        alternatives: [String] = []
    ) {
        self.segmentKey = segmentKey
        self.timestamp = timestamp
        self.text = text
        self.isFinal = isFinal
        self.confidence = confidence
        self.alternatives = alternatives
    }
}

/// Reading and stability thresholds need to follow the writing system rather
/// than treating every locale as space-delimited English. The values are soft
/// UI limits; sentence punctuation and recognizer wording always win.
nonisolated private struct CaptionLanguageProfile: Sendable {
    let insertsSpacesBetweenPhrases: Bool
    let previewMinimumTokens: Int
    let previewMinimumCharacters: Int
    let finalMinimumTokens: Int
    let finalMinimumCharacters: Int
    let preferredWords: Int
    let hardMaximumWords: Int
    let preferredCharacters: Int
    let hardMaximumCharacters: Int
    let pauseBoundary: TimeInterval
    let confirmationMilliseconds: Int64

    static func profile(for language: LanguageOption) -> Self {
        switch language {
        case .simplifiedChinese, .traditionalChinese:
            Self(
                insertsSpacesBetweenPhrases: false,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 6,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 6,
                preferredWords: .max,
                hardMaximumWords: .max,
                preferredCharacters: 24,
                hardMaximumCharacters: 38,
                pauseBoundary: 0.70,
                confirmationMilliseconds: 400
            )
        case .japanese:
            Self(
                insertsSpacesBetweenPhrases: false,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 6,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 6,
                preferredWords: .max,
                hardMaximumWords: .max,
                preferredCharacters: 26,
                hardMaximumCharacters: 42,
                pauseBoundary: 0.75,
                confirmationMilliseconds: 450
            )
        case .korean:
            Self(
                insertsSpacesBetweenPhrases: true,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 8,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 8,
                preferredWords: 10,
                hardMaximumWords: 18,
                preferredCharacters: 36,
                hardMaximumCharacters: 64,
                pauseBoundary: 0.80,
                confirmationMilliseconds: 500
            )
        case .arabic:
            Self(
                insertsSpacesBetweenPhrases: true,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 10,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 8,
                preferredWords: 10,
                hardMaximumWords: 18,
                preferredCharacters: 58,
                hardMaximumCharacters: 100,
                pauseBoundary: 0.90,
                confirmationMilliseconds: 750
            )
        case .english:
            Self(
                insertsSpacesBetweenPhrases: true,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 8,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 8,
                preferredWords: 42,
                hardMaximumWords: 75,
                preferredCharacters: 180,
                hardMaximumCharacters: 600,
                pauseBoundary: 0.85,
                confirmationMilliseconds: 750
            )
        case .brazilianPortuguese, .dutch, .french, .german, .italian, .spanish:
            Self(
                insertsSpacesBetweenPhrases: true,
                previewMinimumTokens: 3,
                previewMinimumCharacters: 8,
                finalMinimumTokens: 3,
                finalMinimumCharacters: 8,
                preferredWords: 12,
                hardMaximumWords: 22,
                preferredCharacters: 72,
                hardMaximumCharacters: 128,
                pauseBoundary: 0.85,
                confirmationMilliseconds: 750
            )
        }
    }
}

/// Keeps the gray, in-progress line responsive without confusing it with a
/// final transcript. CJK scripts show each fast hypothesis immediately; other
/// scripts commit only the whole-word prefix on which two hypotheses agree.
/// This is display-only: accurate final results remain the source of truth.
nonisolated struct ProvisionalCaptionStabilizer: Sendable {
    private let language: LanguageOption
    private let profile: CaptionLanguageProfile
    private var previousHypothesis = ""
    private var previousTimestamp: TimeInterval?
    private var lastPublished = ""

    init(language: LanguageOption = .english) {
        self.language = language
        self.profile = .profile(for: language)
    }

    mutating func append(
        _ text: String,
        timestamp: TimeInterval,
        confidence: Double?,
        alternatives: [String]
    ) -> TranscriptionUpdate? {
        let hypothesis = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hypothesis.isEmpty else { return nil }

        // A material range jump begins a new recognizer hypothesis. Waiting for
        // its next revision is preferable to displaying a one-word fragment.
        if let previousTimestamp,
           abs(timestamp - previousTimestamp) > 1.25 {
            previousHypothesis = ""
            lastPublished = ""
        }
        previousTimestamp = timestamp
        defer { previousHypothesis = hypothesis }

        // CJK recognizers already deliver revisions as complete grapheme-based
        // text. Showing the first fast hypothesis gives word-by-word feedback;
        // it is safe because this row is explicitly provisional and is never
        // persisted or translated. Accurate results still own final captions.
        if Self.prefersImmediatePreview(language) {
            guard hypothesis != lastPublished else { return nil }
            lastPublished = hypothesis
            return TranscriptionUpdate(
                segmentKey: Int64((timestamp * 1_000).rounded()),
                timestamp: timestamp,
                text: hypothesis,
                isFinal: false,
                confidence: confidence,
                alternatives: alternatives
            )
        }

        guard !previousHypothesis.isEmpty else { return nil }
        let agreedPrefix = Self.stableLinguisticPrefix(
            previousHypothesis,
            hypothesis,
            language: language
        )
        guard Self.isReadablePreview(agreedPrefix, language: language, profile: profile),
              agreedPrefix != lastPublished else {
            return nil
        }
        lastPublished = agreedPrefix
        return TranscriptionUpdate(
            segmentKey: Int64((timestamp * 1_000).rounded()),
            timestamp: timestamp,
            text: agreedPrefix,
            isFinal: false,
            confidence: confidence,
            alternatives: alternatives
        )
    }

    mutating func reset() {
        previousHypothesis = ""
        previousTimestamp = nil
        lastPublished = ""
    }

    private static func prefersImmediatePreview(_ language: LanguageOption) -> Bool {
        switch language {
        case .japanese, .korean, .simplifiedChinese, .traditionalChinese:
            true
        default:
            false
        }
    }

    private static func stableLinguisticPrefix(
        _ lhs: String,
        _ rhs: String,
        language: LanguageOption
    ) -> String {
        var left = lhs.startIndex
        var right = rhs.startIndex
        while left < lhs.endIndex,
              right < rhs.endIndex,
              lhs[left] == rhs[right] {
            lhs.formIndex(after: &left)
            rhs.formIndex(after: &right)
        }

        // A character prefix can finish in the middle of a Chinese/Japanese
        // word or in a partially revised Arabic/European word. Commit only the
        // complete semantic tokens wholly contained in the agreed range.
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = rhs
        let tokenRanges = tokenizer.tokens(for: rhs.startIndex..<right)
        var stableTokenRanges = tokenRanges
        let profile = CaptionLanguageProfile.profile(for: language)
        let lhsContinuesWord = left < lhs.endIndex
            && (lhs[left].isLetter || lhs[left].isNumber)
        let rhsContinuesWord = right < rhs.endIndex
            && (rhs[right].isLetter || rhs[right].isNumber)
        if profile.insertsSpacesBetweenPhrases,
           !stableTokenRanges.isEmpty,
           right > rhs.startIndex,
           rhs[rhs.index(before: right)].isLetter || rhs[rhs.index(before: right)].isNumber,
           lhsContinuesWord || rhsContinuesWord {
            // In space-delimited scripts a recognizer commonly extends its
            // last partial token ("mon" -> "monde"). Do not publish that token
            // merely because the earlier hypothesis ended there.
            stableTokenRanges.removeLast()
        }
        guard let end = stableTokenRanges.last?.upperBound else { return "" }
        return String(rhs[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isReadablePreview(
        _ text: String,
        language: LanguageOption,
        profile: CaptionLanguageProfile
    ) -> Bool {
        let meaningfulCharacters = text.filter { $0.isLetter || $0.isNumber }.count
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = text
        let tokenCount = tokenizer.tokens(for: text.startIndex..<text.endIndex).count
        return tokenCount >= profile.previewMinimumTokens
            && meaningfulCharacters >= profile.previewMinimumCharacters
    }
}

/// Reconstructs the fast transcriber's ordered result stream. Dictation emits
/// finalized phrases followed by a new volatile range; treating every callback
/// as a replacement makes Japanese text appear to lose the previous phrase.
/// This assembler retains finalized preview ranges until the accurate
/// SpeechTranscriber has caught up to them.
nonisolated struct ProvisionalTranscriptAssembler: Sendable {
    struct Snapshot: Equatable, Sendable {
        let timestamp: TimeInterval
        let endTimestamp: TimeInterval
        let text: String
    }

    private struct Segment: Sendable {
        let timestamp: TimeInterval
        let endTimestamp: TimeInterval
        let text: String
    }

    private let language: LanguageOption
    private var finalizedSegments: [Segment] = []
    private var volatileSegment: Segment?

    init(language: LanguageOption = .english) {
        self.language = language
    }

    mutating func append(
        _ text: String,
        timestamp: TimeInterval,
        endTimestamp: TimeInterval,
        isFinal: Bool
    ) -> Snapshot? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return snapshot }
        let segment = Segment(
            timestamp: timestamp,
            endTimestamp: max(timestamp, endTimestamp),
            text: cleaned
        )

        if isFinal {
            finalizedSegments.removeAll {
                abs($0.timestamp - segment.timestamp) < 0.05
            }
            finalizedSegments.append(segment)
            finalizedSegments.sort { $0.timestamp < $1.timestamp }
            if let volatileSegment,
               volatileSegment.endTimestamp <= segment.endTimestamp + 0.05 {
                self.volatileSegment = nil
            }
        } else {
            volatileSegment = segment
        }
        return snapshot
    }

    mutating func advanceFinalizedThrough(
        _ timestamp: TimeInterval,
        matching finalizedText: String? = nil
    ) -> Snapshot? {
        finalizedSegments.removeAll { $0.endTimestamp <= timestamp + 0.03 }
        if let volatileSegment,
           volatileSegment.endTimestamp <= timestamp + 0.03 {
            self.volatileSegment = nil
        }
        if let finalizedText {
            reconcileFinalizedText(finalizedText, through: timestamp)
        }
        return snapshot
    }

    /// SpeechTranscriber and DictationTranscriber can describe the same audio
    /// with slightly different ranges and wording. Time-only cleanup leaves a
    /// duplicate gray row when Dictation runs a little past the accurate range.
    /// Remove only a matching prefix from overlapping segments, preserving any
    /// genuinely newer tail which is already visible.
    mutating func reconcileFinalizedText(
        _ finalizedText: String,
        through timestamp: TimeInterval
    ) {
        finalizedSegments = finalizedSegments.compactMap {
            Self.reconciled(
                $0,
                with: finalizedText,
                finalizedThrough: timestamp
            )
        }
        if let volatileSegment {
            self.volatileSegment = Self.reconciled(
                volatileSegment,
                with: finalizedText,
                finalizedThrough: timestamp
            )
        }
    }

    mutating func reset() {
        finalizedSegments.removeAll(keepingCapacity: false)
        volatileSegment = nil
    }

    var snapshot: Snapshot? {
        let segments = (finalizedSegments + [volatileSegment].compactMap { $0 })
            .sorted { $0.timestamp < $1.timestamp }
        guard let first = segments.first, let last = segments.last else { return nil }

        var combined = ""
        for segment in segments {
            if segment.text.hasPrefix(combined) {
                combined = segment.text
            } else if !combined.hasSuffix(segment.text) {
                combined = Self.join(combined, segment.text, language: language)
            }
        }
        guard !combined.isEmpty else { return nil }
        return Snapshot(
            timestamp: first.timestamp,
            endTimestamp: last.endTimestamp,
            text: Self.formattedForLiveDisplay(combined, language: language)
        )
    }

    private static func join(
        _ lhs: String,
        _ rhs: String,
        language: LanguageOption
    ) -> String {
        guard !lhs.isEmpty else { return rhs }
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        let noSpaceBefore: Set<Character> = [
            ",", ".", ";", ":", "!", "?", "。", "，", "、", "；", "：", "！", "？"
        ]
        if noSpaceBefore.contains(first) { return lhs + rhs }
        switch language {
        case .simplifiedChinese, .traditionalChinese, .japanese:
            let joinsASCIIWords = last.isASCII && first.isASCII
                && (last.isLetter || last.isNumber)
                && (first.isLetter || first.isNumber)
            return joinsASCIIWords ? "\(lhs) \(rhs)" : lhs + rhs
        default:
            return "\(lhs) \(rhs)"
        }
    }

    private static func reconciled(
        _ segment: Segment,
        with finalizedText: String,
        finalizedThrough: TimeInterval
    ) -> Segment? {
        // A later segment may legitimately repeat similar words. Fuzzy cleanup
        // is restricted to the small range in which the two Apple modules can
        // disagree about an acoustic boundary.
        guard segment.timestamp <= finalizedThrough + 0.40 else { return segment }
        guard let remainder = remainderAfterRemovingFinalizedPrefix(
            from: segment.text,
            matching: finalizedText
        ) else {
            return nil
        }
        guard remainder != segment.text else { return segment }
        return Segment(
            timestamp: max(segment.timestamp, finalizedThrough),
            endTimestamp: max(finalizedThrough, segment.endTimestamp),
            text: remainder
        )
    }

    /// Returns the untouched text when there is no convincing match, `nil`
    /// when the entire preview is duplicated, or the genuinely new suffix.
    private static func remainderAfterRemovingFinalizedPrefix(
        from preview: String,
        matching finalized: String
    ) -> String? {
        let target = normalizedForReconciliation(finalized)
        guard target.count >= 4 else { return preview }

        let minimumCandidateLength = max(3, Int(Double(target.count) * 0.70))
        let maximumCandidateLength = max(
            minimumCandidateLength,
            Int(Double(target.count) * 1.30) + 2
        )
        var bestBoundary: String.Index?
        var bestScore = 0.0
        var boundary = preview.startIndex
        while boundary < preview.endIndex {
            preview.formIndex(after: &boundary)
            let candidate = normalizedForReconciliation(String(preview[..<boundary]))
            guard candidate.count >= minimumCandidateLength else { continue }
            if candidate.count > maximumCandidateLength { break }
            let similarity = editSimilarity(candidate, target)
            let lengthPenalty = Double(abs(candidate.count - target.count))
                / Double(max(candidate.count, target.count))
            let score = similarity - lengthPenalty * 0.12
            if score > bestScore {
                bestScore = score
                bestBoundary = boundary
            }
        }

        guard bestScore >= 0.76, let bestBoundary else { return preview }
        var remainderStart = bestBoundary
        let trailingFinalCharacters = CharacterSet.whitespacesAndNewlines.union(
            CharacterSet(charactersIn: ".,;:!?。．、，；：！？）］｝〉》」』】\"'”’")
        )
        while remainderStart < preview.endIndex,
              preview[remainderStart].unicodeScalars.allSatisfy({
                  trailingFinalCharacters.contains($0)
              }) {
            preview.formIndex(after: &remainderStart)
        }
        let remainder = preview[remainderStart...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let meaningfulRemainder = normalizedForReconciliation(remainder)
        return meaningfulRemainder.isEmpty ? nil : remainder
    }

    private static func normalizedForReconciliation(_ text: some StringProtocol) -> String {
        String(text.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0)
        })
    }

    private static func editSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let left = Array(lhs)
        let right = Array(rhs)
        guard !left.isEmpty || !right.isEmpty else { return 1 }
        var previous = Array(0...right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = [leftIndex + 1]
            current.reserveCapacity(right.count + 1)
            for (rightIndex, rightCharacter) in right.enumerated() {
                current.append(
                    min(
                        current[rightIndex] + 1,
                        previous[rightIndex + 1] + 1,
                        previous[rightIndex] + (leftCharacter == rightCharacter ? 0 : 1)
                    )
                )
            }
            previous = current
        }
        return 1 - Double(previous[right.count]) / Double(max(left.count, right.count))
    }

    static func formattedForLiveDisplay(
        _ text: String,
        language: LanguageOption
    ) -> String {
        let maximumLineCharacters: Int
        switch language {
        case .simplifiedChinese, .traditionalChinese: maximumLineCharacters = 22
        case .japanese: maximumLineCharacters = 24
        case .korean: maximumLineCharacters = 34
        default: return text
        }

        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map {
                wrapParagraph(
                    String($0),
                    maximumLineCharacters: maximumLineCharacters,
                    language: language
                )
            }
            .joined(separator: "\n")
    }

    /// Keep a fast CJK preview compact without inserting a visual break in the
    /// middle of a Japanese word. A small overflow is preferable to producing
    /// lines such as `感` / `情を知って…` or leaving punctuation by itself.
    private static func wrapParagraph(
        _ text: String,
        maximumLineCharacters: Int,
        language: LanguageOption
    ) -> String {
        guard text.count > maximumLineCharacters else { return text }

        let naturalBreaks: Set<Character> = [
            ",", ".", ";", ":", "!", "?", "。", "，", "、", "；", "：", "！", "？"
        ]
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = text
        let tokenEnds = tokenizer
            .tokens(for: text.startIndex..<text.endIndex)
            .map(\.upperBound)

        var lines: [String] = []
        var start = text.startIndex
        while text[start...].count > maximumLineCharacters {
            let target = text.index(start, offsetBy: maximumLineCharacters)
            let minimum = text.index(
                start,
                offsetBy: maximumLineCharacters / 2,
                limitedBy: target
            ) ?? start

            var punctuationBoundary: String.Index?
            var cursor = minimum
            while cursor < target {
                let next = text.index(after: cursor)
                if naturalBreaks.contains(text[cursor]) {
                    punctuationBoundary = next
                }
                cursor = next
            }
            var boundary = punctuationBoundary
                ?? tokenEnds.last(where: { $0 > minimum && $0 <= target })
                ?? target

            if language == .japanese,
               shouldAttachLineStartToPrevious(text[boundary...]),
               let extended = tokenEnds.first(where: { $0 > boundary }),
               text[start..<extended].count <= maximumLineCharacters + 5 {
                boundary = extended
            }
            guard boundary > start else { break }
            lines.append(String(text[start..<boundary]))
            start = boundary
        }
        lines.append(String(text[start...]))
        return lines.joined(separator: "\n")
    }

    private static func shouldAttachLineStartToPrevious(_ remainder: Substring) -> Bool {
        let compact = remainder.drop(while: \.isWhitespace)
        guard let first = compact.first else { return false }
        let forbiddenLeadingCharacters: Set<Character> = [
            "、", "。", "，", "．", "！", "？", "）", "］", "｝", "〉", "》", "」", "』", "】",
            "ぁ", "ぃ", "ぅ", "ぇ", "ぉ", "っ", "ゃ", "ゅ", "ょ", "ゎ", "ァ", "ィ", "ゥ", "ェ", "ォ",
            "ッ", "ャ", "ュ", "ョ", "ヮ", "ー", "々", "ゝ", "ゞ", "ヽ", "ヾ"
        ]
        if forbiddenLeadingCharacters.contains(first) { return true }
        let continuationStarters = [
            "ので", "のに", "けど", "から", "まで", "って", "なら", "たり", "だり",
            "か", "が", "を", "に", "へ", "と", "で", "の", "も", "や", "ね", "よ", "し", "て", "ば"
        ]
        return continuationStarters.contains { compact.hasPrefix($0) }
    }
}

/// Converts the replaceable live hypothesis into several short UI rows. The
/// transcript assembler already applies tokenizer-aware CJK line boundaries;
/// reapplying it here also covers an accurate pending prefix prepended after
/// the assembler produced its snapshot.
nonisolated enum ProvisionalDisplayChunker {
    static func chunks(
        in text: String,
        language: LanguageOption
    ) -> [String] {
        switch language {
        case .simplifiedChinese, .traditionalChinese, .japanese, .korean:
            break
        default:
            let compact = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return compact.isEmpty ? [] : [compact]
        }
        let formatted = ProvisionalTranscriptAssembler.formattedForLiveDisplay(
            text.replacingOccurrences(of: "\n", with: ""),
            language: language
        )
        let chunks = formatted
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return chunks.isEmpty ? [] : chunks
    }
}

/// SpeechTranscriber finalizes acoustically convenient phrases, which can be as
/// short as one or two words. Keep that low-latency behavior internally, then
/// combine adjacent final phrases into captions that better match how people
/// read a sentence. Every language buffers recognizer-final fragments briefly:
/// a final result is an acoustic boundary, not necessarily a readable caption.
/// Language-aware word boundaries and reading limits prevent both one-word
/// captions and a late, full-paragraph jump. This never changes the
/// recognizer's wording or invents punctuation.
nonisolated struct StableCaptionSegmenter: Sendable {
    private struct PendingCaption: Sendable {
        let timestamp: TimeInterval
        var endTimestamp: TimeInterval
        var text: String
        var estimatedWordCount: Int
        var confidenceTotal: Double
        var confidenceWeight: Int
        var alternatives: [String]
    }

    // The earlier 14-second / 42-word caps split normal broadcast sentences
    // such as "...what is the world of / work they will step into?". A caption
    // may now grow to a full spoken sentence before a safety cap applies.
    private static let bufferingSegmentationDelay: TimeInterval = 2
    private static let maximumCaptionDuration: TimeInterval = 20
    private static let maximumEstimatedWordCount = 75
    /// Hold recognizer-provided terminal punctuation briefly. This is enough to
    /// catch "offload the data. / analysis to..." without meaningfully delaying
    /// a real completed sentence.
    private static let terminalCharacters: Set<Character> = [".", "!", "?", "。", "！", "？", "؟"]
    private static let closingCharacters: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}", "》", "〉", "】"]
    private static let clauseCharacters: Set<Character> = [
        ",", ";", ":", "，", "、", "；", "：", "،", "؛"
    ]

    private let language: LanguageOption
    private let profile: CaptionLanguageProfile
    private var pending: PendingCaption?

    init(language: LanguageOption = .english) {
        self.language = language
        self.profile = .profile(for: language)
    }

    var terminalConfirmationGrace: Duration {
        .milliseconds(profile.confirmationMilliseconds)
    }

    /// A recognizer-final fragment must never remain provisional forever just
    /// because it is shorter than the normal readability threshold. Complete
    /// fragments settle quickly; tiny acknowledgements get a slightly longer
    /// quiet window in which the recognizer can append more speech.
    var pendingConfirmationGrace: Duration? {
        guard let pending else { return nil }
        if Self.endsSentence(pending.text) {
            return terminalConfirmationGrace
        }
        // Japanese frequently finalizes acoustic fragments in the middle of a
        // word or immediately before a particle. Keep fast preview/rough
        // translation visible, but give the accurate stream enough time to
        // attach that short continuation before persisting a separate row.
        if language == .japanese {
            return .milliseconds(max(profile.confirmationMilliseconds, 750))
        }
        if hasTerminalAwaitingConfirmation {
            return terminalConfirmationGrace
        }
        return .milliseconds(profile.confirmationMilliseconds + 350)
    }

    mutating func appendFinalPhrase(
        _ text: String,
        timestamp: TimeInterval,
        endTimestamp: TimeInterval,
        confidence: Double? = nil,
        alternatives: [String] = []
    ) -> [TranscriptionUpdate] {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return [] }

        // A final SpeechTranscriber result can contain several sentences. Split
        // those first; otherwise an internal full stop is invisible to the
        // outer buffer and the later duration limit can split the next sentence
        // in the middle of a clause.
        let initialFragments = Self.captionFragments(in: phrase, language: language)
        let initialWeight = max(1, initialFragments.reduce(0) { $0 + $1.count })
        let resultDuration = max(endTimestamp - timestamp, 0)
        let fragments = initialFragments.flatMap { fragment in
            let estimatedDuration = resultDuration
                * Double(max(1, fragment.count))
                / Double(initialWeight)
            return Self.timeBoundedFragments(
                in: fragment,
                estimatedDuration: estimatedDuration,
                language: language
            )
        }
        let totalWeight = max(1, fragments.reduce(0) { $0 + $1.count })
        let duration = max(
            endTimestamp - timestamp,
            0.001 * Double(fragments.count)
        )
        var offset = 0
        var updates: [TranscriptionUpdate] = []
        for (index, fragment) in fragments.enumerated() {
            let weight = max(1, fragment.count)
            let fragmentStart = timestamp + duration * Double(offset) / Double(totalWeight)
            offset += weight
            let fragmentEnd = timestamp + duration * Double(offset) / Double(totalWeight)
            updates.append(
                contentsOf: appendFinalFragment(
                    fragment,
                    timestamp: fragmentStart,
                    endTimestamp: fragmentEnd,
                    confidence: confidence,
                    alternatives: fragments.count == 1 ? alternatives : [],
                    // Punctuation boundaries and tokenizer-selected reading
                    // boundaries are safe to publish immediately. A lone short
                    // recognizer-final fragment still waits in `pending`.
                    forceTerminalFlush: index < fragments.count - 1
                )
            )
        }
        return updates
    }

    private mutating func appendFinalFragment(
        _ text: String,
        timestamp: TimeInterval,
        endTimestamp: TimeInterval,
        confidence: Double?,
        alternatives: [String],
        forceTerminalFlush: Bool
    ) -> [TranscriptionUpdate] {
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return [] }

        var updates: [TranscriptionUpdate] = []
        if let pending {
            let interval = timestamp - pending.endTimestamp
            let hasNaturalPause = interval >= profile.pauseBoundary
            let hasTerminal = Self.endsSentence(pending.text)
            let isReadable = Self.isReadableFinalCaption(
                pending.text,
                language: language,
                profile: profile
            )
            let usesEarlyLengthBoundary = language == .simplifiedChinese
                || language == .traditionalChinese
                || language == .korean
            let nextIsReadable = Self.isReadableFinalCaption(
                phrase,
                language: language,
                profile: profile
            )
            let hasReachedPreferredLength = usesEarlyLengthBoundary
                && nextIsReadable
                && Self.hasReachedPreferredReadingLength(
                    pending.text,
                    language: language,
                    profile: profile
                )
            let hasReachedHardLength = Self.hasReachedReadingLimit(
                pending.text,
                language: language,
                profile: profile
            )
            // Once two seconds of speech are represented by the buffer, begin
            // a new caption at the next linguistically safe fragment boundary.
            // Looking at the incoming fragment before flushing avoids cutting
            // Japanese words and conjugations merely to hit an exact deadline.
            let hasReachedBufferingTimeout = language.prefersIncrementalDictationPreview
                && max(timestamp, endTimestamp) - pending.timestamp
                    >= Self.bufferingSegmentationDelay
            let keepsLinguisticBoundary = Self.shouldKeepBoundaryJoined(
                pending.text,
                phrase,
                interval: interval,
                language: language
            )
            let incomingNeedsLookahead = language == .japanese
                && interval < 1.3
                && Self.endsWithSingleLexicalToken(phrase, language: language)
            let endsCompleteSentence = hasTerminal
                && !Self.shouldContinue(after: pending, with: phrase, language: language)
            if !keepsLinguisticBoundary,
               ((hasReachedPreferredLength && isReadable)
                    || (hasReachedHardLength && !incomingNeedsLookahead)
                    || (hasReachedBufferingTimeout && isReadable && !incomingNeedsLookahead)
                    || (hasNaturalPause && isReadable)
                    || endsCompleteSentence),
               let update = flush() {
                updates.append(update)
            }
        }

        if pending == nil {
            pending = PendingCaption(
                timestamp: timestamp,
                endTimestamp: max(timestamp, endTimestamp),
                text: phrase,
                estimatedWordCount: Self.estimatedWordCount(in: phrase, language: language),
                confidenceTotal: (confidence ?? 0) * Double(max(1, phrase.count)),
                confidenceWeight: confidence == nil ? 0 : max(1, phrase.count),
                alternatives: Self.cleanedAlternatives(alternatives, excluding: phrase)
            )
        } else if var current = pending {
            let previousText = current.text
            let wasTerminalContinuation = Self.endsSentence(current.text)
                && Self.shouldContinue(after: current, with: phrase, language: language)
            if wasTerminalContinuation {
                current.text = Self.removingTerminalPunctuation(from: current.text)
            }
            current.text = Self.join(current.text, phrase, language: language)
            current.endTimestamp = max(current.endTimestamp, endTimestamp)
            current.estimatedWordCount += Self.estimatedWordCount(in: phrase, language: language)
            if let confidence {
                let weight = max(1, phrase.count)
                current.confidenceTotal += confidence * Double(weight)
                current.confidenceWeight += weight
            }
            current.alternatives = Self.combinedAlternatives(
                existingText: wasTerminalContinuation
                    ? Self.removingTerminalPunctuation(from: previousText)
                    : previousText,
                existingAlternatives: current.alternatives,
                appendedText: phrase,
                appendedAlternatives: alternatives,
                language: language
            )
            pending = current
        }

        guard let pending else { return updates }
        // Chinese and Japanese need one fragment of lookahead before a
        // hard-length split: SpeechTranscriber can finalize at `层面` / `的。`,
        // `感` / `情`, or `旅し` / `て`.
        // The quiet-window timer still bounds the wait when no fragment follows.
        let requiresHardLimitLookahead = language == .simplifiedChinese
            || language == .traditionalChinese
            || language == .japanese
        let canFlushHardLimitWithoutLookahead = !requiresHardLimitLookahead
            && Self.hasReachedReadingLimit(
                pending.text,
                language: language,
                profile: profile
            )
        if forceTerminalFlush
            || Self.isStandaloneAcknowledgement(pending.text)
            || canFlushHardLimitWithoutLookahead
            || pending.endTimestamp - pending.timestamp >= Self.maximumCaptionDuration
            || pending.estimatedWordCount >= Self.maximumEstimatedWordCount,
           let update = flush() {
            updates.append(update)
        }
        return updates
    }

    mutating func flush() -> TranscriptionUpdate? {
        guard let pending else { return nil }
        self.pending = nil
        return TranscriptionUpdate(
            segmentKey: Int64((pending.timestamp * 1_000).rounded()),
            timestamp: pending.timestamp,
            text: pending.text,
            isFinal: true,
            confidence: pending.confidenceWeight > 0
                ? pending.confidenceTotal / Double(pending.confidenceWeight)
                : nil,
            alternatives: pending.alternatives
        )
    }

    var hasTerminalAwaitingConfirmation: Bool {
        guard let pending else { return false }
        if Self.endsSentence(pending.text) {
            return !Self.isStandaloneAcknowledgement(pending.text)
        }
        // Non-English recognizers often mark tiny acoustic units as final.
        // Coalesce them until no new final arrives for 750ms, but never hold a
        // complete readable clause indefinitely waiting for punctuation.
        return Self.isReadableFinalCaption(
            pending.text,
            language: language,
            profile: profile
        )
    }

    mutating func flushTerminalIfNeeded() -> TranscriptionUpdate? {
        guard hasTerminalAwaitingConfirmation else { return nil }
        return flush()
    }

    mutating func flushPendingIfNeeded() -> TranscriptionUpdate? {
        guard pending != nil else { return nil }
        return flush()
    }

    mutating func reset() {
        pending = nil
    }

    /// Prepend recognizer-final fragments which are deliberately still waiting
    /// for a readable boundary. This prevents the live row from appearing to
    /// lose the beginning of a Chinese/Japanese/Arabic/Korean sentence while
    /// the recognizer is already revising its next acoustic phrase.
    func includingPendingPrefix(in update: TranscriptionUpdate) -> TranscriptionUpdate {
        guard !update.isFinal,
              let pending,
              !Self.endsSentence(pending.text),
              update.timestamp >= pending.endTimestamp - 0.60 else {
            return update
        }
        // Separate transcribers do not have to choose identical audio ranges.
        // If the fast preview already contains the buffered accurate prefix,
        // prepending it again would visibly duplicate the beginning of a CJK
        // sentence.
        let compactPreview = update.text.replacingOccurrences(of: "\n", with: "")
        let combined = compactPreview.hasPrefix(pending.text)
            ? update.text
            : Self.join(pending.text, update.text, language: language)
        return TranscriptionUpdate(
            segmentKey: Int64((pending.timestamp * 1_000).rounded()),
            timestamp: pending.timestamp,
            text: combined,
            isFinal: false,
            confidence: update.confidence,
            alternatives: update.alternatives
        )
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let lastMeaningfulCharacter = text.reversed().first(where: {
            !$0.isWhitespace && !closingCharacters.contains($0)
        }) else {
            return false
        }
        return terminalCharacters.contains(lastMeaningfulCharacter)
    }

    private static func shouldContinue(
        after caption: PendingCaption,
        with nextPhrase: String,
        language: LanguageOption
    ) -> Bool {
        // Lowercase is not a sentence-continuation signal in scripts without
        // case. Their native terminal punctuation is a stronger boundary.
        guard language == .english else { return false }
        if caption.estimatedWordCount <= 3 && !isStandaloneAcknowledgement(caption.text) {
            return true
        }
        guard let first = nextPhrase.first(where: { !$0.isWhitespace }) else { return false }
        if first.isLowercase { return true }
        let continuationStarters: Set<String> = [
            "and", "but", "because", "which", "that", "who", "whose", "where", "when",
            "while", "although", "as", "to", "of", "in", "for", "with", "by"
        ]
        let firstWord = nextPhrase
            .split(whereSeparator: { !$0.isLetter })
            .first
            .map { $0.lowercased() } ?? ""
        return continuationStarters.contains(firstWord)
    }

    private static func shouldKeepBoundaryJoined(
        _ lhs: String,
        _ rhs: String,
        interval: TimeInterval,
        language: LanguageOption
    ) -> Bool {
        guard !endsSentence(lhs) else { return false }
        if boundarySplitsWord(lhs, rhs, language: language) {
            return true
        }

        let meaningfulCharacters = rhs.lazy.filter { $0.isLetter || $0.isNumber }.count
        if meaningfulCharacters <= 2, interval < 1.0 {
            return true
        }
        guard language == .japanese, interval < 1.3 else { return false }
        let continuation = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let continuationStarters = [
            "ので", "のに", "けど", "から", "まで", "って", "なら", "たり", "だり",
            "か", "が", "を", "に", "へ", "と", "で", "の", "も", "や", "ね", "よ", "し", "て", "ば"
        ]
        return continuationStarters.contains { continuation.hasPrefix($0) }
    }

    private static func boundarySplitsWord(
        _ lhs: String,
        _ rhs: String,
        language: LanguageOption
    ) -> Bool {
        let joined = join(lhs, rhs, language: language)
        guard joined.count > lhs.count else { return false }
        let boundary = joined.index(joined.startIndex, offsetBy: lhs.count)
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = joined
        return tokenizer.tokens(for: joined.startIndex..<joined.endIndex).contains {
            $0.lowerBound < boundary && $0.upperBound > boundary
        }
    }

    private static func endsWithSingleLexicalToken(
        _ text: String,
        language: LanguageOption
    ) -> Bool {
        guard !endsSentence(text),
              let lastRange = wordTokenRanges(in: text, language: language).last,
              lastRange.upperBound == text.endIndex else {
            return false
        }
        return text[lastRange].count == 1
    }

    private static func isStandaloneAcknowledgement(_ text: String) -> Bool {
        let acknowledgement = normalizedForComparison(text)
        let standaloneAcknowledgements: Set<String> = ["yes", "no", "okay", "ok", "right", "thanks"]
        return endsSentence(text) && standaloneAcknowledgements.contains(acknowledgement)
    }

    private static func removingTerminalPunctuation(from text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = result.last, closingCharacters.contains(last) {
            result.removeLast()
        }
        if let last = result.last, terminalCharacters.contains(last) {
            result.removeLast()
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanedAlternatives(_ alternatives: [String], excluding text: String) -> [String] {
        let primary = normalizedForComparison(text)
        var seen = Set<String>()
        let unique = alternatives
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { normalizedForComparison($0) != primary }
            .filter { seen.insert(normalizedForComparison($0)).inserted }
        return Array(unique.prefix(3))
    }

    private static func combinedAlternatives(
        existingText: String,
        existingAlternatives: [String],
        appendedText: String,
        appendedAlternatives: [String],
        language: LanguageOption
    ) -> [String] {
        let existingCandidates = [existingText] + existingAlternatives
        let appendedCandidates = [appendedText] + cleanedAlternatives(
            appendedAlternatives,
            excluding: appendedText
        )
        let combined = (0..<min(3, max(existingCandidates.count, appendedCandidates.count))).map { index in
            join(
                existingCandidates[min(index, existingCandidates.count - 1)],
                appendedCandidates[min(index, appendedCandidates.count - 1)],
                language: language
            )
        }
        return cleanedAlternatives(
            combined,
            excluding: join(existingText, appendedText, language: language)
        )
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func sentenceFragments(
        in text: String,
        language: LanguageOption
    ) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = text
        let ranges = tokenizer.tokens(for: text.startIndex..<text.endIndex)
        let fragments = ranges.compactMap { range -> String? in
            let fragment = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            return fragment.isEmpty ? nil : fragment
        }
        return fragments.isEmpty ? [text] : fragments
    }

    private static func captionFragments(in text: String, language: LanguageOption) -> [String] {
        let sentences = sentenceFragments(in: text, language: language)
        guard language != .english else { return sentences }
        return sentences.flatMap { readingLengthFragments(in: $0, language: language) }
    }

    /// SpeechAnalyzer can occasionally return one seven- or eight-second
    /// Chinese final result. Outer buffering rules cannot split that callback,
    /// so divide it proportionally at tokenizer or clause boundaries. This is
    /// limited to Chinese: Japanese benefits more from waiting for its
    /// conjugation boundary, while space-delimited languages already have
    /// frequent reliable phrase boundaries.
    private static func timeBoundedFragments(
        in text: String,
        estimatedDuration: TimeInterval,
        language: LanguageOption
    ) -> [String] {
        guard language == .simplifiedChinese || language == .traditionalChinese else {
            return [text]
        }
        let meaningfulCount = text.lazy.filter { $0.isLetter || $0.isNumber }.count
        let durationPieces = Int(ceil(estimatedDuration / bufferingSegmentationDelay))
        let readabilityPieces = meaningfulCount / 8
        let desiredCount = min(durationPieces, readabilityPieces)
        guard desiredCount > 1 else { return [text] }

        let tokenRanges = wordTokenRanges(in: text, language: language)
        guard !tokenRanges.isEmpty else { return [text] }
        var result: [String] = []
        var start = text.startIndex
        var piecesRemaining = desiredCount
        while piecesRemaining > 1 {
            let remainingCount = text[start...].count
            let idealLength = max(8, remainingCount / piecesRemaining)
            let ideal = text.index(
                start,
                offsetBy: idealLength,
                limitedBy: text.endIndex
            ) ?? text.endIndex
            let minimumRemainder = 8 * (piecesRemaining - 1)
            let eligibleTokenEnds = tokenRanges.map(\.upperBound).filter {
                $0 > start
                    && text[$0...].count >= minimumRemainder
            }
            guard !eligibleTokenEnds.isEmpty else { break }

            let lowerUsefulLength = max(6, idealLength / 2)
            let clauseEnds = clauseBoundaries(
                in: text,
                after: start,
                through: eligibleTokenEnds.last!
            ).filter {
                text[start..<$0].count >= lowerUsefulLength
                    && text[$0...].count >= minimumRemainder
            }
            let nearbyClause = clauseEnds.min {
                abs(text.distance(from: ideal, to: $0))
                    < abs(text.distance(from: ideal, to: $1))
            }
            let nearestToken = eligibleTokenEnds.min {
                abs(text.distance(from: ideal, to: $0))
                    < abs(text.distance(from: ideal, to: $1))
            }
            var boundary = nearbyClause ?? nearestToken!
            boundary = includingTrailingPunctuation(
                from: boundary,
                through: text.endIndex,
                in: text
            )
            let fragment = String(text[start..<boundary])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fragment.isEmpty else { break }
            result.append(fragment)
            start = skippingWhitespace(from: boundary, in: text)
            piecesRemaining -= 1
        }
        let remainder = String(text[start...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { result.append(remainder) }
        return result.count > 1 ? result : [text]
    }

    private static func isReadableFinalCaption(
        _ text: String,
        language: LanguageOption,
        profile: CaptionLanguageProfile
    ) -> Bool {
        let meaningfulCharacters = text.filter { $0.isLetter || $0.isNumber }.count
        let tokenCount = wordTokenRanges(in: text, language: language).count
        return tokenCount >= profile.finalMinimumTokens
            && meaningfulCharacters >= profile.finalMinimumCharacters
    }

    private static func hasReachedReadingLimit(
        _ text: String,
        language: LanguageOption,
        profile: CaptionLanguageProfile
    ) -> Bool {
        wordTokenRanges(in: text, language: language).count >= profile.hardMaximumWords
            || text.count >= profile.hardMaximumCharacters
    }

    private static func hasReachedPreferredReadingLength(
        _ text: String,
        language: LanguageOption,
        profile: CaptionLanguageProfile
    ) -> Bool {
        wordTokenRanges(in: text, language: language).count >= profile.preferredWords
            || text.count >= profile.preferredCharacters
    }

    /// `NLTokenizer` supplies word boundaries for scripts which do not use
    /// spaces as well as for Arabic and European languages. We use it only as
    /// a fallback after sentence punctuation: the output remains the original
    /// text and therefore cannot be harmed by an imperfect lexical split.
    private static func readingLengthFragments(
        in text: String,
        language: LanguageOption
    ) -> [String] {
        let compact = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return [] }
        let profile = CaptionLanguageProfile.profile(for: language)
        let tokenRanges = wordTokenRanges(in: compact, language: language)
        guard !tokenRanges.isEmpty else { return [compact] }

        let shouldSplit = compact.count > profile.hardMaximumCharacters
            || tokenRanges.count > profile.hardMaximumWords
        guard shouldSplit else { return [compact] }

        var fragments: [String] = []
        var start = compact.startIndex
        while start < compact.endIndex {
            let remainingTokens = tokenRanges.filter { $0.lowerBound >= start }
            let remainingCharacterCount = compact[start...].count
            guard remainingCharacterCount > profile.hardMaximumCharacters
                    || remainingTokens.count > profile.hardMaximumWords else {
                let remainder = String(compact[start...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !remainder.isEmpty { fragments.append(remainder) }
                break
            }

            let maximumTokenCount = min(profile.hardMaximumWords, remainingTokens.count)
            let eligible = Array(remainingTokens.prefix(maximumTokenCount)).filter {
                compact[start..<$0.upperBound].count <= profile.hardMaximumCharacters
            }
            guard !eligible.isEmpty else {
                let hardEnd = compact.index(
                    start,
                    offsetBy: profile.hardMaximumCharacters,
                    limitedBy: compact.endIndex
                ) ?? compact.endIndex
                let fragment = String(compact[start..<hardEnd])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !fragment.isEmpty { fragments.append(fragment) }
                start = skippingWhitespace(from: hardEnd, in: compact)
                continue
            }

            let preferredTokenCount = min(profile.preferredWords, eligible.count)
            let preferredByWords = eligible[max(0, preferredTokenCount - 1)].upperBound
            let preferredByCharacters = eligible.last(where: {
                compact[start..<$0.upperBound].count <= profile.preferredCharacters
            })?.upperBound
            let preferredEnd = preferredByCharacters ?? preferredByWords
            let hardEnd = eligible.last!.upperBound

            let clauseEnds = clauseBoundaries(
                in: compact,
                after: start,
                through: hardEnd
            )
            let minimumUsefulLength = max(6, profile.preferredCharacters / 2)
            let usefulClauseEnds = clauseEnds.filter {
                compact[start..<$0].count >= minimumUsefulLength
            }
            var boundary = usefulClauseEnds.min {
                abs(compact[start..<$0].count - compact[start..<preferredEnd].count)
                    < abs(compact[start..<$1].count - compact[start..<preferredEnd].count)
            } ?? preferredEnd
            boundary = includingTrailingPunctuation(from: boundary, through: hardEnd, in: compact)

            let fragment = String(compact[start..<boundary])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !fragment.isEmpty { fragments.append(fragment) }
            start = skippingWhitespace(from: boundary, in: compact)
        }
        return fragments.isEmpty ? [compact] : fragments
    }

    private static func wordTokenRanges(
        in text: String,
        language: LanguageOption
    ) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.setLanguage(NLLanguage(rawValue: language.rawValue))
        tokenizer.string = text
        return tokenizer.tokens(for: text.startIndex..<text.endIndex)
    }

    private static func clauseBoundaries(
        in text: String,
        after start: String.Index,
        through end: String.Index
    ) -> [String.Index] {
        var result: [String.Index] = []
        var index = start
        while index < end {
            let next = text.index(after: index)
            if clauseCharacters.contains(text[index]) || terminalCharacters.contains(text[index]) {
                result.append(next)
            }
            index = next
        }
        return result
    }

    private static func includingTrailingPunctuation(
        from boundary: String.Index,
        through end: String.Index,
        in text: String
    ) -> String.Index {
        var result = boundary
        while result < end,
              clauseCharacters.contains(text[result])
                || terminalCharacters.contains(text[result])
                || closingCharacters.contains(text[result]) {
            text.formIndex(after: &result)
        }
        return result
    }

    private static func skippingWhitespace(
        from boundary: String.Index,
        in text: String
    ) -> String.Index {
        var result = boundary
        while result < text.endIndex, text[result].isWhitespace {
            text.formIndex(after: &result)
        }
        return result
    }

    private static func estimatedWordCount(in text: String, language: LanguageOption) -> Int {
        max(1, wordTokenRanges(in: text, language: language).count)
    }

    private static func join(_ lhs: String, _ rhs: String, language: LanguageOption) -> String {
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        let profile = CaptionLanguageProfile.profile(for: language)
        let noSpaceBefore: Set<Character> = [
            ",", ".", ";", ":", "!", "?", "。", "，", "、", "；", "：", "！", "？",
            "؟", "،", "؛", ")", "]", "}", "”", "’", "》", "〉", "】"
        ]
        let noSpaceAfter: Set<Character> = ["(", "[", "{", "“", "‘", "《", "〈", "【"]
        if (language == .french || language == .italian), last == "'" || last == "’" {
            return lhs + rhs
        }
        guard !noSpaceBefore.contains(first), !noSpaceAfter.contains(last) else {
            return lhs + rhs
        }
        if !profile.insertsSpacesBetweenPhrases {
            let bothASCIIWords = last.isASCII && first.isASCII
                && (last.isLetter || last.isNumber)
                && (first.isLetter || first.isNumber)
            return bothASCIIWords ? "\(lhs) \(rhs)" : lhs + rhs
        }
        return "\(lhs) \(rhs)"
    }
}

#if os(iOS)
nonisolated final class AudioConverterBox: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat

    init?(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) {
        guard let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return nil }
        self.converter = converter
        self.outputFormat = outputFormat
    }

    func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let ratio = outputFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else {
            return nil
        }

        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard conversionError == nil, status != .error, output.frameLength > 0 else { return nil }
        return output
    }
}

/// AVAudioSession invokes its completion handlers on an internal serial queue.
/// Keep these closures outside MainActor and serialize all activation changes.
nonisolated enum AudioSessionBridge {
    private static let queue = DispatchQueue(
        label: "app.interline.audio-session",
        qos: .userInitiated
    )

    static func configureAndActivate() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(
                        .record,
                        // `.measurement` deliberately disables most input signal
                        // processing. That is useful for acoustic measurement, but
                        // works against far-field speech in a classroom or meeting
                        // room, where the system's normal microphone processing is
                        // more useful than an unmodified signal.
                        mode: .default,
                        options: [.allowBluetoothHFP]
                    )
                    // Smaller I/O slices let SpeechAnalyzer see newly spoken
                    // audio sooner. The system may choose a safer duration for
                    // Bluetooth routes, so failure is intentionally non-fatal.
                    try? session.setPreferredIOBufferDuration(0.02)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                activateSession(session, continuation: continuation)
            }
        }
    }

    static func activate() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                activateSession(
                    AVAudioSession.sharedInstance(),
                    continuation: continuation
                )
            }
        }
    }

    static func configureForPlaybackAndActivate() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playback, mode: .spokenAudio)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                activateSession(session, continuation: continuation)
            }
        }
    }

    static func deactivate() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                let session = AVAudioSession.sharedInstance()
                if #available(iOS 27.0, *) {
                    session.deactivate(options: [.notifyOthersOnDeactivation]) { _, _ in
                        continuation.resume()
                    }
                } else {
                    try? session.setActive(false, options: .notifyOthersOnDeactivation)
                    continuation.resume()
                }
            }
        }
    }

    private static func activateSession(
        _ session: AVAudioSession,
        continuation: CheckedContinuation<Void, any Error>
    ) {
        if #available(iOS 27.0, *) {
            session.activate(options: []) { activated, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if activated {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: TranscriptionError.audioSessionActivationFailed)
                }
            }
        } else {
            do {
                try session.setActive(true)
                continuation.resume()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

/// The audio engine calls its tap on a realtime queue. Constructing the block in
/// a nonisolated context prevents Swift 6 from attaching a MainActor assertion.
nonisolated enum AudioInputTapBridge {
    static func makeHandler(
        converter: AudioConverterBox,
        continuation: AsyncStream<AnalyzerInput>.Continuation,
        recordingSink: AudioRecordingSink?
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let converted = converter.convert(buffer) else {
                recordingSink?.recordFailure(
                    String(localized: "Microphone audio could not be converted for recording.")
                )
                return
            }
            recordingSink?.append(converted)
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }
}

/// AVAudioFile performs the AAC encoding while the input tap supplies the same
/// PCM buffers used by transcription. AAC at 64 kbps keeps an hour of speech
/// near 30 MB without introducing a second microphone capture pipeline.
nonisolated final class AudioRecordingSink: @unchecked Sendable {
    private let file: AVAudioFile
    private let lock = NSLock()
    private var storedFailureDescription: String?

    init(url: URL, inputFormat: AVAudioFormat) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: inputFormat.sampleRate,
            AVNumberOfChannelsKey: Int(inputFormat.channelCount),
            AVEncoderBitRateKey: 64_000
        ]
        file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: inputFormat.commonFormat,
            interleaved: inputFormat.isInterleaved
        )
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard storedFailureDescription == nil else { return }
        do {
            try file.write(from: buffer)
        } catch {
            storedFailureDescription = error.localizedDescription
        }
    }

    func recordFailure(_ description: String) {
        lock.lock()
        defer { lock.unlock() }
        if storedFailureDescription == nil {
            storedFailureDescription = description
        }
    }

    var failureDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedFailureDescription
    }
}

@MainActor
final class AudioTranscriptionService {
    private struct AccurateFinalization {
        let endTimestamp: TimeInterval
        let text: String
    }

    var onUpdate: ((TranscriptionUpdate) -> Void)?
    var onInterruption: ((Bool, String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analysisTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var previewResultsTask: Task<Void, Never>?
    private var previewDeliveryTask: Task<Void, Never>?
    private var previewDeliveryID: UUID?
    private var delayedCaptionFlushTask: Task<Void, Never>?
    private var notificationTasks: [Task<Void, Never>] = []
    private var tapInstalled = false
    private var recordingURL: URL?
    private var recordingSink: AudioRecordingSink?
    private var currentLanguage: LanguageOption?
    private var currentContextualStrings: [String] = []
    private var routeRequiresRestart = false
    private var runtimeFailureReported = false
    private var timelineOffset: TimeInterval = 0
    private var lastEmittedTimestamp: TimeInterval = 0
    private var accurateFinalizedThrough: TimeInterval = 0
    private var recentAccurateFinalizations: [AccurateFinalization] = []
    private var confirmsFromFastDictation = false
    private var pendingPreviewUpdate: TranscriptionUpdate?
    private var captionSegmenter = StableCaptionSegmenter()
    private var provisionalCaptionStabilizer = ProvisionalCaptionStabilizer()
    private var previewAssembler = ProvisionalTranscriptAssembler()
    private(set) var isRunning = false
    private(set) var isPaused = false

    init() {
        observeAudioSession()
    }

    deinit {
        notificationTasks.forEach { $0.cancel() }
    }

    func start(
        language: LanguageOption,
        contextualStrings: [String],
        recordingURL: URL? = nil
    ) async throws {
        guard !isRunning else { return }

        currentLanguage = language
        currentContextualStrings = contextualStrings
        self.recordingURL = recordingURL
        recordingSink = nil
        timelineOffset = 0
        lastEmittedTimestamp = 0
        captionSegmenter = StableCaptionSegmenter(language: language)
        provisionalCaptionStabilizer = ProvisionalCaptionStabilizer(language: language)
        previewAssembler = ProvisionalTranscriptAssembler(language: language)
        try await startPipeline(
            language: language,
            contextualStrings: contextualStrings,
            preservingTimeline: false
        )
    }

    /// SpeechAnalyzer accepts context updates while it is running. This lets a
    /// name that was repeated clearly in the current conversation help later
    /// recognition, without persisting a hidden domain-specific vocabulary.
    func updateContextualStrings(_ strings: [String]) {
        let unique = Array(
            NSOrderedSet(
                array: strings
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        )
        .compactMap { $0 as? String }
        let cleaned = Array(unique.prefix(50))
        guard cleaned != currentContextualStrings else { return }
        currentContextualStrings = cleaned
        guard isRunning, let analyzer else { return }
        Task { [weak self, analyzer, cleaned] in
            let context = AnalysisContext()
            context.contextualStrings[.general] = cleaned
            do {
                try await analyzer.setContext(context)
            } catch {
                // A context refresh is an optional quality improvement. The
                // running recognizer remains useful if a system service rejects
                // an update during a route change or finalization.
                guard let self, self.isRunning else { return }
            }
        }
    }

    private func startPipeline(
        language: LanguageOption,
        contextualStrings: [String],
        preservingTimeline: Bool
    ) async throws {
        guard !isRunning else { return }
        if !preservingTimeline {
            timelineOffset = 0
            lastEmittedTimestamp = 0
            captionSegmenter.reset()
        }
        provisionalCaptionStabilizer.reset()
        discardPendingPreview()
        accurateFinalizedThrough = 0
        recentAccurateFinalizations.removeAll(keepingCapacity: true)
        runtimeFailureReported = false
        routeRequiresRestart = false

        try await AudioSessionBridge.configureAndActivate()

        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
                throw TranscriptionError.unsupportedLocale(language.name)
            }
            // SpeechTranscriber's progressive mode can still wait for a fairly
            // large phrase in CJK languages. For those scripts, use the same
            // model family as system keyboard dictation: its short-form,
            // frequently-finalizing preset is optimized for incremental text.
            // Chinese and Japanese can also use this module as their confirmed
            // low-latency source; other languages keep it display-only.
            let dictationPreviewTranscriber: DictationTranscriber?
            if language.prefersIncrementalDictationPreview,
               let dictationLocale = await DictationTranscriber.supportedLocale(
                   equivalentTo: language.locale
               ) {
                let previewPreset = DictationTranscriber.Preset.progressiveShortDictation
                dictationPreviewTranscriber = DictationTranscriber(
                    locale: dictationLocale,
                    contentHints: previewPreset.contentHints,
                    transcriptionOptions: previewPreset.transcriptionOptions,
                    reportingOptions: previewPreset.reportingOptions,
                    attributeOptions: previewPreset.attributeOptions.union([.audioTimeRange])
                )
            } else {
                dictationPreviewTranscriber = nil
            }
            confirmsFromFastDictation = language.confirmsFromFastDictation
                && dictationPreviewTranscriber != nil

            // Follow Apple's live-transcription pattern with volatile and final
            // results from one SpeechTranscriber whenever a separate CJK
            // dictation preview is not needed. This avoids running two copies of
            // the long-form model. On a CJK device without DictationTranscriber,
            // fastResults is the last-resort latency bias.
            let accuratePreset = SpeechTranscriber.Preset.transcriptionWithAlternatives
            var accurateReportingOptions = accuratePreset.reportingOptions.union([
                .alternativeTranscriptions
            ])
            if dictationPreviewTranscriber == nil {
                accurateReportingOptions.insert(.volatileResults)
                if language.prefersIncrementalDictationPreview {
                    accurateReportingOptions.insert(.fastResults)
                }
            }
            let accurateTranscriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: accuratePreset.transcriptionOptions,
                reportingOptions: accurateReportingOptions,
                attributeOptions: accuratePreset.attributeOptions.union([
                    .audioTimeRange,
                    .transcriptionConfidence
                ])
            )
            var transcriptionModules: [any SpeechModule] = [accurateTranscriber]
            if let dictationPreviewTranscriber {
                transcriptionModules.append(dictationPreviewTranscriber)
            }
            guard await AssetInventory.status(forModules: transcriptionModules) == .installed else {
                throw TranscriptionError.modelNotInstalled(language.name)
            }
            _ = try await AssetInventory.reserve(locale: locale)

            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0,
                  let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: transcriptionModules,
                    considering: inputFormat
                  ),
                  let converter = AudioConverterBox(inputFormat: inputFormat, outputFormat: analysisFormat) else {
                throw TranscriptionError.audioFormatUnavailable
            }
            if recordingSink == nil, let recordingURL {
                recordingSink = try AudioRecordingSink(
                    url: recordingURL,
                    inputFormat: analysisFormat
                )
            }

            // Keep several seconds of converted audio during a short model
            // stall. A 64-buffer window can discard speech too quickly and
            // create language-independent omissions at boundaries.
            let streamAndContinuation = AsyncStream.makeStream(
                of: AnalyzerInput.self,
                bufferingPolicy: .bufferingNewest(256)
            )
            inputContinuation = streamAndContinuation.continuation

            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(currentContextualStrings.prefix(50))
            let analyzer = SpeechAnalyzer(
                modules: transcriptionModules,
                options: .init(priority: .userInitiated, modelRetention: .lingering)
            )
            self.analyzer = analyzer
            try await analyzer.setContext(context)
            try await analyzer.prepareToAnalyze(in: analysisFormat)

            resultsTask = Task { [weak self] in
                do {
                    for try await result in accurateTranscriber.results {
                        guard !Task.isCancelled else { break }
                        // In Chinese/Japanese fast mode, DictationTranscriber
                        // owns both provisional and confirmed captions. Keep
                        // draining the accurate stream so its module cannot
                        // back-pressure SpeechAnalyzer, but do not emit a late
                        // duplicate of an already confirmed fast caption.
                        guard self?.confirmsFromFastDictation != true else {
                            continue
                        }
                        let attributedText = result.text
                        let text = String(attributedText.characters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let confidence = Self.meanConfidence(in: attributedText)
                        let alternatives = result.alternatives.map {
                            String($0.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                        let seconds = CMTimeGetSeconds(result.range.start)
                        let relativeTimestamp = seconds.isFinite ? max(0, seconds) : 0
                        let timestamp = (self?.timelineOffset ?? 0) + relativeTimestamp
                        let endSeconds = CMTimeGetSeconds(CMTimeRangeGetEnd(result.range))
                        let relativeEndTimestamp = endSeconds.isFinite
                            ? max(relativeTimestamp, endSeconds)
                            : relativeTimestamp
                        let endTimestamp = (self?.timelineOffset ?? 0) + relativeEndTimestamp
                        self?.lastEmittedTimestamp = max(
                            self?.lastEmittedTimestamp ?? 0,
                            endTimestamp
                        )
                        guard result.isFinal else {
                            self?.emitPreview(
                                text,
                                range: result.range,
                                confidence: confidence,
                                alternatives: alternatives
                            )
                            continue
                        }
                        let remainingPreview = self?.discardPendingPreview(
                            finalizedThrough: relativeEndTimestamp,
                            matching: text
                        )
                        self?.delayedCaptionFlushTask?.cancel()
                        self?.delayedCaptionFlushTask = nil
                        let updates = self?.captionSegmenter.appendFinalPhrase(
                            text,
                            timestamp: timestamp,
                            endTimestamp: endTimestamp,
                            confidence: confidence,
                            alternatives: alternatives
                        ) ?? []
                        updates.forEach { self?.onUpdate?($0) }
                        if !updates.isEmpty, let remainingPreview {
                            self?.publishPreviewSnapshot(remainingPreview)
                        }
                        self?.schedulePendingCaptionConfirmationIfNeeded()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.reportRuntimeFailure(
                        String(localized: "Speech recognition stopped: \(error.localizedDescription)")
                    )
                }
            }

            if let dictationPreviewTranscriber {
                previewResultsTask = Task { [weak self] in
                    do {
                        for try await result in dictationPreviewTranscriber.results {
                            guard !Task.isCancelled, let self else { break }
                            let text = String(result.text.characters)
                            if result.isFinal, self.confirmsFromFastDictation {
                                self.confirmFastDictationCaption(
                                    text,
                                    range: result.range
                                )
                            } else {
                                self.emitPreview(
                                    text,
                                    range: result.range,
                                    isFinal: result.isFinal
                                )
                            }
                        }
                    } catch {
                        // Fall back to the accurate stream if the low-latency
                        // module becomes unavailable. It is already being
                        // drained above and can resume emitting future results.
                        self?.confirmsFromFastDictation = false
                    }
                }
            }

            let continuation = streamAndContinuation.continuation
            inputNode.installTap(
                onBus: 0,
                bufferSize: 1_024,
                format: inputFormat,
                block: AudioInputTapBridge.makeHandler(
                    converter: converter,
                    continuation: continuation,
                    recordingSink: recordingSink
                )
            )
            tapInstalled = true

            engine.prepare()
            try engine.start()
            analysisTask = Task {
                do {
                    try await analyzer.start(inputSequence: streamAndContinuation.stream)
                } catch {
                    guard !Task.isCancelled else { return }
                    self.reportRuntimeFailure(
                        String(localized: "Speech analyzer error: \(error.localizedDescription)")
                    )
                }
            }
            isRunning = true
            isPaused = false
        } catch {
            await cleanUpAfterFailedStart(preserveRecording: preservingTimeline)
            if preservingTimeline {
                // Keep the paused pipeline recoverable. A transient route or
                // activation failure should be retryable from the same button.
                routeRequiresRestart = true
                isPaused = true
            }
            throw error
        }
    }

    /// Preview modules share one replaceable path. The controller may produce a
    /// throttled rough translation, but never persists these non-final updates.
    private func emitPreview(
        _ rawText: String,
        range: CMTimeRange,
        isFinal: Bool = false,
        confidence: Double? = nil,
        alternatives: [String] = []
    ) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let seconds = CMTimeGetSeconds(range.start)
        let relativeTimestamp = seconds.isFinite ? max(0, seconds) : 0
        let endSeconds = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
        let relativeEndTimestamp = endSeconds.isFinite
            ? max(relativeTimestamp, endSeconds)
            : relativeTimestamp
        // A second preview module may finish an older revision after the
        // accurate transcriber has already finalized the same audio. Never let
        // that stale callback recreate a gray row Apple says should be cleared.
        guard accurateFinalizedThrough == 0
                || relativeEndTimestamp > accurateFinalizedThrough + 0.01 else {
            return
        }
        lastEmittedTimestamp = max(
            lastEmittedTimestamp,
            timelineOffset + relativeEndTimestamp
        )
        guard previewAssembler.append(
            text,
            timestamp: relativeTimestamp,
            endTimestamp: relativeEndTimestamp,
            isFinal: isFinal
        ) != nil else {
            return
        }
        for finalization in recentAccurateFinalizations
        where relativeTimestamp <= finalization.endTimestamp + 0.40 {
            previewAssembler.reconcileFinalizedText(
                finalization.text,
                through: finalization.endTimestamp
            )
        }
        guard let snapshot = previewAssembler.snapshot else { return }
        publishPreviewSnapshot(
            snapshot,
            confidence: confidence,
            alternatives: alternatives
        )
    }

    /// Chinese and Japanese fast mode promotes a DictationTranscriber final
    /// range immediately. It still passes through the language-aware segmenter
    /// so a single unusually long callback is divided into readable captions,
    /// but it never waits for the long-form accurate stream or its quiet timer.
    private func confirmFastDictationCaption(
        _ rawText: String,
        range: CMTimeRange
    ) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let seconds = CMTimeGetSeconds(range.start)
        let relativeTimestamp = seconds.isFinite ? max(0, seconds) : 0
        let endSeconds = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
        let relativeEndTimestamp = endSeconds.isFinite
            ? max(relativeTimestamp, endSeconds)
            : relativeTimestamp
        let timestamp = timelineOffset + relativeTimestamp
        let endTimestamp = timelineOffset + relativeEndTimestamp
        lastEmittedTimestamp = max(lastEmittedTimestamp, endTimestamp)

        let remainingPreview = discardPendingPreview(
            finalizedThrough: relativeEndTimestamp,
            matching: text,
            // This final and the next preview come from the same ordered
            // Dictation stream. Their audio ranges may overlap slightly; the
            // cross-stream watermark would otherwise swallow the next word.
            protectsAgainstStaleCrossStreamResults: false
        )
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = nil

        var updates = captionSegmenter.appendFinalPhrase(
            text,
            timestamp: timestamp,
            endTimestamp: endTimestamp
        )
        if let trailingUpdate = captionSegmenter.flushPendingIfNeeded() {
            updates.append(trailingUpdate)
        }
        updates.forEach { onUpdate?($0) }
        if let remainingPreview {
            publishPreviewSnapshot(remainingPreview)
        }
    }

    private func publishPreviewSnapshot(
        _ snapshot: ProvisionalTranscriptAssembler.Snapshot,
        confidence: Double? = nil,
        alternatives: [String] = []
    ) {
        let timestamp = timelineOffset + snapshot.timestamp
        if let update = provisionalCaptionStabilizer.append(
            snapshot.text,
            timestamp: timestamp,
            confidence: confidence,
            alternatives: alternatives
        ) {
            enqueuePreview(captionSegmenter.includingPendingPrefix(in: update))
        }
    }

    /// Speech hypotheses can arrive faster than SwiftUI can lay out and animate
    /// them. Keep the first update immediate, then coalesce revisions to roughly
    /// one display refresh every 80ms. Recognition continues at full speed and
    /// the newest hypothesis always wins.
    private func enqueuePreview(_ update: TranscriptionUpdate) {
        pendingPreviewUpdate = update
        guard previewDeliveryTask == nil else { return }
        deliverPendingPreview()

        let deliveryID = UUID()
        previewDeliveryID = deliveryID
        previewDeliveryTask = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(80))
                    guard let self else { return }
                    guard self.pendingPreviewUpdate != nil else { break }
                    self.deliverPendingPreview()
                }
            } catch {
                // Cancellation is the normal path when a final result arrives.
            }
            guard let self, self.previewDeliveryID == deliveryID else { return }
            self.previewDeliveryID = nil
            self.previewDeliveryTask = nil
        }
    }

    private func deliverPendingPreview() {
        guard let update = pendingPreviewUpdate else { return }
        pendingPreviewUpdate = nil
        onUpdate?(update)
    }

    @discardableResult
    private func discardPendingPreview(
        finalizedThrough: TimeInterval? = nil,
        matching finalizedText: String? = nil,
        protectsAgainstStaleCrossStreamResults: Bool = true
    ) -> ProvisionalTranscriptAssembler.Snapshot? {
        let remainingSnapshot: ProvisionalTranscriptAssembler.Snapshot?
        if let finalizedThrough {
            if protectsAgainstStaleCrossStreamResults {
                accurateFinalizedThrough = max(accurateFinalizedThrough, finalizedThrough)
            }
            if protectsAgainstStaleCrossStreamResults, let finalizedText {
                recentAccurateFinalizations.append(
                    AccurateFinalization(
                        endTimestamp: finalizedThrough,
                        text: finalizedText
                    )
                )
                if recentAccurateFinalizations.count > 8 {
                    recentAccurateFinalizations.removeFirst(
                        recentAccurateFinalizations.count - 8
                    )
                }
            }
            remainingSnapshot = previewAssembler.advanceFinalizedThrough(
                finalizedThrough,
                matching: finalizedText
            )
        } else {
            previewAssembler.reset()
            remainingSnapshot = nil
        }
        pendingPreviewUpdate = nil
        previewDeliveryID = nil
        previewDeliveryTask?.cancel()
        previewDeliveryTask = nil
        provisionalCaptionStabilizer.reset()
        return remainingSnapshot
    }

    func pause() {
        guard isRunning, !isPaused else { return }
        engine.pause()
        isPaused = true
    }

    func resume() async throws {
        guard isPaused || routeRequiresRestart else { return }
        if routeRequiresRestart {
            guard let currentLanguage else {
                throw TranscriptionError.audioFormatUnavailable
            }
            let contextualStrings = currentContextualStrings
            timelineOffset = max(timelineOffset, lastEmittedTimestamp + 0.001)
            await abort(clearConfiguration: false)
            try await startPipeline(
                language: currentLanguage,
                contextualStrings: contextualStrings,
                preservingTimeline: true
            )
            return
        }
        guard isRunning else {
            throw TranscriptionError.audioSessionActivationFailed
        }
        try await AudioSessionBridge.activate()
        try engine.start()
        isPaused = false
    }

    func stop() async -> String? {
        guard isRunning else { return recordingSink?.failureDescription }
        engine.stop()
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = nil
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        inputContinuation?.finish()
        inputContinuation = nil

        if let analyzer {
            await finalize(analyzer, timeout: 3)
        }
        discardPendingPreview()
        emitPendingCaption()
        analysisTask?.cancel()
        resultsTask?.cancel()
        previewResultsTask?.cancel()
        analysisTask = nil
        resultsTask = nil
        previewResultsTask = nil
        analyzer = nil
        let recordingFailure = recordingSink?.failureDescription
        recordingSink = nil
        recordingURL = nil
        isRunning = false
        isPaused = false
        currentLanguage = nil
        currentContextualStrings.removeAll(keepingCapacity: false)
        routeRequiresRestart = false
        await AudioSessionBridge.deactivate()
        return recordingFailure
    }

    /// Finalization normally emits the last partial sentence, but system speech
    /// services can occasionally stop responding during a route/asset failure.
    /// Never leave the conversation stuck on “Ending…” indefinitely.
    private func finalize(_ analyzer: SpeechAnalyzer, timeout: TimeInterval) async {
        var finished = false
        let finalizationTask = Task {
            try? await analyzer.finalizeAndFinishThroughEndOfInput()
            finished = true
        }
        let deadline = Date.now.addingTimeInterval(timeout)
        while !finished, Date.now < deadline {
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                break
            }
        }
        if finished {
            // Give the results sequence one turn to deliver the finalized text.
            await Task.yield()
        } else {
            finalizationTask.cancel()
        }
    }

    /// Immediately tears down a failed pipeline without waiting for an analyzer
    /// that may no longer be able to finalize.
    func abort() async {
        await abort(clearConfiguration: true)
    }

    private func abort(clearConfiguration: Bool) async {
        discardPendingPreview()
        emitPendingCaption()
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = nil
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        inputContinuation?.finish()
        inputContinuation = nil
        analysisTask?.cancel()
        resultsTask?.cancel()
        previewResultsTask?.cancel()
        analysisTask = nil
        resultsTask = nil
        previewResultsTask = nil
        analyzer = nil
        isRunning = false
        isPaused = false
        if clearConfiguration {
            currentLanguage = nil
            currentContextualStrings.removeAll(keepingCapacity: false)
            routeRequiresRestart = false
            recordingSink = nil
            recordingURL = nil
        }
        await AudioSessionBridge.deactivate()
    }

    private func cleanUpAfterFailedStart(preserveRecording: Bool) async {
        captionSegmenter.reset()
        discardPendingPreview()
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = nil
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        inputContinuation?.finish()
        inputContinuation = nil
        analysisTask?.cancel()
        resultsTask?.cancel()
        previewResultsTask?.cancel()
        analysisTask = nil
        resultsTask = nil
        previewResultsTask = nil
        analyzer = nil
        if !preserveRecording {
            recordingSink = nil
        }
        isRunning = false
        isPaused = false
        await AudioSessionBridge.deactivate()
    }

    private func reportRuntimeFailure(_ message: String) {
        guard !runtimeFailureReported else { return }
        runtimeFailureReported = true
        onFailure?(message)
    }

    private func emitPendingCaption() {
        guard let update = captionSegmenter.flush() else { return }
        lastEmittedTimestamp = max(lastEmittedTimestamp, update.timestamp)
        onUpdate?(update)
    }

    private func schedulePendingCaptionConfirmationIfNeeded() {
        guard let grace = captionSegmenter.pendingConfirmationGrace else { return }
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  let update = self.captionSegmenter.flushPendingIfNeeded() else {
                return
            }
            self.lastEmittedTimestamp = max(self.lastEmittedTimestamp, update.timestamp)
            self.onUpdate?(update)
            // The accurate line replaces the controller's single provisional
            // slot. Re-publish any faster preview range that is already ahead
            // so the next Japanese/Chinese line never disappears while waiting
            // for another recognizer callback.
            if let snapshot = self.previewAssembler.snapshot {
                self.provisionalCaptionStabilizer.reset()
                self.publishPreviewSnapshot(snapshot)
            }
        }
    }

    private static func meanConfidence(in text: AttributedString) -> Double? {
        let values = text.runs.compactMap { run in
            run.transcriptionConfidence
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    private func observeAudioSession() {
        notificationTasks.append(Task { [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.interruptionNotification
            ) {
                guard let self,
                      let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { continue }
                switch type {
                case .began:
                    if self.isRunning { self.pause() }
                    self.onInterruption?(
                        true,
                        String(localized: "Audio was interrupted by a call, Siri, or another app.")
                    )
                case .ended:
                    self.onInterruption?(
                        false,
                        String(localized: "The interruption ended. Tap Start to resume.")
                    )
                @unknown default:
                    break
                }
            }
        })
        notificationTasks.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: AVAudioSession.routeChangeNotification
            ) {
                guard let self else { continue }
                guard self.isRunning else { continue }
                self.routeRequiresRestart = true
                self.pause()
                self.onInterruption?(
                    true,
                    String(localized: "Audio input changed. Tap Start to reconnect.")
                )
            }
        })
    }

}

enum TranscriptionError: LocalizedError {
    case unsupportedLocale(String)
    case modelNotInstalled(String)
    case audioFormatUnavailable
    case audioSessionActivationFailed

    var errorDescription: String? {
        switch self {
        case .unsupportedLocale(let language):
            String(localized: "Speech recognition is not supported for \(language)")
        case .modelNotInstalled(let language):
            String(localized: "Download the \(language) speech model first")
        case .audioFormatUnavailable:
            String(localized: "A compatible microphone audio format could not be created")
        case .audioSessionActivationFailed:
            String(localized: "The microphone audio session could not be activated")
        }
    }
}
#endif
