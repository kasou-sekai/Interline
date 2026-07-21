import SwiftUI
@preconcurrency import Translation
import UIKit

struct InitialOnboardingView: View {
    @Bindable var readiness: ReadinessService
    let onComplete: (LanguageOption, LanguageOption, Int) -> Void

    @State private var page = 0
    @State private var selectedLanguages: [LanguageOption] = []
    @State private var packStates: [LanguageOption: ReadinessState] = [:]
    @State private var downloadedLanguages: [LanguageOption] = []
    @State private var sourceLanguage: LanguageOption?
    @State private var targetLanguage = LanguageOption.devicePreferred()
    @State private var aiIntensity = 75
    @State private var benchmark = OnboardingAIResponseBenchmark()
    @State private var isDownloading = false
    @State private var isPreparingTranslation = false
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var localError: String?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule()
                        .fill(index <= page ? Color.white : Color.white.opacity(0.2))
                        .frame(height: 4)
                }
            }
            .padding(.horizontal, 28)
            .padding(.top, 18)

            Group {
                switch page {
                case 0: welcomePage
                case 1: permissionsPage
                case 2: languagesPage
                default: aiPage
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Button(action: bottomButtonAction) {
                HStack {
                    if isDownloading || isPreparingTranslation || readiness.isWorking {
                        ProgressView()
                            .tint(.black)
                    }
                    Text(bottomButtonTitle)
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .disabled(!canContinue)
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .task {
            await readiness.refresh()
            if !readiness.isAppleIntelligenceReady { aiIntensity = 0 }
            await refreshPackStates()
        }
        .translationTask(translationConfiguration) { session in
            isPreparingTranslation = true
            do {
                if !(await session.isReady) {
                    try await session.prepareTranslation()
                }
                if let sourceLanguage {
                    await readiness.markTranslationPrepared(
                        source: sourceLanguage,
                        target: targetLanguage
                    )
                }
                isPreparingTranslation = false
                withAnimation(.smooth) { page = 3 }
            } catch {
                isPreparingTranslation = false
                localError = error.localizedDescription
            }
        }
        .onChange(of: benchmark.recommendedLevel) { _, recommendation in
            guard let recommendation, readiness.isAppleIntelligenceReady else { return }
            withAnimation(.smooth) { aiIntensity = recommendation }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, page == 1 else { return }
            Task { await readiness.refresh() }
        }
        .alert("Setup failed", isPresented: errorPresented) {
            Button("OK") {
                localError = nil
                readiness.lastError = nil
                benchmark.errorMessage = nil
            }
        } message: {
            Text(localError ?? readiness.lastError ?? benchmark.errorMessage ?? "")
        }
    }

    private var welcomePage: some View {
        VStack(spacing: 14) {
            Text("Welcome to")
                .font(.system(size: 34, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
            Text("Interline")
                .font(.system(size: 64, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.7)
                .accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, 24)
    }

    private var permissionsPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                pageTitle("Allow access", subtitle: "Interline needs these permissions for live, on-device captions.")

                permissionRow("Microphone", symbol: "mic.fill", state: readiness.microphone)
                permissionRow(
                    "Speech recognition",
                    symbol: "waveform.badge.mic",
                    state: readiness.speechAuthorization
                )

            }
            .padding(28)
        }
    }

    private var languagesPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pageTitle(
                    "Download languages",
                    subtitle: "Choose one or more offline speech packs. The first selected language becomes your input language."
                )

                if selectedLanguages.first == targetLanguage {
                    Label(
                        "Choose a first language different from this device's language (\(targetLanguage.name)).",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }

                LazyVStack(spacing: 10) {
                    ForEach(LanguageOption.alphabeticallySorted) { language in
                        Button {
                            toggle(language)
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: selectedLanguages.contains(language)
                                      ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(selectedLanguages.contains(language) ? .mint : .secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(language.name)
                                        .foregroundStyle(.primary)
                                    Text(packStates[language]?.label ?? String(localized: "Checking"))
                                        .font(.caption)
                                        .foregroundStyle(packStates[language]?.isReady == true ? .green : .secondary)
                                }
                                Spacer()
                                Text(language.shortName)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(16)
                            .contentShape(Rectangle())
                            .glassEffect(.regular, in: .rect(cornerRadius: 18))
                        }
                        .buttonStyle(.plain)
                        .disabled(isDownloading || isUnavailable(language))
                    }
                }
            }
            .padding(28)
        }
    }

    private var aiPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                pageTitle(
                    "Tune on-device AI",
                    subtitle: "Translate three sentences to measure this phone's response time and tune AI intensity."
                )

                if readiness.isAppleIntelligenceReady {
                    Button {
                        Task { await benchmark.run(targetLanguage: targetLanguage) }
                    } label: {
                        Text(benchmark.results.isEmpty ? "Test on-device AI" : "Test again")
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(benchmark.isRunning)

                    if benchmark.isRunning {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }

                    if let recommendation = benchmark.recommendedLevel {
                        Label(
                            "Recommended AI intensity: \(recommendation)%. Based on \(benchmark.totalElapsedSeconds, format: .number.precision(.fractionLength(1))) seconds and a normal speaking speed of 150 words per minute.",
                            systemImage: "gauge.with.dots.needle.67percent"
                        )
                        .font(.footnote)
                        .foregroundStyle(.mint)
                    }
                } else {
                    Label(readiness.appleIntelligence.label, systemImage: "apple.intelligence")
                        .foregroundStyle(.secondary)
                    Text("AI intensity has been set to 0%. System translation remains available.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    LabeledContent("AI intensity") {
                        Text("\(aiIntensity)%")
                            .monospacedDigit()
                    }
                    Slider(
                        value: Binding(
                            get: { Double(aiIntensity) },
                            set: { aiIntensity = Int($0.rounded()) }
                        ),
                        in: 0...100,
                        step: 1
                    )
                    .disabled(!readiness.isAppleIntelligenceReady || benchmark.isRunning)
                }
                .padding(16)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
            }
            .padding(28)
        }
    }

    private func pageTitle(_ title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            Text(subtitle)
                .foregroundStyle(.secondary)
        }
    }

    private func permissionRow(
        _ title: LocalizedStringKey,
        symbol: String,
        state: ReadinessState
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.title2)
                .frame(width: 34)
            Text(title)
            Spacer()
            Label(state.label, systemImage: state.isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(state.isReady ? .green : .orange)
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private var permissionsReady: Bool {
        readiness.microphone.isReady && readiness.speechAuthorization.isReady
    }

    private var permissionsWereDenied: Bool {
        if case .needsAction(let message) = readiness.microphone,
           message == String(localized: "Permission denied") { return true }
        if case .needsAction(let message) = readiness.speechAuthorization,
           message == String(localized: "Permission denied") { return true }
        return false
    }

    private var canContinue: Bool {
        guard !isDownloading,
              !isPreparingTranslation,
              !readiness.isWorking,
              !benchmark.isRunning else { return false }
        return switch page {
        case 2: !selectedLanguages.isEmpty && selectedLanguages.first != targetLanguage
        default: true
        }
    }

    private var bottomButtonTitle: LocalizedStringKey {
        guard page == 1, !permissionsReady else { return "Next" }
        return permissionsWereDenied ? "Open System Settings" : "Allow Access"
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: {
                localError != nil || readiness.lastError != nil || benchmark.errorMessage != nil
            },
            set: { presented in
                if !presented {
                    localError = nil
                    readiness.lastError = nil
                    benchmark.errorMessage = nil
                }
            }
        )
    }

    private func bottomButtonAction() {
        switch page {
        case 0:
            withAnimation(.smooth) { page = 1 }
        case 1:
            if permissionsReady {
                withAnimation(.smooth) { page = 2 }
            } else if permissionsWereDenied {
                openSystemSettings()
            } else {
                Task { await readiness.requestPermissions() }
            }
        case 2:
            Task { await downloadSelectionAndContinue() }
        default:
            guard let sourceLanguage else { return }
            onComplete(sourceLanguage, targetLanguage, aiIntensity)
        }
    }

    private func toggle(_ language: LanguageOption) {
        if let index = selectedLanguages.firstIndex(of: language) {
            selectedLanguages.remove(at: index)
        } else {
            selectedLanguages.append(language)
        }
    }

    private func isUnavailable(_ language: LanguageOption) -> Bool {
        if case .unavailable = packStates[language] { return true }
        return false
    }

    private func refreshPackStates() async {
        for language in LanguageOption.alphabeticallySorted {
            packStates[language] = await readiness.speechModelState(for: language)
        }
    }

    private func downloadSelectionAndContinue() async {
        guard !selectedLanguages.isEmpty else { return }
        isDownloading = true
        downloadedLanguages = []
        for language in selectedLanguages {
            let state = await readiness.speechModelState(for: language)
            let succeeded: Bool
            if state.isReady {
                succeeded = true
            } else {
                succeeded = await readiness.downloadSpeechModel(for: language)
            }
            packStates[language] = await readiness.speechModelState(for: language)
            if succeeded { downloadedLanguages.append(language) }
        }
        isDownloading = false

        guard downloadedLanguages.count == selectedLanguages.count,
              let first = downloadedLanguages.first else {
            localError = readiness.lastError ?? String(localized: "One or more language packs could not be downloaded.")
            return
        }
        sourceLanguage = first
        targetLanguage = .devicePreferred()
        await readiness.refresh(source: first, target: targetLanguage)

        guard first != targetLanguage else {
            withAnimation(.smooth) { page = 3 }
            return
        }
        isPreparingTranslation = true
        if #available(iOS 26.4, *) {
            translationConfiguration = .init(
                source: first.language,
                target: targetLanguage.language,
                preferredStrategy: .lowLatency
            )
        } else {
            translationConfiguration = .init(
                source: first.language,
                target: targetLanguage.language
            )
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}
