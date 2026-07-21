import SwiftData
import SwiftUI

struct HistorySidebar: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SessionRecord.startedAt, order: .reverse) private var allSessions: [SessionRecord]

    let selectSession: (SessionRecord) -> Void
    let openSettings: () -> Void
    let close: () -> Void

    @State private var renameTarget: SessionRecord?
    @State private var deleteTarget: SessionRecord?
    @State private var draftTitle = ""
    @State private var persistenceError: String?

    private var sessions: [SessionRecord] {
        allSessions.filter { $0.endedAt != nil }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            Group {
                if sessions.isEmpty {
                    ContentUnavailableView(
                        "No conversations yet",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Completed transcriptions will appear here.")
                    )
                } else {
                    List(sessions) { session in
                        sessionButton(session)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(
                                EdgeInsets(top: 3, leading: 14, bottom: 3, trailing: 14)
                            )
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .environment(\.defaultMinListRowHeight, 48)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            settingsButton
        }
        .background(Color.clear)
        .glassEffect(.regular, in: .rect(cornerRadius: 34))
        .preferredColorScheme(.dark)
        .alert("Rename conversation", isPresented: renamePresented) {
            TextField("Conversation title", text: $draftTitle)
            Button("Save", action: renameSession)
            Button("Cancel", role: .cancel) { renameTarget = nil }
        }
        .confirmationDialog(
            "Delete this conversation?",
            isPresented: deletePresented,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive, action: deleteSession)
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("Its transcript and audio will be permanently deleted from this device.")
        }
        .alert("Local data", isPresented: persistenceErrorPresented) {
            Button("OK") { persistenceError = nil }
        } message: {
            Text(persistenceError ?? "")
        }
    }

    private var header: some View {
        HStack {
            Text("History")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Close menu")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func sessionButton(_ session: SessionRecord) -> some View {
        Button {
            selectSession(session)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Text(AppFormatters.sessionDate.string(from: session.startedAt))
                    Text("·")
                    Text("\(session.sourceLanguage.shortName) → \(session.targetLanguage.shortName)")
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                draftTitle = session.title
                renameTarget = session
            } label: {
                Label("Rename", systemImage: "pencil")
            }

            Button(role: .destructive) {
                deleteTarget = session
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .accessibilityHint("Long press to rename or delete")
    }

    private var settingsButton: some View {
        Button(action: openSettings) {
            Label("Settings", systemImage: "gearshape")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var renamePresented: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )
    }

    private var deletePresented: Binding<Bool> {
        Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )
    }

    private var persistenceErrorPresented: Binding<Bool> {
        Binding(
            get: { persistenceError != nil },
            set: { if !$0 { persistenceError = nil } }
        )
    }

    private func renameSession() {
        guard let renameTarget else { return }
        let title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        renameTarget.title = title
        do {
            try modelContext.save()
            self.renameTarget = nil
        } catch {
            modelContext.rollback()
            persistenceError = String(
                localized: "Unable to rename the conversation: \(error.localizedDescription)"
            )
        }
    }

    private func deleteSession() {
        guard let deleteTarget else { return }
        let audioFilename = deleteTarget.audioFilename
        modelContext.delete(deleteTarget)
        do {
            try modelContext.save()
            AudioRecordingStore.remove(filename: audioFilename)
            self.deleteTarget = nil
        } catch {
            modelContext.rollback()
            persistenceError = String(
                localized: "Unable to delete the conversation: \(error.localizedDescription)"
            )
        }
    }
}
