import SwiftData
import SwiftUI
import UIKit

struct SessionDetailView: View {
    @Bindable var session: SessionRecord

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("showTranslationStatusIndicator") private var showStatusIndicator = true
    @State private var player = SessionAudioPlayer()
    @State private var editingTitle = false
    @State private var draftTitle = ""
    @State private var isBrowsingTranscript = false
    @State private var isUserScrolling = false
    @State private var returnToCurrentTask: Task<Void, Never>?
    @State private var highlightedCaptionID: UUID?
    @State private var persistenceError: String?

    private var captions: [CaptionRecord] { session.orderedCaptions }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        conversationHeader

                        if !session.summary.isEmpty {
                            detailSection(title: "Summary") {
                                Text(session.summary)
                                    .textSelection(.enabled)
                            }
                        }

                        if !session.glossaryText.isEmpty {
                            detailSection(title: "Glossary") {
                                Text(session.glossaryText)
                                    .textSelection(.enabled)
                            }
                        }

                        detailSection(title: "Transcript") {
                            if captions.isEmpty {
                                ContentUnavailableView("No transcript", systemImage: "captions.bubble")
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 28)
                            } else {
                                LazyVStack(spacing: 10) {
                                    ForEach(captions) { caption in
                                        transcriptRow(caption, audioURL: availableAudioURL)
                                            .id(caption.id)
                                    }
                                }
                            }
                        }
                    }
                    .padding(16)
                }
                .scrollContentBackground(.hidden)
                .background(Color.black)
                .onScrollPhaseChange { _, newPhase in
                    handleScrollPhase(
                        newPhase: newPhase,
                        proxy: proxy
                    )
                }
                .onChange(of: player.currentTime) { _, currentTime in
                    let id = captionID(at: currentTime)
                    highlightedCaptionID = id
                    if !isBrowsingTranscript, player.isPlaying, let id {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }

                returnToCurrentButton(proxy: proxy)
                    .padding(.bottom, 12)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let audioURL = availableAudioURL {
                audioPlayer(url: audioURL)
            }
        }
        .navigationTitle(session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        draftTitle = session.title
                        editingTitle = true
                    } label: {
                        Label("Rename", systemImage: "pencil")
                    }

                    Divider()

                    if let textURL {
                        ShareLink(item: textURL) {
                            Label("Export TXT", systemImage: "doc.text")
                        }
                    }
                    if let srtURL {
                        ShareLink(item: srtURL) {
                            Label("Export SRT", systemImage: "captions.bubble")
                        }
                    }
                    if let audioURL = availableAudioURL {
                        ShareLink(item: audioURL) {
                            Label("Export audio", systemImage: "waveform")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More actions")
            }
        }
        .onDisappear {
            returnToCurrentTask?.cancel()
            player.stop()
        }
        .alert("Rename conversation", isPresented: $editingTitle) {
            TextField("Conversation title", text: $draftTitle)
            Button("Save", action: saveTitle)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Local data", isPresented: persistenceErrorPresented) {
            Button("OK") { persistenceError = nil }
        } message: {
            Text(persistenceError ?? "")
        }
        .alert("Audio", isPresented: audioErrorPresented) {
            Button("OK") { player.clearError() }
        } message: {
            Text(player.errorMessage ?? "")
        }
    }

    private var conversationHeader: some View {
        HStack(spacing: 16) {
            Label(AppFormatters.sessionDate.string(from: session.startedAt), systemImage: "calendar")
            Spacer()
            Label(AppFormatters.duration(session.duration), systemImage: "clock")
                .monospacedDigit()
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .padding(16)
        .background(.thinMaterial, in: .rect(cornerRadius: 18))
    }

    private func audioPlayer(url: URL) -> some View {
        HStack(spacing: 14) {
            Button {
                Task { await player.toggle(url: url) }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel(player.isPlaying ? "Pause audio" : "Play audio")

            VStack(spacing: 5) {
                Slider(
                    value: Binding(
                        get: { player.currentTime },
                        set: { player.seek(to: $0, url: url) }
                    ),
                    in: 0...max(player.duration, session.duration, 0.01),
                    onEditingChanged: { isEditing in
                        player.setScrubbing(isEditing)
                    }
                )
                HStack {
                    Text(AppFormatters.timestamp(player.currentTime))
                    Spacer()
                    Text(AppFormatters.timestamp(max(player.duration, session.duration)))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    private func detailSection<Content: View>(
        title: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func transcriptRow(_ caption: CaptionRecord, audioURL: URL?) -> some View {
        let isHighlighted = caption.id == highlightedCaptionID
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                if let audioURL {
                    Button {
                        seek(to: caption, audioURL: audioURL)
                    } label: {
                        Label(
                            AppFormatters.timestamp(caption.timestamp),
                            systemImage: "play.circle"
                        )
                    }
                    .buttonStyle(.plain)
                } else {
                    Text(AppFormatters.timestamp(caption.timestamp))
                }
                Spacer()
                if showStatusIndicator {
                    TranslationStatusIndicator(state: caption.translationState)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(isHighlighted ? Color.accentColor : .secondary)

            Text(caption.sourceText)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            if !caption.translatedText.isEmpty {
                Text(caption.translatedText)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .padding(14)
        .contentShape(.rect)
        .onTapGesture {
            if let audioURL {
                seek(to: caption, audioURL: audioURL)
            }
        }
        .background(
            isHighlighted ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.055),
            in: .rect(cornerRadius: 14)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 14)
                .stroke(isHighlighted ? Color.accentColor.opacity(0.8) : .clear, lineWidth: 1)
        }
        .animation(.easeInOut(duration: 0.2), value: isHighlighted)
    }

    private func seek(to caption: CaptionRecord, audioURL: URL) {
        player.seek(to: caption.timestamp, url: audioURL)
        highlightedCaptionID = caption.id
        returnToCurrentTask?.cancel()
        isBrowsingTranscript = false
    }

    private func captionID(at time: TimeInterval) -> UUID? {
        captions.last(where: { $0.timestamp <= time + 0.05 })?.id
    }

    @ViewBuilder
    private func returnToCurrentButton(proxy: ScrollViewProxy) -> some View {
        if isBrowsingTranscript, availableAudioURL != nil {
            Button {
                returnToCurrentSentence(using: proxy)
            } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Return to current sentence")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func handleScrollPhase(
        newPhase: ScrollPhase,
        proxy: ScrollViewProxy
    ) {
        let wasUserScrolling = isUserScrolling
        isUserScrolling = newPhase.isScrolling && newPhase != .animating

        if isUserScrolling {
            returnToCurrentTask?.cancel()
            guard !isBrowsingTranscript else { return }
            withAnimation(.smooth(duration: 0.2)) {
                isBrowsingTranscript = true
            }
        } else if wasUserScrolling, newPhase == .idle, player.isPlaying {
            scheduleReturnToCurrent(using: proxy)
        }
    }

    private func scheduleReturnToCurrent(using proxy: ScrollViewProxy) {
        returnToCurrentTask?.cancel()
        returnToCurrentTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                return
            }
            guard !Task.isCancelled, player.isPlaying else { return }
            returnToCurrentSentence(using: proxy)
        }
    }

    private func returnToCurrentSentence(using proxy: ScrollViewProxy) {
        returnToCurrentTask?.cancel()
        guard let id = highlightedCaptionID ?? captionID(at: player.currentTime) else { return }
        withAnimation(.smooth(duration: 0.25)) {
            isBrowsingTranscript = false
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private var availableAudioURL: URL? {
        guard let url = session.audioURL,
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    private var safeFilename: String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        return session.title.components(separatedBy: forbidden).joined(separator: "-")
    }

    private var textURL: URL? {
        TranscriptExporter.temporaryFile(
            content: TranscriptExporter.plainText(for: session),
            filename: safeFilename,
            extension: "txt"
        )
    }

    private var srtURL: URL? {
        TranscriptExporter.temporaryFile(
            content: TranscriptExporter.subtitles(for: session),
            filename: safeFilename,
            extension: "srt"
        )
    }

    private var persistenceErrorPresented: Binding<Bool> {
        Binding(
            get: { persistenceError != nil },
            set: { if !$0 { persistenceError = nil } }
        )
    }

    private var audioErrorPresented: Binding<Bool> {
        Binding(
            get: { player.errorMessage != nil },
            set: { if !$0 { player.clearError() } }
        )
    }

    private func saveTitle() {
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        session.title = title
        do {
            try modelContext.save()
        } catch {
            modelContext.rollback()
            persistenceError = String(
                localized: "Unable to rename the conversation: \(error.localizedDescription)"
            )
        }
    }
}
