@preconcurrency import AVFoundation
import CoreMedia
import Foundation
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

/// SpeechTranscriber finalizes acoustically convenient phrases, which can be as
/// short as one or two words. Keep that low-latency behavior internally, then
/// combine adjacent final phrases into captions that better match how people
/// read a sentence. This is deliberately text- and timing-based: it never
/// changes the recognizer's wording or invents punctuation.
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

    private static let pauseBoundary: TimeInterval = 0.85
    // The earlier 14-second / 42-word caps split normal broadcast sentences
    // such as "...what is the world of / work they will step into?". A caption
    // may now grow to a full spoken sentence before a safety cap applies.
    private static let maximumCaptionDuration: TimeInterval = 20
    private static let maximumEstimatedWordCount = 75
    /// Hold recognizer-provided terminal punctuation briefly. This is enough to
    /// catch "offload the data. / analysis to..." without meaningfully delaying
    /// a real completed sentence.
    static let terminalConfirmationGrace: Duration = .milliseconds(750)
    private static let terminalCharacters: Set<Character> = [".", "!", "?", "。", "！", "？"]
    private static let closingCharacters: Set<Character> = ["\"", "'", "”", "’", ")", "]", "}", "》", "〉", "】"]

    private var pending: PendingCaption?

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
        let fragments = Self.sentenceFragments(in: phrase)
        let totalWeight = max(1, fragments.reduce(0) { $0 + $1.count })
        let duration = max(
            endTimestamp - timestamp,
            0.001 * Double(fragments.count)
        )
        var offset = 0
        var updates: [TranscriptionUpdate] = []
        for fragment in fragments {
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
                    // Punctuation between fragments from the same recognizer
                    // result is internally consistent; it is safe to honor it
                    // immediately instead of treating "And" as a continuation.
                    forceTerminalFlush: fragments.count > 1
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
            let hasNaturalPause = timestamp - pending.endTimestamp >= Self.pauseBoundary
            let hasTerminal = Self.endsSentence(pending.text)
            if hasNaturalPause || (hasTerminal && !Self.shouldContinue(after: pending, with: phrase)),
               let update = flush() {
                updates.append(update)
            }
        }

        if pending == nil {
            pending = PendingCaption(
                timestamp: timestamp,
                endTimestamp: max(timestamp, endTimestamp),
                text: phrase,
                estimatedWordCount: Self.estimatedWordCount(in: phrase),
                confidenceTotal: (confidence ?? 0) * Double(max(1, phrase.count)),
                confidenceWeight: confidence == nil ? 0 : max(1, phrase.count),
                alternatives: Self.cleanedAlternatives(alternatives, excluding: phrase)
            )
        } else if var current = pending {
            let previousText = current.text
            let wasTerminalContinuation = Self.endsSentence(current.text)
                && Self.shouldContinue(after: current, with: phrase)
            if wasTerminalContinuation {
                current.text = Self.removingTerminalPunctuation(from: current.text)
            }
            current.text = Self.join(current.text, phrase)
            current.endTimestamp = max(current.endTimestamp, endTimestamp)
            current.estimatedWordCount += Self.estimatedWordCount(in: phrase)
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
                appendedAlternatives: alternatives
            )
            pending = current
        }

        guard let pending else { return updates }
        if forceTerminalFlush
            || Self.isStandaloneAcknowledgement(pending.text)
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
        return Self.endsSentence(pending.text) && !Self.isStandaloneAcknowledgement(pending.text)
    }

    mutating func flushTerminalIfNeeded() -> TranscriptionUpdate? {
        guard hasTerminalAwaitingConfirmation else { return nil }
        return flush()
    }

    mutating func reset() {
        pending = nil
    }

    private static func endsSentence(_ text: String) -> Bool {
        guard let lastMeaningfulCharacter = text.reversed().first(where: {
            !$0.isWhitespace && !closingCharacters.contains($0)
        }) else {
            return false
        }
        return terminalCharacters.contains(lastMeaningfulCharacter)
    }

    private static func shouldContinue(after caption: PendingCaption, with nextPhrase: String) -> Bool {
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
        appendedAlternatives: [String]
    ) -> [String] {
        let existingCandidates = [existingText] + existingAlternatives
        let appendedCandidates = [appendedText] + cleanedAlternatives(
            appendedAlternatives,
            excluding: appendedText
        )
        let combined = (0..<min(3, max(existingCandidates.count, appendedCandidates.count))).map { index in
            join(
                existingCandidates[min(index, existingCandidates.count - 1)],
                appendedCandidates[min(index, appendedCandidates.count - 1)]
            )
        }
        return cleanedAlternatives(combined, excluding: join(existingText, appendedText))
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func sentenceFragments(in text: String) -> [String] {
        let characters = Array(text)
        var fragments: [String] = []
        var start = 0
        var index = 0

        while index < characters.count {
            let character = characters[index]
            guard terminalCharacters.contains(character) else {
                index += 1
                continue
            }

            var boundaryEnd = index + 1
            while boundaryEnd < characters.count,
                  closingCharacters.contains(characters[boundaryEnd]) {
                boundaryEnd += 1
            }

            var next = boundaryEnd
            while next < characters.count, characters[next].isWhitespace {
                next += 1
            }
            let hasWhitespaceBoundary = next > boundaryEnd
            let shouldSplit: Bool
            if character == "。" || character == "！" || character == "？" {
                shouldSplit = true
            } else if next == characters.count {
                shouldSplit = true
            } else {
                // Requiring whitespace plus an uppercase next word avoids
                // treating abbreviations such as "e.g." as sentence ends.
                shouldSplit = hasWhitespaceBoundary && characters[next].isUppercase
            }

            if shouldSplit {
                let fragment = String(characters[start..<boundaryEnd])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !fragment.isEmpty { fragments.append(fragment) }
                start = next
                index = next
            } else {
                index += 1
            }
        }

        let remainder = String(characters[start...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !remainder.isEmpty { fragments.append(remainder) }
        return fragments.isEmpty ? [text] : fragments
    }

    private static func estimatedWordCount(in text: String) -> Int {
        let spacedWords = text.split(whereSeparator: \.isWhitespace).count
        guard spacedWords <= 1 else { return spacedWords }
        let hanCharacterCount = text.unicodeScalars.reduce(into: 0) { count, scalar in
            switch scalar.value {
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                count += 1
            default:
                break
            }
        }
        return max(spacedWords, hanCharacterCount / 2)
    }

    private static func join(_ lhs: String, _ rhs: String) -> String {
        guard let last = lhs.last, let first = rhs.first else { return lhs + rhs }
        let leftNeedsSpace = last.isASCII
            && (last.isLetter || last.isNumber || [",", ";", ":", ".", "!", "?"].contains(last))
        let rightStartsWord = first.isASCII && (first.isLetter || first.isNumber)
        return leftNeedsSpace && rightStartsWord
            ? "\(lhs) \(rhs)"
            : lhs + rhs
    }
}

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
        continuation: AsyncStream<AnalyzerInput>.Continuation
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            guard let converted = converter.convert(buffer) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
    }
}

