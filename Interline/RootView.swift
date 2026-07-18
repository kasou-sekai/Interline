import SwiftData
import SwiftUI

struct RootView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var readiness = ReadinessService()
    @State private var liveController = LiveSessionController()
    @AppStorage("hasCompletedInitialPreparation") private var hasCompletedInitialPreparation = false
    @State private var isMenuPresented = false
    @State private var showPreparation = false
    @State private var showSettings = false
    @State private var isCheckingBeforeStart = false
    @State private var selectedSession: SessionRecord?
    @State private var recoveryError: String?

    var body: some View {
        ZStack(alignment: .leading) {
            Color.black.ignoresSafeArea()

            LiveSessionView(
                controller: liveController,
                isCheckingBeforeStart: isCheckingBeforeStart,
                openMenu: presentMenu,
                startConversation: {
                    Task { await startAfterCheckingReadiness() }
                }
            )
            .allowsHitTesting(!isMenuPresented)
            .accessibilityHidden(isMenuPresented)

            if isMenuPresented {
                Color.black.opacity(0.58)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismissMenu)
                    .transition(.opacity)

                GeometryReader { geometry in
                    HistorySidebar(
                        selectSession: openSession,
                        openSettings: openSettings,
                        close: dismissMenu
                    )
                    .frame(width: min(geometry.size.width * 0.88, 430))
                    .padding(.vertical, 8)
                    .padding(.leading, 8)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                }
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .animation(.smooth(duration: 0.28), value: isMenuPresented)
        .task {
            recoverInterruptedSessions()
            await readiness.refresh()
        }
        .alert("Local data", isPresented: recoveryErrorPresented) {
            Button("OK") { recoveryError = nil }
        } message: {
            Text(recoveryError ?? "")
        }
        .fullScreenCover(
            isPresented: Binding(
                get: { !hasCompletedInitialPreparation },
                set: { if !$0 { hasCompletedInitialPreparation = true } }
            )
        ) {
            PreparationView(readiness: readiness, isFirstRun: true) {
                hasCompletedInitialPreparation = true
            }
        }
        .sheet(item: $selectedSession) { session in
            NavigationStack {
                SessionDetailView(session: session)
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(readiness: readiness, liveController: liveController) {
                showSettings = false
                Task {
                    try? await Task.sleep(for: .milliseconds(250))
                    showPreparation = true
                }
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showPreparation) {
            PreparationView(readiness: readiness, isFirstRun: false)
                .preferredColorScheme(.dark)
        }
    }

    private var recoveryErrorPresented: Binding<Bool> {
        Binding(
            get: { recoveryError != nil },
            set: { if !$0 { recoveryError = nil } }
        )
    }

    private func presentMenu() {
        withAnimation(.smooth(duration: 0.28)) {
            isMenuPresented = true
        }
    }

    private func dismissMenu() {
        withAnimation(.smooth(duration: 0.24)) {
            isMenuPresented = false
        }
    }

    private func openSession(_ session: SessionRecord) {
        dismissMenu()
        selectedSession = session
    }

    private func openSettings() {
        dismissMenu()
        showSettings = true
    }

    private func recoverInterruptedSessions() {
        do {
            try InterruptedSessionRecovery.recover(
                in: modelContext,
                startedBefore: AppLaunch.startedAt
            )
        } catch {
            recoveryError = String(
                localized: "Unable to recover an interrupted conversation: \(error.localizedDescription)"
            )
        }
    }

    private func startAfterCheckingReadiness() async {
        guard liveController.state == .idle, !isCheckingBeforeStart else { return }
        isCheckingBeforeStart = true
        await readiness.refresh()
        guard readiness.coreOfflineReady else {
            isCheckingBeforeStart = false
            showPreparation = true
            return
        }
        await liveController.start(in: modelContext)
        isCheckingBeforeStart = false
    }
}
