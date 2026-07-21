import SwiftUI
@preconcurrency import Translation
import UIKit

struct LiveSessionView: View {
    @Bindable var controller: LiveSessionController
    @Bindable var readiness: ReadinessService
    let isCheckingBeforeStart: Bool
    let openMenu: () -> Void
    let startConversation: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("captionFontScale") private var fontScale = 0.8
    @AppStorage("aiRefinementIntensity") private var aiRefinementIntensity = 75
    @AppStorage("keepScreenAwake") private var keepScreenAwake = true
    @AppStorage("showTranslationStatusIndicator") private var showStatusIndicator = true
    @AppStorage("showTranslationErrorNotifications") private var showErrorNotifications = true
    @AppStorage("portraitCaptionLayout") private var portraitLayoutRawValue = CaptionLayout.stacked.rawValue
    @AppStorage("landscapeCaptionLayout") private var landscapeLayoutRawValue = CaptionLayout.sideBySide.rawValue
    @State private var translationConfiguration: TranslationSession.Configuration?
    @State private var noticeDismissTask: Task<Void, Never>?
    @State private var immersionTask: Task<Void, Never>?
    @State private var isImmersed = false
    @State private var sourceScrollID: UUID?
    @State private var targetScrollID: UUID?
    @State private var browsingPane: TranscriptPaneSide?
    @State private var returnToLatestRequest = UUID()
    @State private var returnToLatestTask: Task<Void, Never>?
    @State private var installedLanguages = Set<LanguageOption>()

