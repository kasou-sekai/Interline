import Foundation
import Observation
import SwiftData
@preconcurrency import Translation
import UIKit

enum LiveSessionState: Equatable {
    case idle
    case starting
    case listening
    case paused
    case ending
}

private struct TranslationJob {
    let sessionID: UUID
    let captionID: UUID
    let source: String
    let isSourceStable: Bool
    let recognitionQuality: RecognitionQuality
    let confirmedTerms: [String]
}

/// Live recognition can revise a sentence much faster than TranslationSession
/// can usefully translate it. Start quickly, then cap provisional work at a
/// steady cadence while always translating the newest visible hypothesis.
nonisolated struct ProvisionalTranslationPolicy: Sendable {
    static let initialDelayMilliseconds: Int64 = 180
    static let cadenceMilliseconds: Int64 = 450

    static func isReady(_ text: String) -> Bool {
        text.lazy.filter { $0.isLetter || $0.isNumber }.prefix(2).count >= 2
    }

    static func delayMilliseconds(lastEnqueue: Date?, now: Date) -> Int64 {
        guard let lastEnqueue else { return initialDelayMilliseconds }
        let elapsed = max(0, now.timeIntervalSince(lastEnqueue) * 1_000)
        return max(0, cadenceMilliseconds - Int64(elapsed.rounded(.down)))
    }
}

nonisolated enum AIRefinementQueuePolicy {
    static let cleanupThreshold = 12
    static let retainedSentenceCount = 3

    static func removalCount(
        pendingSentenceCount: Int,
        incomingSentenceCount: Int
    ) -> Int {
        let total = pendingSentenceCount + incomingSentenceCount
        guard total >= cleanupThreshold else { return 0 }
        return max(0, total - retainedSentenceCount)
    }
}

private struct RefinementCaptionJob {
    let captionID: UUID
    let source: String
    /// Kept locally only as a safe fallback; never included in the AI prompt.
    let fallbackDraft: String
    let alternatives: [String]
}

private struct RefinementJob {
    let sessionID: UUID
    let captions: [RefinementCaptionJob]
    let sourceLanguage: LanguageOption
    let targetLanguage: LanguageOption
    let glossary: String
    let contextCount: Int
    let isPeriodicBatch: Bool
}

/// The speech engine's metadata is deliberately kept out of persisted captions:
/// it helps decide whether to spend extra local compute, but never replaces the
/// source text a person sees or exports.
private struct RecognitionQuality: Sendable {
    let confidence: Double?
    let alternatives: [String]

    static let unknown = RecognitionQuality(confidence: nil, alternatives: [])

    func isUncertain(below threshold: Double) -> Bool {
        guard let confidence else { return !alternatives.isEmpty }
        return confidence < threshold
            || (confidence < min(0.92, threshold + 0.12) && !alternatives.isEmpty)
    }
}

/// Learns only repeated, high-confidence names and acronyms in the current
/// session. This is intentionally not a domain glossary: an incorrect one-off
/// recognition can never become a term merely because it was capitalized.
nonisolated struct SessionTermMemory: Sendable {
    private var sightings: [String: Int] = [:]
    private var spellings: [String: String] = [:]
    private var confirmedKeys: Set<String> = []
    private(set) var confirmedTerms: [String] = []

    mutating func observe(text: String, confidence: Double?) -> Bool {
        guard (confidence ?? 0) >= 0.85 else { return false }
        var changed = false
        for term in Self.candidates(in: text) {
            let key = term.lowercased()
            sightings[key, default: 0] += 1
            spellings[key] = spellings[key] ?? term
            guard sightings[key, default: 0] >= 2,
                  confirmedKeys.insert(key).inserted,
                  let spelling = spellings[key] else {
                continue
            }
            confirmedTerms.append(spelling)
            changed = true
            if confirmedTerms.count > 24 {
                let removed = confirmedTerms.removeFirst()
                confirmedKeys.remove(removed.lowercased())
            }
        }
        return changed
    }

    nonisolated static func candidates(in text: String) -> [String] {
        let stopWords: Set<String> = [
            "a", "an", "and", "but", "for", "from", "he", "i", "if", "in", "it",
            "of", "on", "or", "she", "that", "the", "they", "this", "to", "we", "you"
        ]
        let words = text.split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        var result: [String] = []
        var titleRun: [String] = []

        func flushTitleRun() {
            if titleRun.count >= 2 {
                result.append(titleRun.joined(separator: " "))
            }
            titleRun.removeAll(keepingCapacity: true)
        }

        for word in words {
            let lower = word.lowercased()
            let isAcronym = word.count >= 2 && word.allSatisfy { $0.isUppercase || $0.isNumber }
            let isTitleCase = word.first?.isUppercase == true
                && word.dropFirst().contains(where: { $0.isLowercase })
                && !stopWords.contains(lower)
            let isCamelCase = word.dropFirst().contains(where: { $0.isUppercase })

            if isTitleCase {
                titleRun.append(word)
            } else {
                flushTitleRun()
            }
            if isAcronym || isCamelCase {
                result.append(word)
            }
        }
        flushTitleRun()
        return Array(Set(result)).sorted()
    }
}

@MainActor
@Observable
final class LiveSessionController {
    var sourceLanguage: LanguageOption = .english
    var targetLanguage: LanguageOption = .simplifiedChinese
    var glossary = ""
    var state: LiveSessionState = .idle
    var captions: [LiveCaption] = []
    var elapsed: TimeInterval = 0
    var notice: String?
    var errorMessage: String?
    var archivedCaptionCount = 0
    private(set) var aiRefinementPolicy = AIRefinementPolicy(level: 75)

