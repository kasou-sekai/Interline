import SwiftUI
@preconcurrency import Translation
import UIKit

struct PreparationView: View {
    @Bindable var readiness: ReadinessService
    let sourceLanguage: LanguageOption
    let targetLanguage: LanguageOption
    var isFirstRun = false
    var onComplete: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var isPreparingTranslation = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent {
                        Text(readiness.coreOfflineReady ? "Ready" : "Action required")
                            .foregroundStyle(readiness.coreOfflineReady ? .green : .orange)
                    } label: {
                        Label(
                            readiness.coreOfflineReady
                                ? "Ready for offline translation"
                                : "Prepare offline translation",
                            systemImage: readiness.coreOfflineReady
                                ? "checkmark.shield"
                                : "arrow.down.circle"
                        )
                        .font(.headline)
                    }
                }

                Section {
                    ReadinessLine(
                        icon: "mic",
                        title: "Microphone",
                        state: readiness.microphone
                    )
                    ReadinessLine(
                        icon: "waveform.badge.mic",
                        title: "Speech recognition",
                        state: readiness.speechAuthorization
                    )

                    if !readiness.microphone.isReady || !readiness.speechAuthorization.isReady {
                        Button("Allow microphone and speech recognition") {
                            Task { await readiness.requestPermissions() }
                        }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                    }
                } header: {
                    Text("Permissions")
                } footer: {
                    Text("Access is used only while a conversation is running.")
                }

                Section {
                    ReadinessLine(
                        icon: "character.bubble",
                        titleText: String(localized: "Speech model: \(sourceLanguage.name)"),
                        state: readiness.sourceSpeech,
                        actionTitle: readiness.sourceSpeech.isReady ? nil : "Download"
                    ) {
                        Task {
                            await readiness.downloadSpeechModel(
                                for: sourceLanguage,
                                source: sourceLanguage,
                                target: targetLanguage
                            )
                        }
                    }
                    ReadinessLine(
                        icon: "text.bubble",
                        titleText: String(localized: "Speech model: \(targetLanguage.name)"),
                        state: readiness.targetSpeech,
                        actionTitle: readiness.targetSpeech.isReady ? nil : "Download"
                    ) {
                        Task {
                            await readiness.downloadSpeechModel(
                                for: targetLanguage,
                                source: sourceLanguage,
                                target: targetLanguage
                            )
                        }
                    }
                    ReadinessLine(
                        icon: "translate",
                        titleText: String(localized: "Translation: \(sourceLanguage.name) → \(targetLanguage.name)"),
                        state: readiness.translation,
                        actionTitle: readiness.translation.isReady ? nil : "Download"
                    ) {
                        prepareTranslation()
                    }
                } header: {
                    Text("On-device language models")
                } footer: {
                    Text("Models are downloaded once and translation stays on this device.")
                }

                Section("Optional") {
                    ReadinessLine(
                        icon: "apple.intelligence",
                        title: "Apple Intelligence",
                        state: readiness.appleIntelligence
                    )
                }

                if readiness.coreOfflineReady {
                    Section {
                        Button(isFirstRun ? "Continue" : "Done", action: complete)
                            .buttonStyle(.glassProminent)
                            .buttonBorderShape(.capsule)
                            .frame(maxWidth: .infinity)
                    }
                } else if !readiness.microphone.isReady || !readiness.speechAuthorization.isReady {
                    Section {
                        Button("Open System Settings", action: openSettings)
                            .buttonStyle(.glass)
                            .buttonBorderShape(.capsule)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle(isFirstRun ? "Set up Interline" : "Offline preparation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isFirstRun {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                }
            }
            .overlay {
                if readiness.isWorking || isPreparingTranslation {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                    ProgressView("Preparing system resources…")
                        .controlSize(.large)
                        .padding(24)
                        .glassEffect(.regular, in: .rect(cornerRadius: 24))
                }
            }
            .alert("Preparation failed", isPresented: errorPresented) {
                Button("OK") { readiness.lastError = nil }
            } message: {
                Text(readiness.lastError ?? String(localized: "Unknown error"))
            }
            .task { await readiness.refresh(source: sourceLanguage, target: targetLanguage) }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .translationTask(translationConfiguration) { session in
            isPreparingTranslation = true
            defer { isPreparingTranslation = false }
            do {
                if !(await session.isReady) {
                    try await session.prepareTranslation()
                }
                await readiness.markTranslationPrepared(source: sourceLanguage, target: targetLanguage)
            } catch {
                readiness.lastError = error.localizedDescription
            }
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { readiness.lastError != nil },
            set: { if !$0 { readiness.lastError = nil } }
        )
    }

    private func complete() {
        onComplete?()
        dismiss()
    }

    private func prepareTranslation() {
        isPreparingTranslation = true
        if #available(iOS 26.4, *) {
            translationConfiguration = .init(
                source: sourceLanguage.language,
                target: targetLanguage.language,
                preferredStrategy: .lowLatency
            )
        } else {
            translationConfiguration = .init(
                source: sourceLanguage.language,
                target: targetLanguage.language
            )
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

private struct ReadinessLine: View {
    let icon: String
    let title: LocalizedStringKey?
    let titleText: String?
    let state: ReadinessState
    var actionTitle: LocalizedStringKey?
    var action: (() -> Void)?

    init(
        icon: String,
        title: LocalizedStringKey,
        state: ReadinessState,
        actionTitle: LocalizedStringKey? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        titleText = nil
        self.state = state
        self.actionTitle = actionTitle
        self.action = action
    }

    init(
        icon: String,
        titleText: String,
        state: ReadinessState,
        actionTitle: LocalizedStringKey? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        title = nil
        self.titleText = titleText
        self.state = state
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        LabeledContent {
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
            } else {
                Label(state.label, systemImage: statusIcon)
                    .font(.subheadline)
                    .foregroundStyle(statusColor)
            }
        } label: {
            Label {
                if let title {
                    Text(title)
                } else {
                    Text(titleText ?? "")
                }
            } icon: {
                Image(systemName: icon)
            }
        }
    }

    private var statusIcon: String {
        switch state {
        case .checking: "clock"
        case .ready: "checkmark.circle.fill"
        case .needsAction: "exclamationmark.circle.fill"
        case .unavailable: "xmark.circle.fill"
        }
    }

    private var statusColor: Color {
        switch state {
        case .checking: .secondary
        case .ready: .green
        case .needsAction: .orange
        case .unavailable: .red
        }
    }
}
