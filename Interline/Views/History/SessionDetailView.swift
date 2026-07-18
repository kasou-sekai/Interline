import SwiftData
import SwiftUI
import UIKit

struct SessionDetailView: View {
    @Bindable var session: SessionRecord

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @AppStorage("showTranslationStatusIndicator") private var showStatusIndicator = true
    @State private var editingTitle = false
    @State private var draftTitle = ""
    @State private var copied = false
    @State private var persistenceError: String?

    var body: some View {
        List {
            Section("Conversation") {
                LabeledContent("Languages") {
                    Text("\(session.sourceLanguage.name) → \(session.targetLanguage.name)")
                }
                LabeledContent("Date") {
                    Text(AppFormatters.sessionDate.string(from: session.startedAt))
                }
                LabeledContent("Duration") {
                    Text(AppFormatters.duration(session.duration))
                        .monospacedDigit()
                }
            }

            if !session.summary.isEmpty {
                Section("Summary") {
                    Text(session.summary)
                        .textSelection(.enabled)
                }
            }

            if !session.glossaryText.isEmpty {
                Section("Glossary") {
                    Text(session.glossaryText)
                        .textSelection(.enabled)
                }
            }

            Section("Transcript") {
                if session.orderedCaptions.isEmpty {
                    ContentUnavailableView(
                        "No transcript",
                        systemImage: "captions.bubble"
                    )
                } else {
                    ForEach(session.orderedCaptions) { caption in
                        transcriptRow(caption)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color.black)
        .navigationTitle(session.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") { dismiss() }
            }

            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = TranscriptExporter.plainText(for: session)
                    copied = true
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel("Copy transcript")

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
                    if let markdownURL {
                        ShareLink(item: markdownURL) {
                            Label("Export Markdown", systemImage: "text.document")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More actions")
            }
        }
        .alert("Rename conversation", isPresented: $editingTitle) {
            TextField("Conversation title", text: $draftTitle)
            Button("Save", action: saveTitle)
            Button("Cancel", role: .cancel) {}
        }
        .alert("Copied", isPresented: $copied) {
            Button("OK") {}
        } message: {
            Text("The complete transcript was copied to the clipboard.")
        }
        .alert("Local data", isPresented: persistenceErrorPresented) {
            Button("OK") { persistenceError = nil }
        } message: {
            Text(persistenceError ?? "")
        }
    }

    private func transcriptRow(_ caption: CaptionRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(AppFormatters.timestamp(caption.timestamp))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            LabeledContent {
                Text(caption.sourceText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            } label: {
                Text(session.sourceLanguage.shortName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            LabeledContent {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if showStatusIndicator {
                        TranslationStatusIndicator(state: caption.translationState)
                    }
                    Text(caption.translatedText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            } label: {
                Text(session.targetLanguage.shortName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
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

    private var markdownURL: URL? {
        TranscriptExporter.temporaryFile(
            content: TranscriptExporter.markdown(for: session),
            filename: safeFilename,
            extension: "md"
        )
    }

    private var persistenceErrorPresented: Binding<Bool> {
        Binding(
            get: { persistenceError != nil },
            set: { if !$0 { persistenceError = nil } }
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
