import SwiftUI

private struct SpeechPackStatus: Identifiable {
    let language: LanguageOption
    let state: ReadinessState
    let canRelease: Bool

    var id: LanguageOption { language }
}

struct LanguagePackManagementView: View {
    @Bindable var readiness: ReadinessService
    let isConversationActive: Bool

    @State private var packs: [SpeechPackStatus] = []
    @State private var activeLanguage: LanguageOption?
    @State private var removalCandidate: LanguageOption?

    var body: some View {
        List {
            if isConversationActive {
                Section {
                    Label(
                        "End the active conversation before changing language packs.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .foregroundStyle(.orange)
                }
            }

            Section {
                ForEach(packs) { pack in
                    SpeechPackRow(
                        pack: pack,
                        isWorking: activeLanguage == pack.language,
                        canManage: !isConversationActive,
                        download: { install(pack.language) },
                        remove: { removalCandidate = pack.language }
                    )
                }
            } header: {
                Text("Speech languages")
            } footer: {
                Text("Downloaded speech packs enable offline transcription. Translation packs are downloaded by iOS for each language pair and can’t be deleted through the Translation framework.")
            }
        }
        .navigationTitle("Language packs")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if packs.isEmpty {
                ProgressView("Checking language packs…")
            }
        }
        .refreshable { await refreshPacks() }
        .task { await refreshPacks() }
        .confirmationDialog(
            "Release offline speech pack?",
            isPresented: removalCandidatePresented,
            titleVisibility: .visible
        ) {
            Button("Release", role: .destructive) {
                guard let removalCandidate else { return }
                Task { await release(removalCandidate) }
            }
            Button("Cancel", role: .cancel) { removalCandidate = nil }
        } message: {
            Text("iOS decides whether to retain or reclaim the released speech asset.")
        }
    }

    private var removalCandidatePresented: Binding<Bool> {
        Binding(
            get: { removalCandidate != nil },
            set: { if !$0 { removalCandidate = nil } }
        )
    }

    private func refreshPacks() async {
        var refreshed: [SpeechPackStatus] = []
        for language in LanguageOption.alphabeticallySorted {
            async let state = readiness.speechModelState(for: language)
            async let canRelease = readiness.canReleaseSpeechModel(for: language)
            refreshed.append(
                SpeechPackStatus(
                    language: language,
                    state: await state,
                    canRelease: await canRelease
                )
            )
        }
        packs = refreshed
    }

    private func install(_ language: LanguageOption) {
        Task {
            activeLanguage = language
            _ = await readiness.downloadSpeechModel(for: language)
            activeLanguage = nil
            await refreshPacks()
        }
    }

    private func release(_ language: LanguageOption) async {
        activeLanguage = language
        _ = await readiness.releaseSpeechModel(for: language)
        activeLanguage = nil
        removalCandidate = nil
        await refreshPacks()
    }
}

private struct SpeechPackRow: View {
    let pack: SpeechPackStatus
    let isWorking: Bool
    let canManage: Bool
    let download: () -> Void
    let remove: () -> Void

    var body: some View {
        LabeledContent {
            if isWorking {
                ProgressView()
            } else if pack.state.isReady, pack.canRelease {
                Button("Release", role: .destructive, action: remove)
                    .buttonStyle(.bordered)
                    .disabled(!canManage)
            } else if !pack.state.isReady,
                      case .needsAction = pack.state {
                Button("Download", action: download)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canManage)
            } else {
                Text(statusLabel)
                    .foregroundStyle(.secondary)
            }
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(pack.language.name)
                Text(statusLabel)
                    .font(.footnote)
                    .foregroundStyle(statusColor)
            }
        }
    }

    private var statusLabel: String {
        if pack.state.isReady, !pack.canRelease {
            return String(localized: "Managed by iOS")
        }
        return pack.state.label
    }

    private var statusColor: Color {
        switch pack.state {
        case .checking: .secondary
        case .ready: .green
        case .needsAction: .orange
        case .unavailable: .red
        }
    }
}
