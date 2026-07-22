import AVFoundation
import Foundation
import FoundationModels
import Observation
@preconcurrency import Speech
@preconcurrency import Translation

/// Permission callbacks are invoked by the system on an unspecified queue. Keeping
/// them outside MainActor prevents Swift 6's actor runtime check from treating the
/// Objective-C completion block as main-queue-only.
nonisolated enum SystemPermissionRequester {
    static func requestMicrophone() async {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { _ in
                continuation.resume()
            }
        }
    }

    static func requestSpeechRecognition() async {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { _ in
                continuation.resume()
            }
        }
    }
}

enum ReadinessState: Equatable {
    case checking
    case ready
    case needsAction(String)
    case unavailable(String)

    var isReady: Bool {
        if case .ready = self { true } else { false }
    }

    var label: String {
        switch self {
        case .checking: String(localized: "Checking")
        case .ready: String(localized: "Ready")
        case .needsAction(let message), .unavailable(let message): message
        }
    }
}

@MainActor
@Observable
final class ReadinessService {
    private struct RefreshPair: Equatable {
        let source: LanguageOption
        let target: LanguageOption
    }

    var microphone: ReadinessState = .checking
    var speechAuthorization: ReadinessState = .checking
    var appleIntelligence: ReadinessState = .checking
    var sourceSpeech: ReadinessState = .checking
    var targetSpeech: ReadinessState = .checking
    var translation: ReadinessState = .checking
    var isWorking = false
    var isChecking = false
    var lastError: String?
    private var refreshTask: Task<Void, Never>?
    private var refreshPair: RefreshPair?
    private var refreshID: UUID?

    var offlineReady: Bool {
        coreOfflineReady && appleIntelligence.isReady
    }

    var coreOfflineReady: Bool {
        microphone.isReady
            && speechAuthorization.isReady
            && sourceSpeech.isReady
            && translation.isReady
    }

    var isAppleIntelligenceReady: Bool { appleIntelligence.isReady }

    func refresh(
        source: LanguageOption = .english,
        target: LanguageOption = .simplifiedChinese
    ) async {
        let requestedPair = RefreshPair(source: source, target: target)
        if let refreshTask {
            let runningPair = refreshPair
            let runningID = refreshID
            await refreshTask.value
            if runningPair == requestedPair { return }
            if refreshID == runningID {
                self.refreshTask = nil
                refreshPair = nil
                refreshID = nil
            }
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh(source: source, target: target)
        }
        refreshID = id
        refreshPair = requestedPair
        refreshTask = task
        await task.value
        if refreshID == id {
            refreshTask = nil
            refreshPair = nil
            refreshID = nil
        }
    }

    private func performRefresh(source: LanguageOption, target: LanguageOption) async {
        isChecking = true
        defer { isChecking = false }
        microphone = Self.microphoneState()
        speechAuthorization = Self.speechAuthorizationState()
        appleIntelligence = Self.appleIntelligenceState()

        async let sourceSpeechState = speechState(for: source)
        async let targetSpeechState = speechState(for: target)
        async let translationState = translationState(
            source: source,
            target: target
        )
        self.sourceSpeech = await sourceSpeechState
        self.targetSpeech = await targetSpeechState
        translation = await translationState
    }

