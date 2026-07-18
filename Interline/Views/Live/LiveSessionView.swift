import SwiftUI
@preconcurrency import Translation
import UIKit

struct LiveSessionView: View {
    @Bindable var controller: LiveSessionController
    let isCheckingBeforeStart: Bool
    let openMenu: () -> Void
    let startConversation: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("captionFontScale") private var fontScale = 0.8
    @AppStorage("appleIntelligenceTranslationEnabled") private var aiTranslationEnabled = true
    @AppStorage("keepScreenAwake") private var keepScreenAwake = true
    @State private var translationConfiguration: TranslationSession.Configuration?

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showsLanguageHome {
                    languageHome
                } else {
                    liveTranscript(size: geometry.size)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topLeading) {
            menuButton
                .padding(.leading, 4)
                .padding(.top, 8)
        }
        .overlay(alignment: .top) {
            if controller.isActive, let notice = controller.notice {
                noticeView(notice)
                    .padding(.horizontal, 82)
                    .padding(.top, 12)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            recordingControls
                .padding([.trailing, .bottom], 4)
        }
        .onAppear {
            fontScale = min(max(fontScale, 0.55), 1.4)
            controller.configureAIRefinement(enabled: aiTranslationEnabled)
            updateIdleTimer()
        }
        .onChange(of: aiTranslationEnabled) {
            controller.configureAIRefinement(enabled: aiTranslationEnabled)
        }
        .onChange(of: controller.isActive) { updateIdleTimer() }
        .onChange(of: keepScreenAwake) { updateIdleTimer() }
        .onChange(of: scenePhase) { handleScenePhaseChange() }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task(id: translationPairID) {
            await rebuildTranslationConfiguration()
        }
        .translationTask(translationConfiguration) { session in
            await controller.runTranslationSession(session)
        }
        .alert("Conversation error", isPresented: errorPresented) {
            Button("OK") { controller.errorMessage = nil }
        } message: {
            Text(controller.errorMessage ?? String(localized: "Unknown error"))
        }
    }

    private var showsLanguageHome: Bool {
        controller.state == .idle || controller.state == .ending
    }

    private var menuButton: some View {
        Button(action: openMenu) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel("Menu")
    }

