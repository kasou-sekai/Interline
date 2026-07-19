import SwiftData
import SwiftUI

struct SettingsView: View {
    @Bindable var readiness: ReadinessService
    @Bindable var liveController: LiveSessionController
    let openPreparation: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("captionFontScale") private var fontScale = 0.8
    @AppStorage("aiRefinementIntensity") private var aiRefinementIntensity = 75
    @AppStorage("keepScreenAwake") private var keepScreenAwake = true
    @AppStorage("showTranslationStatusIndicator") private var showStatusIndicator = true
    @AppStorage("showTranslationErrorNotifications") private var showErrorNotifications = true
    @State private var confirmClear = false
    @State private var clearMessage: String?
    @State private var aiBenchmark = AIRefinementBenchmark()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent {
                        Text("Private, on-device translation")
                            .foregroundStyle(.secondary)
                    } label: {
                        Label("Interline", systemImage: "character.bubble")
                            .font(.headline)
                    }
                }

                Section("Transcription") {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledContent("Text size") {
                            Text("\(Int(fontScale * 100))%")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        Slider(value: $fontScale, in: 0.55...1.4, step: 0.05) {
                            Text("Text size")
                        } minimumValueLabel: {
                            Image(systemName: "textformat.size.smaller")
                        } maximumValueLabel: {
                            Image(systemName: "textformat.size.larger")
                        }
                        Text("A clear translation preview")
                            .font(.system(size: 20 * fontScale, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Toggle(isOn: $keepScreenAwake) {
                        Label("Keep screen awake", systemImage: "sun.max")
                    }
                }

                aiRefinementSection
                benchmarkSection

                Section {
                    Toggle(isOn: $showStatusIndicator) {
                        Label("Translation status lights", systemImage: "circlebadge.3.fill")
                    }
                    Toggle(isOn: $showErrorNotifications) {
                        Label("Error notifications", systemImage: "exclamationmark.bubble")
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

                Section("Offline preparation") {
                    Button(action: openPreparation) {
                        LabeledContent {
                            HStack(spacing: 7) {
                                Text(readiness.coreOfflineReady ? "Ready" : "Action required")
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(.secondary)
                        } label: {
                            Label(
                                "Permissions and models",
                                systemImage: readiness.coreOfflineReady
                                    ? "checkmark.shield"
                                    : "arrow.down.circle"
                            )
                        }
                    }
                    .buttonStyle(.plain)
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
            .confirmationDialog("Clear all local conversations?", isPresented: $confirmClear) {
                Button("Clear permanently", role: .destructive, action: clearAll)
                Button("Cancel", role: .cancel) {}
            }
            .alert("Local data", isPresented: clearMessagePresented) {
                Button("OK") { clearMessage = nil }
            } message: {
                Text(clearMessage ?? "")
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
                Text(aiPolicySummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Apple Intelligence")
        } footer: {
            Text("The slider balances translation quality, context, and on-device heat.")
        }
    }

    private var benchmarkSection: some View {
        Section {
            NavigationLink {
                AIRefinementBenchmarkView(benchmark: aiBenchmark)
            } label: {
                Label("Measure AI refinement", systemImage: "gauge.with.dots.needle.67percent")
            }
        } header: {
            Text("On-device AI benchmark")
        } footer: {
            Text("Run fixed examples on this phone to compare delay, CPU time, memory change, and thermal state for each context level.")
        }
    }

    private var aiIntensityBinding: Binding<Double> {
        Binding(
            get: { Double(aiRefinementIntensity) },
            set: { aiRefinementIntensity = Int($0.rounded()) }
        )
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
            let hasActiveConversation = try modelContext
                .fetch(FetchDescriptor<SessionRecord>())
                .contains { $0.endedAt == nil }
            guard !hasActiveConversation else {
                clearMessage = String(localized: "End the active conversation before clearing local data.")
                return
            }
            try modelContext.delete(model: SessionRecord.self)
            try modelContext.delete(model: CaptionRecord.self)
            try modelContext.save()
            clearMessage = String(localized: "All local conversations were cleared.")
        } catch {
            modelContext.rollback()
            clearMessage = String(localized: "Unable to clear conversations: \(error.localizedDescription)")
        }
    }
}
