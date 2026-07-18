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
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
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
            Text("Its transcript will be permanently deleted from this device.")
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
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 42, height: 42)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Close menu")
        }
        .padding(18)
    }

    private func sessionButton(_ session: SessionRecord) -> some View {
        Button {
            selectSession(session)
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(session.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(AppFormatters.sessionDate.string(from: session.startedAt))
                    Text("·")
                    Text("\(session.sourceLanguage.shortName) → \(session.targetLanguage.shortName)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 9)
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
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .padding(18)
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
        modelContext.delete(deleteTarget)
        do {
            try modelContext.save()
            self.deleteTarget = nil
        } catch {
            modelContext.rollback()
            persistenceError = String(
                localized: "Unable to delete the conversation: \(error.localizedDescription)"
            )
        }
    }
}