    private let transcription = AudioTranscriptionService()
    private let refiner = ContextualTranslationRefiner()
    private let summarizer = ConversationSummarizer()
    private var translationQueue: [TranslationJob] = []
    private var translationSignalContinuation: AsyncStream<Void>.Continuation?
    private var translationLoopID: UUID?
    private var activeTranslationJob: TranslationJob?
    private var provisionalTranslationTask: Task<Void, Never>?
    private var lastProvisionalTranslationEnqueue: Date?
    private var refinementQueue: [RefinementJob] = []
    private var activeRefinementJob: RefinementJob?
    private var isRefining = false
    private var provisionalCaptionID: UUID?
    private var provisionalCaptionIDs: [UUID] = []
    private var recentFinalSegmentKeys: [Int64] = []
    private var timerTask: Task<Void, Never>?
    private var listeningStartedAt: Date?
    private var accumulatedListeningDuration: TimeInterval = 0
    private var sessionRecord: SessionRecord?
    private var savedCaptions: [UUID: CaptionRecord] = [:]
    private var modelContext: ModelContext?
    private var nextOrder = 0
    private let maximumLiveCaptions = 500
    private let maximumTranslationBacklog = 200
    private let maximumProvisionalTranslationBacklog = 8
    private var abandonedSessionIDs: Set<UUID> = []
    private var recognitionQualityByCaption: [UUID: RecognitionQuality] = [:]
    private var sessionTerms = SessionTermMemory()
    private var stableCaptionsSinceRefinement = 0
    private var wordsSinceRefinement = 0
    private var pendingPeriodicCaptionIDs: [UUID] = []
    private var hasShownCriticalThermalNotice = false

    init() {
        transcription.onUpdate = { [weak self] update in
            self?.receive(update)
        }
        transcription.onInterruption = { [weak self] interrupted, message in
            guard let self else { return }
            self.notice = message
            if interrupted, self.state == .listening {
                self.finishListeningInterval()
                self.state = .paused
            }
        }
        transcription.onFailure = { [weak self] message in
            Task { [weak self] in
                await self?.handleTranscriptionFailure(message)
            }
        }
    }

    var isActive: Bool {
        state != .idle
    }

    func configureAIRefinement(level: Int) {
        let policy = AIRefinementPolicy(level: level)
        guard aiRefinementPolicy != policy else { return }
        let wasEnabled = aiRefinementPolicy.isEnabled
        aiRefinementPolicy = policy
        stableCaptionsSinceRefinement = 0
        wordsSinceRefinement = 0
        pendingPeriodicCaptionIDs.removeAll(keepingCapacity: true)
        hasShownCriticalThermalNotice = false
        guard wasEnabled, !policy.isEnabled else { return }

        let pendingIDs = Set(refinementQueue.flatMap { $0.captions.map(\.captionID) })
        refinementQueue.removeAll(keepingCapacity: true)
        for id in pendingIDs {
            markAIRefinementDisabled(for: id)
        }
        for caption in captions where caption.translationState == .refining {
            markAIRefinementDisabled(for: caption.id)
        }
        notice = String(localized: "Context refinement is off. Draft translations will be retained.")
    }

