import SwiftData
import SwiftUI

struct RootView: View {
    @Environment(\.modelContext) private var modelContext
    @State private var readiness = ReadinessService()
    @State private var liveController = LiveSessionController()
    @AppStorage("hasCompletedInitialPreparation") private var hasCompletedInitialPreparation = false
    @AppStorage("aiRefinementIntensity") private var aiRefinementIntensity = 75
    @AppStorage("preferredSourceLanguage") private var preferredSourceLanguage = LanguageOption.english.rawValue
    @AppStorage("preferredTargetLanguage") private var preferredTargetLanguage = LanguageOption.simplifiedChinese.rawValue
    @AppStorage("recordSessionAudio") private var recordSessionAudio = true
    @State private var isMenuPresented = false
    @State private var showPreparation = false
    @State private var showSettings = false
    @State private var isCheckingBeforeStart = false
    @State private var selectedSession: SessionRecord?
    @State private var recoveryError: String?
    @State private var menuDragOffset: CGFloat = 0
    @State private var menuDragProgress: CGFloat = 0

    var body: some View {
        ZStack(alignment: .leading) {
            Color.black.ignoresSafeArea()

            LiveSessionView(
                controller: liveController,
                readiness: readiness,
                isCheckingBeforeStart: isCheckingBeforeStart,
                openMenu: presentMenu,
                startConversation: {
                    Task { await startAfterCheckingReadiness() }
                }
            )
            .id(hasCompletedInitialPreparation)
            .allowsHitTesting(!isMenuPresented)
            .accessibilityHidden(isMenuPresented)

            if isMenuPresented {
                Color.black.opacity(0.58)
                    .ignoresSafeArea()
                    .opacity(1 - menuDragProgress)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismissMenu)
                    .transition(.opacity)

                GeometryReader { geometry in
                    let sidebarWidth = min(geometry.size.width * 0.88, 430)

                    HistorySidebar(
                        selectSession: openSession,
                        openSettings: openSettings,
                        close: dismissMenu
                    )
                    .frame(width: sidebarWidth)
                    .padding(.vertical, 8)
                    .padding(.leading, 8)
                    .offset(x: menuDragOffset)
                    .simultaneousGesture(menuDismissGesture(width: sidebarWidth))
                }
                .transition(.move(edge: .leading))
                .zIndex(1)
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .animation(.smooth(duration: 0.28), value: isMenuPresented)
        .task {
            recoverInterruptedSessions()
            if hasCompletedInitialPreparation {
                liveController.sourceLanguage = LanguageOption(rawValue: preferredSourceLanguage) ?? .english
                liveController.targetLanguage = LanguageOption(rawValue: preferredTargetLanguage) ?? .simplifiedChinese
            }
            await readiness.refresh(
                source: liveController.sourceLanguage,
                target: liveController.targetLanguage
            )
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
            InitialOnboardingView(readiness: readiness) { source, target, aiIntensity in
                liveController.sourceLanguage = source
                liveController.targetLanguage = target
                preferredSourceLanguage = source.rawValue
                preferredTargetLanguage = target.rawValue
                self.aiRefinementIntensity = aiIntensity
                liveController.configureAIRefinement(level: aiIntensity)
                hasCompletedInitialPreparation = true
            }
            .interactiveDismissDisabled()
        }
        .sheet(item: $selectedSession) { session in
            NavigationStack {
                SessionDetailView(session: session)
            }
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(readiness: readiness, liveController: liveController)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showPreparation) {
            PreparationView(
                readiness: readiness,
                sourceLanguage: liveController.sourceLanguage,
                targetLanguage: liveController.targetLanguage
            )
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
        menuDragOffset = 0
        menuDragProgress = 0
        withAnimation(.smooth(duration: 0.28)) {
            isMenuPresented = true
        }
    }

    private func dismissMenu() {
        withAnimation(.smooth(duration: 0.24)) {
            isMenuPresented = false
        }
    }

    private func menuDismissGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                menuDragOffset = min(0, value.translation.width)
                menuDragProgress = min(1, abs(menuDragOffset) / width)
            }
            .onEnded { value in
                let draggedFarEnough = value.translation.width < -(width * 0.25)
                let flickedLeft = value.predictedEndTranslation.width < -(width * 0.4)

                if draggedFarEnough || flickedLeft {
                    dismissMenu()
                } else {
                    withAnimation(.smooth(duration: 0.22)) {
                        menuDragOffset = 0
                        menuDragProgress = 0
                    }
                }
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
        await readiness.refresh(
            source: liveController.sourceLanguage,
            target: liveController.targetLanguage
        )
        guard readiness.coreOfflineReady else {
            isCheckingBeforeStart = false
            showPreparation = true
            return
        }
        await liveController.start(in: modelContext, recordAudio: recordSessionAudio)
        isCheckingBeforeStart = false
    }
}
