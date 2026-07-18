@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Speech

struct TranscriptionUpdate: Sendable {
    let segmentKey: Int64
    let timestamp: TimeInterval
    let text: String
    let isFinal: Bool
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
                        mode: .measurement,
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
    private var notificationTasks: [Task<Void, Never>] = []
    private var tapInstalled = false
    private var currentLanguage: LanguageOption?
    private var currentContextualStrings: [String] = []
    private var routeRequiresRestart = false
    private var runtimeFailureReported = false
    private var timelineOffset: TimeInterval = 0
    private var lastEmittedTimestamp: TimeInterval = 0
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
        try await startPipeline(
            language: language,
            contextualStrings: contextualStrings,
            preservingTimeline: false
        )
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
        }
        runtimeFailureReported = false
        routeRequiresRestart = false

        try await AudioSessionBridge.configureAndActivate()

        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
                throw TranscriptionError.unsupportedLocale(language.name)
            }
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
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
            context.contextualStrings[.general] = Array(contextualStrings.prefix(50))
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
                        let text = String(result.text.characters)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        let seconds = CMTimeGetSeconds(result.range.start)
                        let relativeTimestamp = seconds.isFinite ? max(0, seconds) : 0
                        let timestamp = (self?.timelineOffset ?? 0) + relativeTimestamp
                        self?.lastEmittedTimestamp = max(
                            self?.lastEmittedTimestamp ?? 0,
                            timestamp
                        )
                        self?.onUpdate?(
                            TranscriptionUpdate(
                                segmentKey: Int64((timestamp * 1_000).rounded()),
                                timestamp: timestamp,
                                text: text,
                                isFinal: result.isFinal
                            )
                        )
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
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        inputContinuation?.finish()
        inputContinuation = nil

        if let analyzer {
            await finalize(analyzer, timeout: 3)
        }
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
