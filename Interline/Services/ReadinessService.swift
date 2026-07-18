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
    var microphone: ReadinessState = .checking
    var speechAuthorization: ReadinessState = .checking
    var appleIntelligence: ReadinessState = .checking
    var chineseSpeech: ReadinessState = .checking
    var englishSpeech: ReadinessState = .checking
    var translation: ReadinessState = .checking
    var isWorking = false
    var isChecking = false
    var lastError: String?
    private var refreshTask: Task<Void, Never>?

    var offlineReady: Bool {
        coreOfflineReady && appleIntelligence.isReady
    }

    var coreOfflineReady: Bool {
        microphone.isReady
            && speechAuthorization.isReady
            && chineseSpeech.isReady
            && englishSpeech.isReady
            && translation.isReady
    }

    func refresh() async {
        if let refreshTask {
            await refreshTask.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performRefresh()
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        isChecking = true
        defer { isChecking = false }
        microphone = Self.microphoneState()
        speechAuthorization = Self.speechAuthorizationState()
        appleIntelligence = Self.appleIntelligenceState()

        async let chinese = speechState(for: .simplifiedChinese)
        async let english = speechState(for: .english)
        async let translationState = translationState(
            source: .english,
            target: .simplifiedChinese
        )
        chineseSpeech = await chinese
        englishSpeech = await english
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

    func downloadSpeechModel(for language: LanguageOption) async {
        guard !isWorking else { return }
        isWorking = true
        lastError = nil
        defer { isWorking = false }

        do {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
                throw ReadinessError.unsupportedLanguage(language.name)
            }
            let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
            _ = try await AssetInventory.reserve(locale: locale)
            await refresh()
        } catch {
            lastError = error.localizedDescription
            await refresh()
        }
    }

    func markTranslationPrepared() async {
        translation = await translationState(source: .english, target: .simplifiedChinese)
    }

    private func speechState(for language: LanguageOption) async -> ReadinessState {
        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language.locale) else {
            return .unavailable(String(localized: "Not supported by this system"))
        }
        let module = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
        switch await AssetInventory.status(forModules: [module]) {
        case .installed: return .ready
        case .downloading: return .needsAction(String(localized: "Downloading"))
        case .supported: return .needsAction(String(localized: "Download required"))
        case .unsupported: return .unavailable(String(localized: "Not supported by this device"))
        @unknown default: return .unavailable(String(localized: "Unknown status"))
        }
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
        async let reverse = availability.status(
            from: target.language,
            to: source.language
        )
        let statuses = await [forward, reverse]
        if statuses.allSatisfy({ $0 == .installed }) { return .ready }
        if statuses.contains(.unsupported) {
            return .unavailable(String(localized: "This language pair is not supported"))
        }
        return .needsAction(String(localized: "The English and Chinese translation models are required"))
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