    var body: some View {
        GeometryReader { geometry in
            Group {
                if showsLanguageHome {
                    languageHome(isLandscape: geometry.size.width > geometry.size.height)
                        .opacity(isImmersed ? 0 : 1)
                        .allowsHitTesting(!isImmersed)
                        .accessibilityHidden(isImmersed)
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
                .opacity(isImmersed ? 0 : 1)
                .allowsHitTesting(!isImmersed)
                .accessibilityHidden(isImmersed)
        }
        .overlay(alignment: .topTrailing) {
            GeometryReader { geometry in
                layoutControl(size: geometry.size)
                    .padding(.trailing, 4)
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
            .opacity(isImmersed ? 0 : 1)
            .allowsHitTesting(!isImmersed)
            .accessibilityHidden(isImmersed)
        }
        .overlay(alignment: .top) {
            if showErrorNotifications,
               controller.isActive,
               let notice = controller.notice {
                noticeView(notice)
                    .padding(.horizontal, 82)
                    .padding(.top, 12)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            recordingControls
                .padding(.trailing, 16)
                .padding(.bottom, 16)
                .opacity(isImmersed ? 0 : 1)
                .allowsHitTesting(!isImmersed)
                .accessibilityHidden(isImmersed)
        }
        .overlay(alignment: .bottom) {
            returnToLatestButton
                .padding(.bottom, 16)
        }
        .animation(.easeInOut(duration: 0.25), value: isImmersed)
        .simultaneousGesture(TapGesture().onEnded { registerScreenInteraction() })
        .onAppear {
            fontScale = min(max(fontScale, 0.55), 1.4)
            controller.configureAIRefinement(level: aiRefinementIntensity)
            updateIdleTimer()
            scheduleNoticeDismissal()
            scheduleImmersion()
        }
        .onChange(of: controller.isActive) { updateIdleTimer() }
        .onChange(of: keepScreenAwake) { updateIdleTimer() }
        .onChange(of: controller.notice) { scheduleNoticeDismissal() }
        .onChange(of: controller.errorMessage) { discardHiddenErrorIfNeeded() }
        .onChange(of: showErrorNotifications) { handleErrorNotificationPreference() }
        .onChange(of: controller.state) { registerScreenInteraction() }
        .onChange(of: scenePhase) { handleScenePhaseChange() }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            noticeDismissTask?.cancel()
            immersionTask?.cancel()
            returnToLatestTask?.cancel()
        }
        .task(id: translationPairID) {
            await rebuildTranslationConfiguration()
        }
        .task {
            await refreshInstalledLanguages()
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

    private var isImmersionEligible: Bool {
        switch controller.state {
        case .listening, .paused:
            true
        case .idle, .starting, .ending:
            false
        }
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

    private func preferredLayout(in size: CGSize) -> CaptionLayout {
        let rawValue = isLandscape(size) ? landscapeLayoutRawValue : portraitLayoutRawValue
        let defaultLayout: CaptionLayout = isLandscape(size) ? .sideBySide : .stacked
        return CaptionLayout(rawValue: rawValue) ?? defaultLayout
    }

    @ViewBuilder
    private func layoutControl(size: CGSize) -> some View {
        if !showsLanguageHome {
            let activeLayout = resolvedLayout(in: size)

            Menu {
                Section("Caption layout") {
                    ForEach(CaptionLayout.allCases) { layout in
                        Button {
                            setPreferredLayout(layout, in: size)
                            registerScreenInteraction()
                        } label: {
                            Label(
                                layout.name,
                                systemImage: layout == activeLayout ? "checkmark" : layout.symbolName
                            )
                        }
                        .disabled(!isLayoutAvailable(layout, in: size))
                    }
                }
            } label: {
                Image(systemName: activeLayout.symbolName)
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Caption layout")
            .accessibilityValue(Text(activeLayout.name))
            .simultaneousGesture(TapGesture().onEnded { registerScreenInteraction() })
        }
    }

    private func languageHome(isLandscape: Bool) -> some View {
        VStack(spacing: isLandscape ? 22 : 30) {
            Text("Interline")
                .font(.system(size: 42, weight: .bold, design: .rounded))
                .offset(y: isLandscape ? -4 : -10)
                .accessibilityAddTraits(.isHeader)

            if isLandscape {
                HStack(spacing: 18) {
                    languageButton(controller.sourceLanguage, field: .source)
                    languageArrow(systemName: "arrow.right")
                    languageButton(controller.targetLanguage, field: .target)
                }
            } else {
                VStack(spacing: 14) {
                    languageButton(controller.sourceLanguage, field: .source)
                    languageArrow(systemName: "arrow.down")
                    languageButton(controller.targetLanguage, field: .target)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 24)
        .padding(.bottom, isLandscape ? 0 : 36)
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
            if supportedLanguages.isEmpty {
                Text("No offline speech languages are installed.")
            }
            Divider()
            Text("Download languages in Settings → Offline language packs.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .onAppear {
                    Task { await refreshInstalledLanguages() }
                }
        } label: {
            HStack(spacing: 8) {
                Text(language.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(controller.state != .idle)
        .accessibilityLabel(
            field == .source
                ? "Spoken language: \(language.name)"
                : "Translation language: \(language.name)"
        )
    }

    private func languageArrow(systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.headline.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }

    private func noticeView(_ notice: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle")
            Text(notice)
                .font(.footnote)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func liveTranscript(size: CGSize) -> some View {
        switch resolvedLayout(in: size) {
        case .inline:
            InlineTranscriptPane(
                sourceLanguage: controller.sourceLanguage,
                targetLanguage: controller.targetLanguage,
                captions: controller.captions,
                fontScale: fontScale,
                showsStatusIndicator: showStatusIndicator,
                showsLanguageLabel: !isImmersed
            )
            .background(Color.black)

        // Inline captions already keep both languages in one scroll view, so
        // sentence-to-sentence synchronization and the center guide are only
        // meaningful in the split layouts.

        case .stacked:
            VStack(spacing: 0) {
                transcriptPane(language: controller.sourceLanguage, isSource: true)
                Divider()
                transcriptPane(language: controller.targetLanguage, isSource: false)
            }

        case .sideBySide:
            HStack(spacing: 0) {
                transcriptPane(language: controller.sourceLanguage, isSource: true)
                Divider()
                transcriptPane(language: controller.targetLanguage, isSource: false)
            }
        }
    }

    private func resolvedLayout(in size: CGSize) -> CaptionLayout {
        let preferredLayout = preferredLayout(in: size)
        return isLayoutAvailable(preferredLayout, in: size) ? preferredLayout : .inline
    }

    private func setPreferredLayout(_ layout: CaptionLayout, in size: CGSize) {
        if isLandscape(size) {
            landscapeLayoutRawValue = layout.rawValue
        } else {
            portraitLayoutRawValue = layout.rawValue
        }
    }

    private func isLandscape(_ size: CGSize) -> Bool {
        size.width > size.height
    }

    private func isLayoutAvailable(_ layout: CaptionLayout, in size: CGSize) -> Bool {
        switch layout {
        case .inline:
            true
        case .stacked:
            size.height >= minimumStackedHeight
        case .sideBySide:
            size.width >= minimumSideBySideWidth
        }
    }

    private var minimumStackedHeight: CGFloat {
        2 * max(235, 260 * fontScale)
    }

    private var minimumSideBySideWidth: CGFloat {
        2 * max(260, 300 * fontScale)
    }

    private func transcriptPane(language: LanguageOption, isSource: Bool) -> some View {
        TranscriptPane(
            language: language,
            captions: controller.captions,
            isSource: isSource,
            fontScale: fontScale,
            showsStatusIndicator: showStatusIndicator,
            showsLanguageLabel: !isImmersed,
            scrollID: isSource ? $sourceScrollID : $targetScrollID,
            isBrowsing: browsingPane != nil,
            showsCenterGuide: browsingPane != nil,
            returnToLatestRequest: returnToLatestRequest,
            onManualScroll: { captionID in
                browse(to: captionID, from: isSource ? .source : .target)
            }
        )
        .background(Color.black)
    }

    @ViewBuilder
    private var returnToLatestButton: some View {
        if browsingPane != nil, !showsLanguageHome {
            Button(action: returnToLatest) {
                Image(systemName: "arrow.down")
                    .font(.system(size: 15, weight: .bold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Return to latest captions")
        }
    }

    private func browse(to captionID: UUID, from pane: TranscriptPaneSide) {
        guard controller.captions.contains(where: { $0.id == captionID }) else { return }
        browsingPane = pane
        withAnimation(.smooth(duration: 0.25)) {
            if pane == .source {
                targetScrollID = captionID
            } else {
                sourceScrollID = captionID
            }
        }
        scheduleReturnToLatest()
    }

    private func returnToLatest() {
        returnToLatestTask?.cancel()
        browsingPane = nil
        sourceScrollID = nil
        targetScrollID = nil
        returnToLatestRequest = UUID()
    }

    private func scheduleReturnToLatest() {
        returnToLatestTask?.cancel()
        returnToLatestTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.25)) {
                returnToLatest()
            }
        }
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
                            .frame(width: 52, height: 52)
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
        .frame(width: 52)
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
            get: { showErrorNotifications && controller.errorMessage != nil },
            set: { if !$0 { controller.errorMessage = nil } }
        )
    }

    private func scheduleNoticeDismissal() {
        noticeDismissTask?.cancel()
        guard let notice = controller.notice else { return }
        guard showErrorNotifications else {
            controller.notice = nil
            return
        }

        noticeDismissTask = Task {
            do {
                try await Task.sleep(for: .seconds(4))
            } catch {
                return
            }
            guard controller.notice == notice else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                controller.notice = nil
            }
        }
    }

    private func handleErrorNotificationPreference() {
        if showErrorNotifications {
            scheduleNoticeDismissal()
        } else {
            noticeDismissTask?.cancel()
            controller.notice = nil
            controller.errorMessage = nil
        }
    }

    private func discardHiddenErrorIfNeeded() {
        if !showErrorNotifications {
            controller.errorMessage = nil
        }
    }

    private func registerScreenInteraction() {
        if isImmersed {
            withAnimation(.easeInOut(duration: 0.25)) {
                isImmersed = false
            }
        }
        scheduleImmersion()
    }

    private func scheduleImmersion() {
        immersionTask?.cancel()
        guard scenePhase == .active, isImmersionEligible else { return }

        immersionTask = Task {
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                isImmersed = true
            }
        }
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
        if scenePhase == .active {
            registerScreenInteraction()
        } else {
            immersionTask?.cancel()
        }
    }

    private var supportedLanguages: [LanguageOption] {
        LanguageOption.alphabeticallySorted.filter { installedLanguages.contains($0) }
    }

    private func refreshInstalledLanguages() async {
        var refreshed = Set<LanguageOption>()
        for language in LanguageOption.alphabeticallySorted {
            if (await readiness.speechModelState(for: language)).isReady {
                refreshed.insert(language)
            }
        }
        installedLanguages = refreshed
    }
}

private enum CaptionLayout: String, CaseIterable, Identifiable {
    case inline
    case stacked
    case sideBySide

    var id: String { rawValue }

    var name: LocalizedStringKey {
        switch self {
        case .inline: "Inline"
        case .stacked: "Stacked"
        case .sideBySide: "Side by side"
        }
    }

    var symbolName: String {
        switch self {
        case .inline: "text.alignleft"
        case .stacked: "rectangle.split.1x2"
        case .sideBySide: "rectangle.split.2x1"
        }
    }
}

private enum LanguageField {
    case source
    case target
}

private enum TranscriptPaneSide {
    case source
    case target
}

private struct InlineTranscriptPane: View {
    let sourceLanguage: LanguageOption
    let targetLanguage: LanguageOption
    let captions: [LiveCaption]
    let fontScale: Double
    let showsStatusIndicator: Bool
    let showsLanguageLabel: Bool

    private var latestID: UUID? { captions.last?.id }

    var body: some View {
        VStack(spacing: 10) {
            if showsLanguageLabel {
                HStack(spacing: 8) {
                    languageLabel(sourceLanguage)
                    Image(systemName: "arrow.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    languageLabel(targetLanguage)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(sourceLanguage.name) to \(targetLanguage.name)")
            }

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if captions.isEmpty {
                                ContentUnavailableView(
                                    "Listening…",
                                    systemImage: "translate"
                                )
                            } else {
                                ForEach(captions) { caption in
                                    captionRow(caption)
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
                    .onChange(of: captions.last) { oldValue, newValue in
                        guard oldValue?.id == newValue?.id else { return }
                        scrollToLatest(using: proxy, animated: false)
                    }
                }
            }
        }
        .padding(.top, 10)
    }

    private func languageLabel(_ language: LanguageOption) -> some View {
        Text(language.name)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
    }

    @ViewBuilder
    private func captionRow(_ caption: LiveCaption) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(caption.sourceText)
                .font(.system(size: CGFloat(22 * fontScale), weight: .medium))
                .foregroundStyle(caption.isSourceStable ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)

            if caption.translatedText.isEmpty {
                HStack(spacing: 8) {
                    if showsStatusIndicator {
                        TranslationStatusIndicator(state: caption.translationState)
                    }
                    ProgressView()
                        .controlSize(.small)
                    Text("Translating…")
                        .font(.system(size: CGFloat(20 * fontScale)))
                }
                .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if showsStatusIndicator {
                        TranslationStatusIndicator(state: caption.translationState)
                    }
                    Text(caption.translatedText)
                        .font(.system(size: CGFloat(22 * fontScale), weight: .medium))
                        .textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func scrollToLatest(using proxy: ScrollViewProxy, animated: Bool = true) {
        guard let latestID else { return }
        let scroll = {
            proxy.scrollTo(latestID, anchor: .bottom)
        }
        if animated {
            withAnimation(.smooth(duration: 0.2)) {
                scroll()
            }
        } else {
            scroll()
        }
    }
}

private struct TranscriptPane: View {
    let language: LanguageOption
    let captions: [LiveCaption]
    let isSource: Bool
    let fontScale: Double
    let showsStatusIndicator: Bool
    let showsLanguageLabel: Bool
    @Binding var scrollID: UUID?
    let isBrowsing: Bool
    let showsCenterGuide: Bool
    let returnToLatestRequest: UUID
    let onManualScroll: (UUID) -> Void

    private var latestID: UUID? { captions.last?.id }
    @State private var isUserScrolling = false

    var body: some View {
        VStack(spacing: 10) {
            if showsLanguageLabel {
                Text(language.name)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .accessibilityAddTraits(.isHeader)
            }

            GeometryReader { geometry in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            Color.clear
                                .frame(height: geometry.size.height / 2)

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

                            Color.clear
                                .frame(height: geometry.size.height / 2)
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                    }
                    .scrollPosition(id: $scrollID, anchor: .center)
                    .background(alignment: .center) {
                        if showsCenterGuide {
                            Rectangle()
                                .fill(.white.opacity(0.55))
                                .frame(height: 1)
                                .allowsHitTesting(false)
                        }
                    }
                    .onAppear {
                        scrollToLatest(using: proxy, animated: false)
                    }
                    .onChange(of: latestID) {
                        guard !isBrowsing else { return }
                        scrollToLatest(using: proxy)
                    }
                    .onChange(of: captions.last) { oldValue, newValue in
                        guard oldValue?.id == newValue?.id else { return }
                        guard !isBrowsing else { return }
                        scrollToLatest(using: proxy, animated: false)
                    }
                    .onChange(of: returnToLatestRequest) {
                        scrollToLatest(using: proxy)
                    }
                    .onChange(of: scrollID) { _, captionID in
                        guard isUserScrolling, let captionID else { return }
                        onManualScroll(captionID)
                    }
                    .onScrollPhaseChange { _, newPhase in
                        let wasUserScrolling = isUserScrolling
                        isUserScrolling = newPhase.isScrolling && newPhase != .animating
                        if isUserScrolling, let scrollID {
                            onManualScroll(scrollID)
                        } else if wasUserScrolling,
                                  newPhase == .idle,
                                  let scrollID {
                            // Settle the sentence the user stopped on exactly
                            // on the guide. The paired pane receives the same
                            // id through `onManualScroll`.
                            onManualScroll(scrollID)
                            withAnimation(.smooth(duration: 0.2)) {
                                proxy.scrollTo(scrollID, anchor: .center)
                            }
                        }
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
                if showsStatusIndicator {
                    TranslationStatusIndicator(state: caption.translationState)
                }
                ProgressView()
                    .controlSize(.small)
                Text("Translating…")
                    .font(.system(size: CGFloat(20 * fontScale)))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if showsStatusIndicator {
                    TranslationStatusIndicator(state: caption.translationState)
                }
                Text(caption.translatedText)
                    .font(.system(size: CGFloat(22 * fontScale), weight: .medium))
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func scrollToLatest(using proxy: ScrollViewProxy, animated: Bool = true) {
        guard let latestID else { return }
        let scroll = {
            proxy.scrollTo(latestID, anchor: .bottom)
        }
        if animated {
            withAnimation(.smooth(duration: 0.2)) {
                scroll()
            }
        } else {
            scroll()
        }
    }
}