    private var languageHome: some View {
        VStack(spacing: 14) {
            languageButton(controller.sourceLanguage, field: .source)

            Image(systemName: "arrow.down")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            languageButton(controller.targetLanguage, field: .target)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
        .padding(.bottom, 48)
    }

    private func languageButton(_ language: LanguageOption, field: LanguageField) -> some View {
        Menu {
            ForEach(supportedLanguages) { option in
                Button {
                    selectLanguage(option, for: field)
                } label: {
                    if option == language {
                        Label(option.name, systemImage: "checkmark")
                    } else {
                        Text(option.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                Text(language.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .frame(minWidth: 210)
            .padding(.vertical, 4)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .disabled(controller.state != .idle)
        .accessibilityLabel(
            field == .source
                ? "Spoken language: \(language.name)"
                : "Translation language: \(language.name)"
        )
    }

    private func noticeView(_ notice: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
            Text(notice)
                .font(.footnote)
                .lineLimit(2)
            Button {
                controller.notice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder
    private func liveTranscript(size: CGSize) -> some View {
        if size.width > size.height || size.width >= 700 {
            HStack(spacing: 0) {
                transcriptPane(language: controller.sourceLanguage, isSource: true)
                Divider()
                transcriptPane(language: controller.targetLanguage, isSource: false)
            }
        } else {
            VStack(spacing: 0) {
                transcriptPane(language: controller.sourceLanguage, isSource: true)
                Divider()
                transcriptPane(language: controller.targetLanguage, isSource: false)
            }
        }
    }

    private func transcriptPane(language: LanguageOption, isSource: Bool) -> some View {
        TranscriptPane(
            language: language,
            captions: controller.captions,
            isSource: isSource,
            fontScale: fontScale
        )
        .background(Color.black)
    }

    private var recordingControls: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 8) {
                if controller.state == .listening || controller.state == .paused {
                    Button(role: .destructive) {
                        Task { await controller.end() }
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 17, weight: .bold))
                            .frame(width: 46, height: 46)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .tint(.red)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .accessibilityLabel("End conversation")
                }

                primaryRecordingButton
            }
        }
        .animation(.smooth(duration: 0.3), value: controller.state)
    }

    @ViewBuilder
    private var primaryRecordingButton: some View {
        switch controller.state {
        case .idle:
            Button(action: startConversation) {
                Group {
                    if isCheckingBeforeStart {
                        ProgressView()
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 20, weight: .bold))
                    }
                }
                .frame(width: 52, height: 52)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .disabled(isCheckingBeforeStart)
            .accessibilityLabel("Start conversation")

        case .starting, .ending:
            ProgressView()
                .controlSize(.large)
                .frame(width: 52, height: 52)
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel(controller.state == .starting ? "Starting" : "Ending")

        case .listening:
            Button {
                controller.pause()
            } label: {
                Image(systemName: "pause.fill")
                    .font(.system(size: 19, weight: .bold))
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Pause conversation")

        case .paused:
            Button {
                Task { await controller.resume() }
            } label: {
                Image(systemName: "play.fill")
                    .font(.system(size: 20, weight: .bold))
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Resume conversation")
        }
    }

    private func selectLanguage(_ language: LanguageOption, for field: LanguageField) {
        guard controller.state == .idle else { return }
        switch field {
        case .source:
            guard language != controller.sourceLanguage else { return }
            if language == controller.targetLanguage {
                controller.swapLanguages()
            } else {
                controller.sourceLanguage = language
            }
        case .target:
            guard language != controller.targetLanguage else { return }
            if language == controller.sourceLanguage {
                controller.swapLanguages()
            } else {
                controller.targetLanguage = language
            }
        }
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )
    }

    private var translationPairID: String {
        "\(controller.sourceLanguage.rawValue)>\(controller.targetLanguage.rawValue)"
    }

    @MainActor
    private func rebuildTranslationConfiguration() async {
        translationConfiguration?.invalidate()
        translationConfiguration = nil
        await Task.yield()
        guard !Task.isCancelled,
              controller.sourceLanguage != controller.targetLanguage else { return }

        if #available(iOS 26.4, *) {
            translationConfiguration = .init(
                source: controller.sourceLanguage.language,
                target: controller.targetLanguage.language,
                preferredStrategy: .lowLatency
            )
        } else {
            translationConfiguration = .init(
                source: controller.sourceLanguage.language,
                target: controller.targetLanguage.language
            )
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
            && controller.isActive
            && scenePhase == .active
    }

    private func handleScenePhaseChange() {
        if scenePhase == .background, controller.state == .listening {
            controller.pause()
            controller.notice = String(localized: "Conversation paused while the app is in the background.")
        }
        updateIdleTimer()
    }

    private var supportedLanguages: [LanguageOption] {
        [.english, .simplifiedChinese]
    }
}

private enum LanguageField {
    case source
    case target
}

private struct TranscriptPane: View {
    let language: LanguageOption
    let captions: [LiveCaption]
    let isSource: Bool
    let fontScale: Double

    private var latestID: UUID? { captions.last?.id }

    var body: some View {
        VStack(spacing: 10) {
            Text(language.name)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .accessibilityAddTraits(.isHeader)

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if captions.isEmpty {
                                ContentUnavailableView(
                                    "Listening…",
                                    systemImage: isSource ? "waveform" : "translate"
                                )
                            } else {
                                ForEach(captions) { caption in
                                    transcriptLine(for: caption)
                                        .id(caption.id)
                                }
                            }
                        }
                        .frame(
                            minHeight: max(0, geometry.size.height - 24),
                            alignment: .bottom
                        )
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                        .padding(.bottom, 110)
                    }
                    .defaultScrollAnchor(.bottom)
                    .onChange(of: latestID) {
                        scrollToLatest(using: proxy)
                    }
                    .onChange(of: captions) {
                        scrollToLatest(using: proxy)
                    }
                }
            }
        }
        .padding(.top, 10)
    }

    @ViewBuilder
    private func transcriptLine(for caption: LiveCaption) -> some View {
        if isSource {
            Text(caption.sourceText)
                .font(.system(size: CGFloat(22 * fontScale), weight: .medium))
                .foregroundStyle(caption.isSourceStable ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        } else if caption.translatedText.isEmpty {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Translating…")
                    .font(.system(size: CGFloat(20 * fontScale)))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            Text(caption.translatedText)
                .font(.system(size: CGFloat(22 * fontScale), weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private func scrollToLatest(using proxy: ScrollViewProxy) {
        guard let latestID else { return }
        withAnimation(.smooth(duration: 0.2)) {
            proxy.scrollTo(latestID, anchor: .bottom)
        }
    }
}