    func requestPermissions() async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }

        if AVAudioApplication.shared.recordPermission == .undetermined {
            await SystemPermissionRequester.requestMicrophone()
        }
        microphone = Self.microphoneState()

        // Let the first system permission sheet finish its dismissal before asking
        // UIKit to present the second one.
        await Task.yield()
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await SystemPermissionRequester.requestSpeechRecognition()
        }
        speechAuthorization = Self.speechAuthorizationState()
    }

    func downloadSpeechModel(
        for language: LanguageOption,
        source: LanguageOption,
        target: LanguageOption
    ) async {
        _ = await downloadSpeechModel(for: language)
        await refresh(source: source, target: target)
    }

    @discardableResult
    func downloadSpeechModel(for language: LanguageOption) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        lastError = nil
        defer { isWorking = false }

        do {
            guard let speechSupport = await speechSupport(for: language) else {
                throw ReadinessError.unsupportedLanguage(language.name)
            }
            if let request = try await AssetInventory.assetInstallationRequest(
                supporting: speechSupport.modules
            ) {
                try await request.downloadAndInstall()
            }
            _ = try await AssetInventory.reserve(locale: speechSupport.locale)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func releaseSpeechModel(for language: LanguageOption) async -> Bool {
        guard !isWorking else { return false }
        isWorking = true
        lastError = nil
        defer { isWorking = false }

        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
            lastError = String(localized: "Not supported by this system")
            return false
        }
        return await AssetInventory.release(reservedLocale: locale)
    }

    func speechModelState(for language: LanguageOption) async -> ReadinessState {
        await speechState(for: language)
    }

    func canReleaseSpeechModel(for language: LanguageOption) async -> Bool {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
            return false
        }
        return await AssetInventory.reservedLocales.contains { $0.identifier == locale.identifier }
    }

    func markTranslationPrepared(source: LanguageOption, target: LanguageOption) async {
        translation = await translationState(source: source, target: target)
    }

    private func speechState(for language: LanguageOption) async -> ReadinessState {
        guard let speechSupport = await speechSupport(for: language) else {
            return .unavailable(String(localized: "Not supported by this system"))
        }
        switch await AssetInventory.status(forModules: speechSupport.modules) {
        case .installed: return .ready
        case .downloading: return .needsAction(String(localized: "Downloading"))
        case .supported: return .needsAction(String(localized: "Download required"))
        case .unsupported: return .unavailable(String(localized: "Not supported by this device"))
        @unknown default: return .unavailable(String(localized: "Unknown status"))
        }
    }

    /// Keep language-pack readiness aligned with the live transcription graph.
    /// CJK packs include both the accurate long-form model and the incremental
    /// system-dictation preview model when the locale supports it.
    private func speechSupport(
        for language: LanguageOption
    ) async -> (locale: Locale, modules: [any SpeechModule])? {
        guard let locale = await SpeechTranscriber.supportedLocale(
            equivalentTo: language.locale
        ) else {
            return nil
        }
        var modules: [any SpeechModule] = [
            SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        ]
        if language.prefersIncrementalDictationPreview,
           let dictationLocale = await DictationTranscriber.supportedLocale(
               equivalentTo: language.locale
           ) {
            modules.append(
                DictationTranscriber(
                    locale: dictationLocale,
                    preset: .progressiveShortDictation
                )
            )
        }
        return (locale, modules)
    }

    private func translationState(
        source: LanguageOption,
        target: LanguageOption
    ) async -> ReadinessState {
        // Keep the availability check aligned with the live TranslationSession.
        // On iOS 26.4+, lowLatency means the traditional downloadable language
        // assets also used by the system Translation framework.
        let availability: LanguageAvailability
        if #available(iOS 26.4, *) {
            availability = LanguageAvailability(preferredStrategy: .lowLatency)
        } else {
            availability = LanguageAvailability()
        }
        async let forward = availability.status(
            from: source.language,
            to: target.language
        )
        let status = await forward
        if status == .installed { return .ready }
        if status == .unsupported {
            return .unavailable(String(localized: "This language pair is not supported"))
        }
        return .needsAction(String(localized: "The selected translation models are required"))
    }

    private static func microphoneState() -> ReadinessState {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: .ready
        case .denied: .needsAction(String(localized: "Permission denied"))
        case .undetermined: .needsAction(String(localized: "Permission required"))
        @unknown default: .unavailable(String(localized: "Unknown status"))
        }
    }

    private static func speechAuthorizationState() -> ReadinessState {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .ready
        case .notDetermined: .needsAction(String(localized: "Permission required"))
        case .denied, .restricted: .needsAction(String(localized: "Permission denied"))
        @unknown default: .unavailable(String(localized: "Unknown status"))
        }
    }

    private static func appleIntelligenceState() -> ReadinessState {
        switch SystemLanguageModel.default.availability {
        case .available:
            .ready
        case .unavailable(.deviceNotEligible):
            .unavailable(String(localized: "This device does not support Apple Intelligence"))
        case .unavailable(.appleIntelligenceNotEnabled):
            .needsAction(String(localized: "Enable Apple Intelligence in System Settings"))
        case .unavailable(.modelNotReady):
            .needsAction(String(localized: "The system model is still preparing"))
        @unknown default:
            .unavailable(String(localized: "Apple Intelligence is unavailable"))
        }
    }
}

enum ReadinessError: LocalizedError {
    case unsupportedLanguage(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name):
            String(localized: "Speech recognition does not support \(name)")
        }
    }
}