@MainActor
final class AudioTranscriptionService {
    var onUpdate: ((TranscriptionUpdate) -> Void)?
    var onInterruption: ((Bool, String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var inputContinuation: AsyncStream<AnalyzerInput>.Continuation?
    private var analysisTask: Task<Void, Never>?
    private var resultsTask: Task<Void, Never>?
    private var delayedCaptionFlushTask: Task<Void, Never>?
    private var notificationTasks: [Task<Void, Never>] = []
    private var tapInstalled = false
    private var currentLanguage: LanguageOption?
    private var currentContextualStrings: [String] = []
    private var routeRequiresRestart = false
    private var runtimeFailureReported = false
    private var timelineOffset: TimeInterval = 0
    private var lastEmittedTimestamp: TimeInterval = 0
    private var captionSegmenter = StableCaptionSegmenter()
    private(set) var isRunning = false
    private(set) var isPaused = false

    init() {
        observeAudioSession()
    }

    deinit {
        notificationTasks.forEach { $0.cancel() }
    }

    func start(language: LanguageOption, contextualStrings: [String]) async throws {
        guard !isRunning else { return }

        currentLanguage = language
        currentContextualStrings = contextualStrings
        timelineOffset = 0
        lastEmittedTimestamp = 0
        captionSegmenter.reset()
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
        runtimeFailureReported = false
        routeRequiresRestart = false

        try await AudioSessionBridge.configureAndActivate()

        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
                throw TranscriptionError.unsupportedLocale(language.name)
            }
            // Keep volatile output for live captions, but do not ask the speech
            // engine for its fastest (and least settled) interpretation. The
            // alternatives and confidence metadata let us diagnose and improve
            // uncertain final captions without guessing at the source text.
            let progressivePreset = SpeechTranscriber.Preset.progressiveTranscription
            let transcriber = SpeechTranscriber(
                locale: locale,
                transcriptionOptions: progressivePreset.transcriptionOptions,
                reportingOptions: progressivePreset.reportingOptions
                    .subtracting([.fastResults])
                    .union([.alternativeTranscriptions]),
                attributeOptions: progressivePreset.attributeOptions.union([
                    .audioTimeRange,
                    .transcriptionConfidence
                ])
            )
            guard await AssetInventory.status(forModules: [transcriber]) == .installed else {
                throw TranscriptionError.modelNotInstalled(language.name)
            }
            _ = try await AssetInventory.reserve(locale: locale)

            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0,
                  let analysisFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                    compatibleWith: [transcriber],
                    considering: inputFormat
                  ),
                  let converter = AudioConverterBox(inputFormat: inputFormat, outputFormat: analysisFormat) else {
                throw TranscriptionError.audioFormatUnavailable
            }

            // Bound backpressure so an analyzer failure can never turn the audio
            // tap into an unbounded in-memory recording.
            let streamAndContinuation = AsyncStream.makeStream(
                of: AnalyzerInput.self,
                bufferingPolicy: .bufferingNewest(64)
            )
            inputContinuation = streamAndContinuation.continuation

            let context = AnalysisContext()
            context.contextualStrings[.general] = Array(currentContextualStrings.prefix(50))
            let analyzer = SpeechAnalyzer(
                modules: [transcriber],
                options: .init(priority: .userInitiated, modelRetention: .lingering)
            )
            self.analyzer = analyzer
            try await analyzer.setContext(context)
            try await analyzer.prepareToAnalyze(in: analysisFormat)

            resultsTask = Task { [weak self] in
                do {
                    for try await result in transcriber.results {
                        guard !Task.isCancelled else { break }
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
                        if result.isFinal {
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
                            self?.scheduleTerminalConfirmationIfNeeded()
                        } else {
                            self?.onUpdate?(
                                TranscriptionUpdate(
                                    segmentKey: Int64((timestamp * 1_000).rounded()),
                                    timestamp: timestamp,
                                    text: text,
                                    isFinal: false,
                                    confidence: confidence,
                                    alternatives: alternatives
                                )
                            )
                        }
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.reportRuntimeFailure(
                        String(localized: "Speech recognition stopped: \(error.localizedDescription)")
                    )
                }
            }

            let continuation = streamAndContinuation.continuation
            inputNode.installTap(
                onBus: 0,
                bufferSize: 2_048,
                format: inputFormat,
                block: AudioInputTapBridge.makeHandler(
                    converter: converter,
                    continuation: continuation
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
            await cleanUpAfterFailedStart()
            if preservingTimeline {
                // Keep the paused pipeline recoverable. A transient route or
                // activation failure should be retryable from the same button.
                routeRequiresRestart = true
                isPaused = true
            }
            throw error
        }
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

    func stop() async {
        guard isRunning else { return }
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
        emitPendingCaption()
        analysisTask?.cancel()
        resultsTask?.cancel()
        analysisTask = nil
        resultsTask = nil
        analyzer = nil
        isRunning = false
        isPaused = false
        currentLanguage = nil
        currentContextualStrings.removeAll(keepingCapacity: false)
        routeRequiresRestart = false
        await AudioSessionBridge.deactivate()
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
        analysisTask = nil
        resultsTask = nil
        analyzer = nil
        isRunning = false
        isPaused = false
        if clearConfiguration {
            currentLanguage = nil
            currentContextualStrings.removeAll(keepingCapacity: false)
            routeRequiresRestart = false
        }
        await AudioSessionBridge.deactivate()
    }

    private func cleanUpAfterFailedStart() async {
        captionSegmenter.reset()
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
        analysisTask = nil
        resultsTask = nil
        analyzer = nil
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

    private func scheduleTerminalConfirmationIfNeeded() {
        guard captionSegmenter.hasTerminalAwaitingConfirmation else { return }
        delayedCaptionFlushTask?.cancel()
        delayedCaptionFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: StableCaptionSegmenter.terminalConfirmationGrace)
            } catch {
                return
            }
            guard let self, !Task.isCancelled,
                  let update = self.captionSegmenter.flushTerminalIfNeeded() else {
                return
            }
            self.lastEmittedTimestamp = max(self.lastEmittedTimestamp, update.timestamp)
            self.onUpdate?(update)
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