    /// TranslationSession is scoped to the lifetime of the view hosting
    /// `.translationTask`. Keep the task alive here and never retain the session
    /// on the controller after that view disappears.
    func runTranslationSession(_ session: TranslationSession) async {
        let loopID = UUID()
        let signals = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        translationSignalContinuation?.finish()
        translationLoopID = loopID
        translationSignalContinuation = signals.continuation

        defer {
            signals.continuation.finish()
            if translationLoopID == loopID {
                translationLoopID = nil
                translationSignalContinuation = nil
            }
        }

        signals.continuation.yield(())
        for await _ in signals.stream {
            guard !Task.isCancelled, translationLoopID == loopID else { return }
            while !translationQueue.isEmpty,
                  !Task.isCancelled,
                  translationLoopID == loopID {
                do {
                    // Wait to prepare until work actually exists. Transient model
                    // failures stay in this task and retry instead of permanently
                    // leaving the queue without a consumer.
                    if !(await session.isReady) {
                        try await session.prepareTranslation()
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    notice = String(
                        localized: "Translation model is not ready. Retrying: \(error.localizedDescription)"
                    )
                    do {
                        try await Task.sleep(for: .seconds(2))
                    } catch {
                        return
                    }
                    continue
                }
                let job = translationQueue.removeFirst()
                activeTranslationJob = job
                let translated = await translate(job, using: session)
                activeTranslationJob = nil
                if !translated {
                    guard !abandonedSessionIDs.contains(job.sessionID) else {
                        releaseAbandonedSessionIfSafe(job.sessionID)
                        return
                    }
                    translationQueue.insert(job, at: 0)
                    return
                }
                releaseAbandonedSessionIfSafe(job.sessionID)
            }
        }
    }

    func start(in context: ModelContext, recordAudio: Bool = true) async {
        guard state == .idle, sourceLanguage != targetLanguage else { return }
        state = .starting
        errorMessage = nil
        notice = nil
        modelContext = context
        nextOrder = 0
        elapsed = 0
        listeningStartedAt = nil
        accumulatedListeningDuration = 0
        captions.removeAll(keepingCapacity: true)
        provisionalCaptionID = nil
        provisionalCaptionIDs.removeAll(keepingCapacity: true)
        recentFinalSegmentKeys.removeAll(keepingCapacity: true)
        cancelProvisionalTranslation(clearQueuedWork: true)
        archivedCaptionCount = 0
        savedCaptions.removeAll(keepingCapacity: true)
        recognitionQualityByCaption.removeAll(keepingCapacity: true)
        sessionTerms = SessionTermMemory()
        stableCaptionsSinceRefinement = 0
        wordsSinceRefinement = 0
        pendingPeriodicCaptionIDs.removeAll(keepingCapacity: true)

        let title = "\(sourceLanguage.shortName) → \(targetLanguage.shortName) · \(AppFormatters.sessionDate.string(from: .now))"
        let sessionID = UUID()
        let audioFilename = recordAudio ? AudioRecordingStore.filename(for: sessionID) : nil
        let record = SessionRecord(
            id: sessionID,
            title: title,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            glossaryText: glossary,
            audioFilename: audioFilename
        )
        context.insert(record)
        sessionRecord = record
        do {
            try context.save()
        } catch {
            context.rollback()
            sessionRecord = nil
            modelContext = nil
            state = .idle
            errorMessage = String(localized: "Unable to save conversation: \(error.localizedDescription)")
            return
        }

        do {
            let recordingURL = try recordAudio
                ? AudioRecordingStore.prepareURL(for: sessionID)
                : nil
            try await transcription.start(
                language: sourceLanguage,
                contextualStrings: glossaryTerms,
                recordingURL: recordingURL
            )
            state = .listening
            beginListeningInterval()
            startTimer()
        } catch {
            AudioRecordingStore.remove(filename: audioFilename)
            if let sessionRecord { context.delete(sessionRecord) }
            do {
                try context.save()
            } catch {
                context.rollback()
                notice = String(localized: "Unable to clean up the failed conversation: \(error.localizedDescription)")
            }
            sessionRecord = nil
            state = .idle
            errorMessage = error.localizedDescription
        }
    }

    func pause() {
        guard state == .listening else { return }
        transcription.pause()
        finishListeningInterval()
        state = .paused
    }

    func resume() async {
        guard state == .paused else { return }
        state = .starting
        do {
            try await transcription.resume()
            state = .listening
            beginListeningInterval()
            notice = nil
        } catch {
            state = .paused
            errorMessage = String(localized: "Unable to resume the microphone: \(error.localizedDescription)")
        }
    }

    func end() async {
        guard isActive, state != .ending else { return }
        finishListeningInterval()
        state = .ending
        cancelProvisionalTranslation(clearQueuedWork: true)
        timerTask?.cancel()
        timerTask = nil
        let recordingFailure = await transcription.stop()

        if let recordingFailure, let record = sessionRecord {
            AudioRecordingStore.remove(filename: record.audioFilename)
            record.audioFilename = nil
            errorMessage = String(
                localized: "Unable to save conversation audio: \(recordingFailure)"
            )
        }

        let sessionID = sessionRecord?.id
        let completedTranslations: Bool
        if let sessionID {
            completedTranslations = await waitForPendingWork(for: sessionID, timeout: 20)
        } else {
            completedTranslations = true
        }

        if let record = sessionRecord {
            record.endedAt = .now
            record.capturedDuration = accumulatedListeningDuration
            record.wasAIAvailable = record.captions.contains { $0.translationState == .refined }
            do {
                try modelContext?.save()
            } catch {
                errorMessage = String(localized: "Unable to save conversation: \(error.localizedDescription)")
            }

            let transcript = record.orderedCaptions.map {
                ConversationTranscriptItem(
                    source: $0.sourceText,
                    translation: $0.translatedText
                )
            }
            if let result = await summarizer.summarize(
                transcript,
                targetLanguage: record.targetLanguage
            ) {
                record.title = result.title
                record.summary = result.summary
                do {
                    try modelContext?.save()
                } catch {
                    errorMessage = String(localized: "Unable to save the conversation summary: \(error.localizedDescription)")
                }
            }
        }
        sessionRecord = nil
        provisionalCaptionID = nil
        provisionalCaptionIDs.removeAll(keepingCapacity: true)
        captions.removeAll { !$0.isSourceStable }
        state = .idle
        if errorMessage == nil {
            notice = completedTranslations
                ? String(localized: "Conversation saved")
                : String(localized: "Conversation saved. Some unfinished translations were marked as failed.")
        }
    }

    func swapLanguages() {
        guard state == .idle else { return }
        (sourceLanguage, targetLanguage) = (targetLanguage, sourceLanguage)
    }

    private var glossaryTerms: [String] {
        glossary.split(whereSeparator: { $0 == "\n" || $0 == "," || $0 == "，" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func effectiveGlossary(with confirmedTerms: [String]) -> String {
        let terms = glossaryTerms + confirmedTerms
        return Array(NSOrderedSet(array: terms)).compactMap { $0 as? String }.joined(separator: "\n")
    }

    private func shouldPauseRefinementForThermalState() -> Bool {
        switch ProcessInfo.processInfo.thermalState {
        case .critical:
            return true
        case .nominal, .fair, .serious:
            hasShownCriticalThermalNotice = false
            return false
        @unknown default:
            hasShownCriticalThermalNotice = false
            return false
        }
    }

    private func showCriticalThermalNoticeIfNeeded() {
        guard !hasShownCriticalThermalNotice else { return }
        hasShownCriticalThermalNotice = true
        notice = String(
            localized: "Device temperature is critical. AI refinement is paused; fast translations will continue."
        )
    }

    private func receive(_ update: TranscriptionUpdate) {
        if update.isFinal, recentFinalSegmentKeys.contains(update.segmentKey) {
            return
        }

        if !update.isFinal {
            receiveProvisional(update)
            return
        }

        receiveStable(update)
    }

    private func receiveProvisional(_ update: TranscriptionUpdate) {
        let chunks = ProvisionalDisplayChunker.chunks(
            in: update.text,
            language: sourceLanguage
        )
        guard !chunks.isEmpty else { return }

        let previousActiveID = provisionalCaptionID
        if provisionalCaptionIDs.count > chunks.count {
            let removedIDs = Array(provisionalCaptionIDs[chunks.count...])
            let removedSet = Set(removedIDs)
            provisionalCaptionIDs.removeLast(removedIDs.count)
            captions.removeAll { removedSet.contains($0.id) }
            recognitionQualityByCaption = recognitionQualityByCaption.filter {
                !removedSet.contains($0.key)
            }
            translationQueue.removeAll {
                !$0.isSourceStable && removedSet.contains($0.captionID)
            }
        }

        for (index, chunk) in chunks.enumerated() {
            let captionID: UUID
            let sourceChanged: Bool
            if index < provisionalCaptionIDs.count,
               let captionIndex = captions.firstIndex(where: {
                   $0.id == provisionalCaptionIDs[index]
               }) {
                captionID = provisionalCaptionIDs[index]
                sourceChanged = captions[captionIndex].sourceText != chunk
                captions[captionIndex].timestamp = update.timestamp + Double(index) * 0.001
                captions[captionIndex].sourceText = chunk
                if sourceChanged {
                    captions[captionIndex].translationState = captions[captionIndex]
                        .translatedText.isEmpty ? .queued : .preview
                }
            } else {
                captionID = UUID()
                sourceChanged = true
                provisionalCaptionIDs.append(captionID)
                captions.append(
                    LiveCaption(
                        id: captionID,
                        timestamp: update.timestamp + Double(index) * 0.001,
                        sourceText: chunk,
                        translatedText: "",
                        isSourceStable: false,
                        translationState: .queued,
                        orderIndex: nextOrder
                    )
                )
                nextOrder += 1
            }

            recognitionQualityByCaption[captionID] = RecognitionQuality(
                confidence: update.confidence,
                alternatives: index == chunks.count - 1 ? update.alternatives : []
            )

            // Rows before the volatile tail are already fixed by the preview
            // assembler. Translate a changed sealed row once instead of making
            // it wait behind every revision of the last row.
            if sourceChanged,
               index < chunks.count - 1,
               ProvisionalTranslationPolicy.isReady(chunk) {
                enqueueTranslation(for: captionID, isSourceStable: false)
            }
        }
        trimLiveWindowIfNeeded()

        provisionalCaptionID = provisionalCaptionIDs.last
        if previousActiveID != provisionalCaptionID {
            provisionalTranslationTask?.cancel()
            provisionalTranslationTask = nil
        }
        if let provisionalCaptionID {
            scheduleProvisionalTranslation(for: provisionalCaptionID)
        }
    }

    private func receiveStable(_ update: TranscriptionUpdate) {
        // Replace every visible preview row atomically with the accurate row.
        // AudioTranscriptionService immediately republishes any preview suffix
        // beyond this accurate range, so genuinely new speech remains visible.
        let provisionalSet = Set(provisionalCaptionIDs)
        captions.removeAll {
            provisionalSet.contains($0.id) || !$0.isSourceStable
        }
        recognitionQualityByCaption = recognitionQualityByCaption.filter {
            !provisionalSet.contains($0.key)
        }
        provisionalCaptionIDs.removeAll(keepingCapacity: true)
        provisionalCaptionID = nil
        cancelProvisionalTranslation(clearQueuedWork: true)

        let captionID = UUID()
        captions.append(
            LiveCaption(
                id: captionID,
                timestamp: update.timestamp,
                sourceText: update.text,
                translatedText: "",
                isSourceStable: true,
                translationState: .queued,
                orderIndex: nextOrder
            )
        )
        nextOrder += 1
        trimLiveWindowIfNeeded()

        recognitionQualityByCaption[captionID] = RecognitionQuality(
            confidence: update.confidence,
            alternatives: update.alternatives
        )

        recentFinalSegmentKeys.append(update.segmentKey)
        if recentFinalSegmentKeys.count > 256 {
            recentFinalSegmentKeys.removeFirst(recentFinalSegmentKeys.count - 256)
        }
        if sessionTerms.observe(text: update.text, confidence: update.confidence) {
            transcription.updateContextualStrings(glossaryTerms + sessionTerms.confirmedTerms)
        }
        persistStableCaption(id: captionID)
    }

    private func persistStableCaption(id: UUID) {
        guard let live = captions.first(where: { $0.id == id }) else { return }
        if let record = sessionRecord, let context = modelContext {
            let caption = CaptionRecord(
                id: live.id,
                timestamp: live.timestamp,
                sourceText: live.sourceText,
                orderIndex: live.orderIndex,
                session: record
            )
            context.insert(caption)
            savedCaptions[id] = caption
            do {
                try context.save()
            } catch {
                notice = String(localized: "Unable to save a caption: \(error.localizedDescription)")
            }
        }

        enqueueTranslation(for: id, isSourceStable: true)
    }

    private func scheduleProvisionalTranslation(for id: UUID) {
        guard provisionalTranslationTask == nil,
              let live = captions.first(where: { $0.id == id }),
              !live.isSourceStable,
              ProvisionalTranslationPolicy.isReady(live.sourceText) else {
            return
        }

        let delay = ProvisionalTranslationPolicy.delayMilliseconds(
            lastEnqueue: lastProvisionalTranslationEnqueue,
            now: .now
        )
        provisionalTranslationTask = Task { [weak self] in
            do {
                if delay > 0 {
                    try await Task.sleep(for: .milliseconds(delay))
                } else {
                    await Task.yield()
                }
            } catch {
                return
            }
            guard let self else { return }
            self.provisionalTranslationTask = nil
            guard self.state == .listening || self.state == .paused,
                  let current = self.captions.first(where: { $0.id == id }),
                  !current.isSourceStable,
                  ProvisionalTranslationPolicy.isReady(current.sourceText) else {
                return
            }
            self.lastProvisionalTranslationEnqueue = .now
            self.enqueueTranslation(for: id, isSourceStable: false)
        }
    }

    private func cancelProvisionalTranslation(clearQueuedWork: Bool) {
        provisionalTranslationTask?.cancel()
        provisionalTranslationTask = nil
        lastProvisionalTranslationEnqueue = nil
        if clearQueuedWork {
            translationQueue.removeAll { !$0.isSourceStable }
        }
    }

    private func enqueueTranslation(for id: UUID, isSourceStable: Bool) {
        guard let live = captions.first(where: { $0.id == id }),
              let sessionID = sessionRecord?.id else { return }
        // SpeechTranscriber can revise a provisional segment many times. Keep only
        // the newest waiting job for this caption; an in-flight stale result is
        // rejected by `translate` below.
        let job = TranslationJob(
            sessionID: sessionID,
            captionID: id,
            source: live.sourceText,
            isSourceStable: isSourceStable,
            recognitionQuality: recognitionQualityByCaption[id] ?? .unknown,
            confirmedTerms: sessionTerms.confirmedTerms
        )
        if isSourceStable {
            let stableBacklog = translationQueue.lazy.filter(\.isSourceStable).count
            guard stableBacklog < maximumTranslationBacklog else {
                updateCaption(
                    id: id,
                    translation: String(localized: "Translation failed"),
                    state: .failed
                )
                notice = String(localized: "Translation backlog is full. A sentence was marked as failed.")
                return
            }
            translationQueue.removeAll { $0.captionID == id }
            let insertionIndex = translationQueue.firstIndex { !$0.isSourceStable }
                ?? translationQueue.endIndex
            translationQueue.insert(job, at: insertionIndex)
        } else {
            // Keep one newest job per visible preview row. Sealed preview rows
            // remain visible while only the final row keeps changing.
            translationQueue.removeAll {
                !$0.isSourceStable && $0.captionID == id
            }
            let provisionalBacklog = translationQueue.lazy
                .filter { !$0.isSourceStable }
                .count
            guard provisionalBacklog < maximumProvisionalTranslationBacklog else {
                return
            }
            translationQueue.append(job)
        }
        translationSignalContinuation?.yield(())
    }

    private func translate(
        _ job: TranslationJob,
        using session: TranslationSession
    ) async -> Bool {
        do {
            let response = try await session.translate(job.source)
            guard !Task.isCancelled else { return false }
            guard !abandonedSessionIDs.contains(job.sessionID) else { return true }
            guard let live = captions.first(where: { $0.id == job.captionID }),
                  live.sourceText == job.source,
                  live.isSourceStable == job.isSourceStable else {
                return true
            }
            updateCaption(
                id: job.captionID,
                translation: response.targetText,
                state: job.isSourceStable ? .draft : .preview
            )
            guard job.isSourceStable else { return true }

            guard aiRefinementPolicy.isEnabled else {
                updateCaption(
                    id: job.captionID,
                    translation: response.targetText,
                    state: .aiDisabled
                )
                return true
            }
            guard !shouldPauseRefinementForThermalState() else {
                showCriticalThermalNoticeIfNeeded()
                updateCaption(id: job.captionID, translation: response.targetText, state: .unrefined)
                return true
            }
            if aiRefinementPolicy.batchesCompletedIntervals {
                pendingPeriodicCaptionIDs.append(job.captionID)
                guard shouldRefine(job) else {
                    updateCaption(id: job.captionID, translation: response.targetText, state: .finalized)
                    return true
                }
                enqueuePeriodicBatch(
                    sessionID: job.sessionID,
                    glossary: effectiveGlossary(with: job.confirmedTerms)
                )
            } else if shouldRefine(job) {
                enqueueSingleRefinement(
                    for: job,
                    fallbackDraft: response.targetText,
                    glossary: effectiveGlossary(with: job.confirmedTerms)
                )
            } else {
                updateCaption(id: job.captionID, translation: response.targetText, state: .finalized)
            }
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            guard !abandonedSessionIDs.contains(job.sessionID) else { return true }
            guard let live = captions.first(where: { $0.id == job.captionID }),
                  live.sourceText == job.source,
                  live.isSourceStable == job.isSourceStable else {
                return true
            }
            updateCaption(
                id: job.captionID,
                translation: String(localized: "Translation failed"),
                state: .failed
            )
            notice = String(localized: "Some sentences could not be translated: \(error.localizedDescription)")
            return true
        }
    }

    private func enqueueSingleRefinement(
        for job: TranslationJob,
        fallbackDraft: String,
        glossary: String
    ) {
        let refinementJob = RefinementJob(
            sessionID: job.sessionID,
            captions: [
                RefinementCaptionJob(
                    captionID: job.captionID,
                    source: job.source,
                    fallbackDraft: fallbackDraft,
                    alternatives: job.recognitionQuality.alternatives
                )
            ],
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            glossary: glossary,
            contextCount: aiRefinementPolicy.contextCount,
            isPeriodicBatch: false
        )
        updateCaption(id: job.captionID, translation: fallbackDraft, state: .refining)
        enqueueRefinementJob(refinementJob)
        drainRefinementQueueIfNeeded()
    }

    private func enqueuePeriodicBatch(sessionID: UUID, glossary: String) {
        let ids = pendingPeriodicCaptionIDs
        pendingPeriodicCaptionIDs.removeAll(keepingCapacity: true)
        let jobs = ids.compactMap { id -> RefinementCaptionJob? in
            guard let caption = captions.first(where: { $0.id == id }),
                  caption.isSourceStable,
                  !caption.translatedText.isEmpty else {
                return nil
            }
            return RefinementCaptionJob(
                captionID: id,
                source: caption.sourceText,
                fallbackDraft: caption.translatedText,
                alternatives: recognitionQualityByCaption[id]?.alternatives ?? []
            )
        }
        guard !jobs.isEmpty else { return }
        let refinementJob = RefinementJob(
            sessionID: sessionID,
            captions: jobs,
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            glossary: glossary,
            contextCount: aiRefinementPolicy.contextCount,
            isPeriodicBatch: true
        )
        for job in jobs {
            updateCaption(id: job.captionID, translation: job.fallbackDraft, state: .refining)
        }
        enqueueRefinementJob(refinementJob)
        drainRefinementQueueIfNeeded()
    }

    private func enqueueRefinementJob(_ job: RefinementJob) {
        var removalCount = AIRefinementQueuePolicy.removalCount(
            pendingSentenceCount: refinementQueue.reduce(0) { $0 + $1.captions.count },
            incomingSentenceCount: job.captions.count
        )
        refinementQueue.append(job)
        guard removalCount > 0 else { return }

        var droppedCaptions: [RefinementCaptionJob] = []
        while removalCount > 0, let oldestJob = refinementQueue.first {
            if oldestJob.captions.count <= removalCount {
                droppedCaptions.append(contentsOf: oldestJob.captions)
                removalCount -= oldestJob.captions.count
                refinementQueue.removeFirst()
            } else {
                droppedCaptions.append(contentsOf: oldestJob.captions.prefix(removalCount))
                refinementQueue[0] = RefinementJob(
                    sessionID: oldestJob.sessionID,
                    captions: Array(oldestJob.captions.dropFirst(removalCount)),
                    sourceLanguage: oldestJob.sourceLanguage,
                    targetLanguage: oldestJob.targetLanguage,
                    glossary: oldestJob.glossary,
                    contextCount: oldestJob.contextCount,
                    isPeriodicBatch: oldestJob.isPeriodicBatch
                )
                removalCount = 0
            }
        }

        for caption in droppedCaptions {
            updateCaption(
                id: caption.captionID,
                translation: caption.fallbackDraft,
                state: .unrefined
            )
        }
        notice = String(localized: "Refinement is busy. Some draft translations were retained.")
    }

    private func drainRefinementQueueIfNeeded() {
        guard !isRefining, !refinementQueue.isEmpty else { return }
        isRefining = true
        Task { [weak self] in
            await self?.drainRefinementQueue()
        }
    }

    private func drainRefinementQueue() async {
        defer { isRefining = false }
        while !refinementQueue.isEmpty {
            let job = refinementQueue.removeFirst()
            guard !shouldPauseRefinementForThermalState() else {
                showCriticalThermalNoticeIfNeeded()
                retainDrafts(for: job, state: .unrefined)
                continue
            }
            activeRefinementJob = job
            let result: TranslationRefinementResult?
            let batchResult: TranslationBatchRefinementResult?
            if job.isPeriodicBatch {
                let firstID = job.captions.first?.captionID
                let precedingContext = firstID.map {
                    translationContext(before: $0, maximumCount: job.contextCount)
                } ?? []
                batchResult = await refiner.refineBatch(
                    items: job.captions.enumerated().map { index, caption in
                        TranslationBatchItem(
                            position: index + 1,
                            source: caption.source,
                            fallbackDraft: caption.fallbackDraft,
                            alternatives: caption.alternatives,
                            recognitionConfidence: recognitionQualityByCaption[caption.captionID]?.confidence,
                            intervalSincePrevious: captionInterval(for: caption.captionID)
                        )
                    },
                    precedingContext: precedingContext,
                    sourceLanguage: job.sourceLanguage,
                    targetLanguage: job.targetLanguage,
                    glossary: job.glossary
                )
                result = nil
            } else if let caption = job.captions.first {
                let recentContext = translationContext(
                    before: caption.captionID,
                    maximumCount: job.contextCount
                )
                result = await refiner.refine(
                    source: caption.source,
                    fallbackDraft: caption.fallbackDraft,
                    recentContext: recentContext,
                    sourceLanguage: job.sourceLanguage,
                    targetLanguage: job.targetLanguage,
                    glossary: job.glossary,
                    alternatives: caption.alternatives,
                    recognitionConfidence: recognitionQualityByCaption[caption.captionID]?.confidence,
                    intervalSincePrevious: captionInterval(for: caption.captionID)
                )
                batchResult = nil
            } else {
                result = nil
                batchResult = .failed(String(localized: "The refinement batch was empty"))
            }
            let wasAbandoned = abandonedSessionIDs.contains(job.sessionID)
            activeRefinementJob = nil
            releaseAbandonedSessionIfSafe(job.sessionID)
            guard !wasAbandoned else { continue }
            guard aiRefinementPolicy.isEnabled else {
                retainDrafts(for: job, state: .aiDisabled)
                continue
            }
            if let batchResult {
                apply(batchResult, to: job)
                continue
            }
            guard let result, let caption = job.captions.first else {
                retainDrafts(for: job, state: .unrefined)
                continue
            }
            switch result {
            case .success(
                let current,
                let correctedCurrentSource,
                let revisedPrevious,
                let correctedPreviousSource
            ):
                if let correctedCurrentSource {
                    updateCaptionSource(id: caption.captionID, source: correctedCurrentSource)
                }
                updateCaption(id: caption.captionID, translation: current, state: .refined)
                if let previousCaptionID = previousCaptionID(before: caption.captionID) {
                    if let correctedPreviousSource {
                        updateCaptionSource(id: previousCaptionID, source: correctedPreviousSource)
                    }
                    if let revisedPrevious {
                        updateCaption(
                            id: previousCaptionID,
                            translation: revisedPrevious,
                            state: .refined
                        )
                    }
                }
            case .unavailable(let reason), .failed(let reason):
                retainDrafts(for: job, state: .unrefined)
                notice = String(localized: "Apple Intelligence could not finish refinement: \(reason)")
            }
        }
    }

    private func apply(_ result: TranslationBatchRefinementResult, to job: RefinementJob) {
        switch result {
        case .success(let refined):
            let captionByPosition = Dictionary(
                uniqueKeysWithValues: job.captions.enumerated().map { ($0.offset + 1, $0.element) }
            )
            for item in refined {
                guard let caption = captionByPosition[item.position] else { continue }
                if let correctedSource = item.correctedSource {
                    updateCaptionSource(id: caption.captionID, source: correctedSource)
                }
                updateCaption(id: caption.captionID, translation: item.translation, state: .refined)
            }
        case .unavailable(let reason), .failed(let reason):
            retainDrafts(for: job, state: .unrefined)
            notice = String(localized: "Apple Intelligence could not finish refinement: \(reason)")
        }
    }

    private func retainDrafts(for job: RefinementJob, state: TranslationState) {
        for caption in job.captions {
            updateCaption(id: caption.captionID, translation: caption.fallbackDraft, state: state)
        }
    }

    private func markAIRefinementDisabled(for id: UUID) {
        guard let caption = captions.first(where: { $0.id == id }) else { return }
        updateCaption(id: id, translation: caption.translatedText, state: .aiDisabled)
    }

    private func updateCaption(id: UUID, translation: String, state: TranslationState) {
        if let index = captions.firstIndex(where: { $0.id == id }) {
            captions[index].translatedText = translation
            captions[index].translationState = state
        }
        if let saved = savedCaptions[id]
            ?? sessionRecord?.captions.first(where: { $0.id == id }) {
            saved.translatedText = translation
            saved.translationState = state
            if state == .refined {
                saved.session?.wasAIAvailable = true
            }
            do {
                try modelContext?.save()
            } catch {
                notice = String(localized: "Unable to save a translation: \(error.localizedDescription)")
            }
            if state == .refined || state == .finalized || state == .unrefined || state == .aiDisabled || state == .failed {
                savedCaptions.removeValue(forKey: id)
            }
        }
    }

    private func updateCaptionSource(id: UUID, source: String) {
        if let index = captions.firstIndex(where: { $0.id == id }) {
            captions[index].sourceText = source
        }
        if let saved = savedCaptions[id]
            ?? sessionRecord?.captions.first(where: { $0.id == id }) {
            saved.sourceText = source
            do {
                try modelContext?.save()
            } catch {
                notice = String(localized: "Unable to save a caption: \(error.localizedDescription)")
            }
        }
    }

    private func previousCaptionID(before id: UUID) -> UUID? {
        guard let currentOrder = captions.first(where: { $0.id == id })?.orderIndex else {
            return nil
        }
        return captions
            .filter { $0.isSourceStable && $0.orderIndex < currentOrder }
            .max { $0.orderIndex < $1.orderIndex }?
            .id
    }

    private func translationContext(before id: UUID, maximumCount: Int) -> [TranslationContextItem] {
        guard let currentOrder = captions.first(where: { $0.id == id })?.orderIndex else {
            return []
        }
        // `suffix` returns an ArraySlice whose indices retain the offsets of the
        // original array. Convert it back to an Array before pairing each
        // caption with its predecessor so the `enumerated()` offsets are valid
        // subscripts.
        let priorCaptions = Array(
            captions
                .filter { $0.isSourceStable && $0.orderIndex < currentOrder }
                .sorted { $0.orderIndex < $1.orderIndex }
                .suffix(maximumCount)
        )
        return priorCaptions.enumerated().map { index, caption in
            let priorTimestamp = index > 0 ? priorCaptions[index - 1].timestamp : nil
            return
                TranslationContextItem(
                    source: caption.sourceText,
                    translation: caption.translatedText,
                    intervalSincePrevious: priorTimestamp.map { max(0, caption.timestamp - $0) },
                    recognitionConfidence: recognitionQualityByCaption[caption.id]?.confidence
                )
        }
    }

    private func captionInterval(for id: UUID) -> TimeInterval? {
        guard let current = captions.first(where: { $0.id == id }) else { return nil }
        let previous = captions
            .filter { $0.isSourceStable && $0.orderIndex < current.orderIndex }
            .max { $0.orderIndex < $1.orderIndex }
        return previous.map { max(0, current.timestamp - $0.timestamp) }
    }

    private func shouldRefine(_ job: TranslationJob) -> Bool {
        switch aiRefinementPolicy.kind {
        case .off:
            return false
        case .lowConfidence(let threshold):
            return job.recognitionQuality.isUncertain(below: threshold)
        case .periodic(let sentenceInterval, let wordInterval):
            stableCaptionsSinceRefinement += 1
            wordsSinceRefinement += estimatedWordCount(in: job.source)
            guard stableCaptionsSinceRefinement >= sentenceInterval
                    || wordsSinceRefinement >= wordInterval else {
                return false
            }
            stableCaptionsSinceRefinement = 0
            wordsSinceRefinement = 0
            return true
        case .everySentence:
            return true
        }
    }

    private func estimatedWordCount(in text: String) -> Int {
        let words = text.split(whereSeparator: \.isWhitespace).count
        return max(1, words)
    }

    private func handleTranscriptionFailure(_ message: String) async {
        guard isActive, state != .ending else { return }
        errorMessage = message
        finishListeningInterval()
        state = .paused
        await transcription.abort()
        await end()
    }

    private func waitForPendingWork(for sessionID: UUID, timeout: TimeInterval) async -> Bool {
        translationSignalContinuation?.yield(())
        drainRefinementQueueIfNeeded()
        let deadline = Date.now.addingTimeInterval(timeout)
        while hasPendingWork(for: sessionID) {
            guard Date.now < deadline else {
                abandonPendingWork(for: sessionID)
                return false
            }
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                abandonPendingWork(for: sessionID)
                return false
            }
        }
        // Ending a conversation is also a periodic checkpoint: send the final
        // incomplete interval as one batch instead of leaving its drafts
        // permanently outside the selected periodic AI policy.
        if aiRefinementPolicy.batchesCompletedIntervals,
           !pendingPeriodicCaptionIDs.isEmpty {
            enqueuePeriodicBatch(
                sessionID: sessionID,
                glossary: effectiveGlossary(with: sessionTerms.confirmedTerms)
            )
            while hasPendingWork(for: sessionID) {
                guard Date.now < deadline else {
                    abandonPendingWork(for: sessionID)
                    return false
                }
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    abandonPendingWork(for: sessionID)
                    return false
                }
            }
        }
        return true
    }

    private func hasPendingWork(for sessionID: UUID) -> Bool {
        translationQueue.contains { $0.sessionID == sessionID }
            || activeTranslationJob?.sessionID == sessionID
            || refinementQueue.contains { $0.sessionID == sessionID }
            || activeRefinementJob?.sessionID == sessionID
    }

    private func abandonPendingWork(for sessionID: UUID) {
        abandonedSessionIDs.insert(sessionID)
        translationQueue.removeAll { $0.sessionID == sessionID }
        refinementQueue.removeAll { $0.sessionID == sessionID }

        let unfinished = savedCaptions.compactMap { id, caption in
            caption.session?.id == sessionID ? id : nil
        }
        for id in unfinished {
            let draft = savedCaptions[id]?.translatedText ?? ""
            if draft.isEmpty {
                updateCaption(
                    id: id,
                    translation: String(localized: "Translation failed"),
                    state: .failed
                )
            } else {
                updateCaption(id: id, translation: draft, state: .unrefined)
            }
        }
        releaseAbandonedSessionIfSafe(sessionID)
    }

    private func releaseAbandonedSessionIfSafe(_ sessionID: UUID) {
        guard activeTranslationJob?.sessionID != sessionID,
              activeRefinementJob?.sessionID != sessionID,
              !translationQueue.contains(where: { $0.sessionID == sessionID }),
              !refinementQueue.contains(where: { $0.sessionID == sessionID }) else {
            return
        }
        abandonedSessionIDs.remove(sessionID)
    }

    private func trimLiveWindowIfNeeded() {
        guard captions.count > maximumLiveCaptions else { return }
        let overflow = captions.count - maximumLiveCaptions
        let removable = captions.prefix(overflow).filter(\.isSourceStable)
        guard !removable.isEmpty else { return }
        let ids = Set(removable.map(\.id))
        captions.removeAll { ids.contains($0.id) }
        archivedCaptionCount += ids.count
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                if self.state == .listening { self.elapsed += 1 }
            }
        }
    }

    private func beginListeningInterval() {
        guard listeningStartedAt == nil else { return }
        listeningStartedAt = .now
    }

    private func finishListeningInterval() {
        guard let listeningStartedAt else { return }
        accumulatedListeningDuration += max(0, Date.now.timeIntervalSince(listeningStartedAt))
        self.listeningStartedAt = nil
    }
}
