import SwiftData
import SwiftUI

struct SettingsView: View {
    @Bindable var readiness: ReadinessService
    @Bindable var liveController: LiveSessionController

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("captionFontScale") private var fontScale = 0.8
    @AppStorage("aiRefinementIntensity") private var aiRefinementIntensity = 75
    @AppStorage("keepScreenAwake") private var keepScreenAwake = true
    @AppStorage("recordSessionAudio") private var recordSessionAudio = true
    @AppStorage("showTranslationStatusIndicator") private var showStatusIndicator = true
    @AppStorage("showTranslationErrorNotifications") private var showErrorNotifications = true
    @State private var confirmClear = false
    @State private var clearMessage: String?
    @State private var aiBenchmark = OnboardingAIResponseBenchmark()

    var body: some View {
        NavigationStack {
            Form {
                Section("Transcription") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Text size") {
                            Text("\(Int(fontScale * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $fontScale, in: 0.55...1.4, step: 0.05) {
                            Text("Text size")
                        }
                    }

                    Toggle(isOn: $keepScreenAwake) {
                        Text("Keep screen awake")
                    }

                    Toggle(isOn: $recordSessionAudio) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Record conversation audio")
                            Text("Saved as a compact AAC audio file with the transcript.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(liveController.isActive)
                }

                languagePackSection
                aiRefinementSection

                Section {
                    Toggle(isOn: $showStatusIndicator) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Translation status lights")
                            Text("Show the live status of system translation and AI refinement.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $showErrorNotifications) {
                        Text("Error notifications")
                    }
                } header: {
                    Text("Live translation")
                } footer: {
                    Text("Status lights show refinement progress. Error notifications disappear automatically after a few seconds.")
                }

                Section {
                    TextEditor(text: $liveController.glossary)
                        .frame(minHeight: 110)
                        .scrollContentBackground(.hidden)
                        .disabled(liveController.isActive)
                } header: {
                    Text("Conversation glossary")
                } footer: {
                    Text(liveController.isActive
                         ? "The glossary cannot be changed during an active conversation."
                         : "Add one term per line. It applies to the next conversation.")
                }

                Section("Local data") {
                    Button("Clear all conversations", role: .destructive) {
                        confirmClear = true
                    }
                    .disabled(liveController.isActive)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color.black)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                fontScale = min(max(fontScale, 0.55), 1.4)
                applyAIRefinementIntensity()
            }
            .onDisappear {
                applyAIRefinementIntensity()
            }
            .onChange(of: aiBenchmark.recommendedLevel) { _, recommendation in
                guard let recommendation, readiness.isAppleIntelligenceReady else { return }
                aiRefinementIntensity = recommendation
                applyAIRefinementIntensity()
            }
            .confirmationDialog("Clear all local conversations?", isPresented: $confirmClear) {
                Button("Clear permanently", role: .destructive, action: clearAll)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Local data", isPresented: clearMessagePresented) {
                Button("OK") { clearMessage = nil }
            } message: {
                Text(clearMessage ?? "")
            }
            .alert("AI test failed", isPresented: aiTestErrorPresented) {
                Button("OK") { aiBenchmark.errorMessage = nil }
            } message: {
                Text(aiBenchmark.errorMessage ?? "")
            }
        }
        .background(Color.black)
        .presentationBackground(.black)
    }

    private var clearMessagePresented: Binding<Bool> {
        Binding(
            get: { clearMessage != nil },
            set: { if !$0 { clearMessage = nil } }
        )
    }

    private var aiRefinementSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("AI refinement") {
                    Text("\(aiRefinementIntensity)%")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Slider(
                    value: aiIntensityBinding,
                    in: 0...100,
                    step: 1,
                    onEditingChanged: { isEditing in
                        if !isEditing {
                            applyAIRefinementIntensity()
                        }
                    }
                )
                .accessibilityLabel("AI refinement")
                .disabled(!readiness.isAppleIntelligenceReady || aiBenchmark.isRunning)
                Text(aiPolicySummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                if requiresHighPerformance {
                    Text("This setting requires more phone performance and may cause the device to become warm while Interline is running.")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                if readiness.isAppleIntelligenceReady {
                    Button {
                        Task {
                            await aiBenchmark.run(targetLanguage: liveController.targetLanguage)
                        }
                    } label: {
                        Text(aiBenchmark.results.isEmpty ? "Test on-device AI" : "Test again")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.capsule)
                    .disabled(aiBenchmark.isRunning || liveController.isActive)

                    if aiBenchmark.isRunning {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    }

                    if let recommendation = aiBenchmark.recommendedLevel {
                        Text("Recommended AI intensity: \(recommendation)%. Based on \(aiBenchmark.totalElapsedSeconds, format: .number.precision(.fractionLength(1))) seconds and a normal speaking speed of 150 words per minute.")
                            .font(.footnote)
                            .foregroundStyle(.mint)
                    }
                }
            }
        } header: {
            Text("Apple Intelligence")
        }
    }

    private var languagePackSection: some View {
        Section {
            NavigationLink {
                LanguagePackManagementView(
                    readiness: readiness,
                    isConversationActive: liveController.isActive
                )
            } label: {
                Text("Manage language packs")
            }
        } header: {
            Text("Offline language packs")
        } footer: {
            Text("Download speech languages for offline transcription. iOS manages translation assets and may retain language data after it is released.")
        }
    }

    private var aiIntensityBinding: Binding<Double> {
        Binding(
            get: { Double(aiRefinementIntensity) },
            set: { aiRefinementIntensity = Int($0.rounded()) }
        )
    }

    private var aiTestErrorPresented: Binding<Bool> {
        Binding(
            get: { aiBenchmark.errorMessage != nil },
            set: { if !$0 { aiBenchmark.errorMessage = nil } }
        )
    }

    private var requiresHighPerformance: Bool {
        if case .everySentence = AIRefinementPolicy(level: aiRefinementIntensity).kind {
            return true
        }
        return false
    }

    private func applyAIRefinementIntensity() {
        liveController.configureAIRefinement(level: aiRefinementIntensity)
    }

    private var aiPolicySummary: String {
        switch AIRefinementPolicy(level: aiRefinementIntensity).kind {
        case .off:
            String(localized: "Only the system translation will be shown.")
        case .lowConfidence:
            String(localized: "Only low-confidence captions are refined.")
        case .periodic(let sentences, let words):
            String(localized: "Refine every \(sentences) sentences or \(words) words.")
        case .everySentence(let contextCount):
            String(localized: "Refine every sentence with \(contextCount) recent captions.")
        }
    }

    private func clearAll() {
        guard !liveController.isActive else {
            clearMessage = String(localized: "End the active conversation before clearing local data.")
            return
        }
        do {
            let sessions = try modelContext.fetch(FetchDescriptor<SessionRecord>())
            let hasActiveConversation = sessions.contains { $0.endedAt == nil }
            guard !hasActiveConversation else {
                clearMessage = String(localized: "End the active conversation before clearing local data.")
                return
            }
            try modelContext.delete(model: SessionRecord.self)
            try modelContext.delete(model: CaptionRecord.self)
            try modelContext.save()
            sessions.forEach { AudioRecordingStore.remove(filename: $0.audioFilename) }
            clearMessage = String(localized: "All local conversations were cleared.")
        } catch {
            modelContext.rollback()
            clearMessage = String(localized: "Unable to clear conversations: \(error.localizedDescription)")
        }
    }
}
