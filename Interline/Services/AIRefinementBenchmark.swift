import Darwin
import Foundation
import Observation

/// A repeatable, on-device measurement of the exact Foundation Models request
/// used for live caption refinement. It deliberately does not benchmark the
/// Translation framework: that framework is managed by a view-scoped session,
/// while this records the extra cost introduced by contextual AI refinement.
@MainActor
@Observable
final class AIRefinementBenchmark {
    private let refiner = ContextualTranslationRefiner()

    private(set) var activeProfileID: AIRefinementBenchmarkProfile.ID?
    private(set) var results: [AIRefinementBenchmarkProfile.ID: AIRefinementBenchmarkResult] = [:]

    func run(_ profile: AIRefinementBenchmarkProfile) {
        guard activeProfileID == nil else { return }

        let start = DispatchTime.now().uptimeNanoseconds
        activeProfileID = profile.id
        Task { [refiner] in
            let before = ProcessSnapshot.capture()
            let captionResults = await Self.runPassage(using: refiner, profile: profile)
            let after = ProcessSnapshot.capture()
            let end = DispatchTime.now().uptimeNanoseconds
            let result = AIRefinementBenchmarkResult(
                elapsedMilliseconds: Double(end - start) / 1_000_000,
                cpuMilliseconds: max(0, after.cpuMilliseconds - before.cpuMilliseconds),
                memoryDeltaBytes: Int64(clamping: after.residentMemoryBytes)
                    - Int64(clamping: before.residentMemoryBytes),
                residentMemoryBytes: after.residentMemoryBytes,
                thermalState: after.thermalState,
                isLowPowerModeEnabled: after.isLowPowerModeEnabled,
                captionResults: captionResults
            )
            guard activeProfileID == profile.id else { return }
            results[profile.id] = result
            activeProfileID = nil
        }
    }

    func runAll() {
        guard activeProfileID == nil else { return }
        Task {
            for profile in AIRefinementBenchmarkProfile.allCases {
                run(profile)
                while activeProfileID != nil {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
    }

    func result(for profile: AIRefinementBenchmarkProfile) -> AIRefinementBenchmarkResult? {
        results[profile.id]
    }

    private static func runPassage(
        using refiner: ContextualTranslationRefiner,
        profile: AIRefinementBenchmarkProfile
    ) async -> [AIRefinementBenchmarkCaptionResult] {
        var context: [TranslationContextItem] = []
        var captionsSinceRefinement = 0
        var wordsSinceRefinement = 0
        var results: [AIRefinementBenchmarkCaptionResult] = []
        var pendingPeriodicCaptions: [AIRefinementBenchmarkCaption] = []

        for caption in AIRefinementBenchmarkFixture.captions {
            let shouldRefine = profile.shouldRefine(
                caption,
                captionsSinceRefinement: &captionsSinceRefinement,
                wordsSinceRefinement: &wordsSinceRefinement
            )
            if profile.usesPeriodicBatch {
                pendingPeriodicCaptions.append(caption)
                guard shouldRefine else { continue }
                let batch = await refinePeriodicBatch(
                    pendingPeriodicCaptions,
                    precedingContext: context,
                    using: refiner,
                    profile: profile
                )
                results.append(contentsOf: batch.results)
                context.append(contentsOf: batch.context)
                pendingPeriodicCaptions.removeAll(keepingCapacity: true)
                continue
            }
            let outcome: TranslationRefinementResult?
            if shouldRefine {
                outcome = await refiner.refine(
                    source: caption.recognizedSource,
                    fallbackDraft: caption.fastDraft,
                    recentContext: Array(context.suffix(profile.contextCount)),
                    sourceLanguage: .english,
                    targetLanguage: .simplifiedChinese,
                    glossary: "",
                    alternatives: caption.alternatives,
                    recognitionConfidence: caption.confidence,
                    intervalSincePrevious: caption.intervalSincePrevious
                )
            } else {
                outcome = nil
            }

            let resolved = resolve(outcome, fallback: caption.fastDraft)
            context.append(
                TranslationContextItem(
                    source: resolved.correctedSource ?? caption.recognizedSource,
                    translation: resolved.translation,
                    intervalSincePrevious: caption.intervalSincePrevious,
                    recognitionConfidence: caption.confidence
                )
            )
            results.append(
                AIRefinementBenchmarkCaptionResult(
                    caption: caption,
                    translation: resolved.translation,
                    status: resolved.status,
                    usedAI: shouldRefine && resolved.usedAI
                )
            )
        }
        if !pendingPeriodicCaptions.isEmpty {
            let batch = await refinePeriodicBatch(
                pendingPeriodicCaptions,
                precedingContext: context,
                using: refiner,
                profile: profile
            )
            results.append(contentsOf: batch.results)
        }
        return results
    }

    private static func refinePeriodicBatch(
        _ captions: [AIRefinementBenchmarkCaption],
        precedingContext: [TranslationContextItem],
        using refiner: ContextualTranslationRefiner,
        profile: AIRefinementBenchmarkProfile
    ) async -> (
        results: [AIRefinementBenchmarkCaptionResult],
        context: [TranslationContextItem]
    ) {
        let output = await refiner.refineBatch(
            items: captions.enumerated().map { index, caption in
                TranslationBatchItem(
                    position: index + 1,
                    source: caption.recognizedSource,
                    fallbackDraft: caption.fastDraft,
                    alternatives: caption.alternatives,
                    recognitionConfidence: caption.confidence,
                    intervalSincePrevious: caption.intervalSincePrevious
                )
            },
            precedingContext: Array(precedingContext.suffix(profile.contextCount)),
            sourceLanguage: .english,
            targetLanguage: .simplifiedChinese,
            glossary: ""
        )
        let refinedByPosition: [Int: TranslationBatchRefinedItem]
        let failureReason: String?
        switch output {
        case .success(let refined):
            refinedByPosition = Dictionary(uniqueKeysWithValues: refined.map { ($0.position, $0) })
            failureReason = nil
        case .unavailable(let reason), .failed(let reason):
            refinedByPosition = [:]
            failureReason = reason
        }
        let results = captions.enumerated().map { index, caption in
            let refined = refinedByPosition[index + 1]
            return AIRefinementBenchmarkCaptionResult(
                caption: caption,
                translation: refined?.translation ?? caption.fastDraft,
                status: refined == nil
                    ? (failureReason ?? String(localized: "Fast translation retained"))
                    : String(localized: "AI batch refined"),
                usedAI: refined != nil
            )
        }
        let context = captions.enumerated().map { index, caption in
            let refined = refinedByPosition[index + 1]
            return TranslationContextItem(
                source: refined?.correctedSource ?? caption.recognizedSource,
                translation: refined?.translation ?? caption.fastDraft,
                intervalSincePrevious: caption.intervalSincePrevious,
                recognitionConfidence: caption.confidence
            )
        }
        return (results, context)
    }

    private static func resolve(
        _ outcome: TranslationRefinementResult?,
        fallback: String
    ) -> (translation: String, correctedSource: String?, status: String, usedAI: Bool) {
        guard let outcome else {
            return (fallback, nil, String(localized: "Fast translation retained"), false)
        }
        switch outcome {
        case .success(let current, let correctedSource, _, _):
            return (current, correctedSource, String(localized: "AI refined"), true)
        case .unavailable(let reason):
            return (fallback, nil, reason, false)
        case .failed(let reason):
            return (fallback, nil, reason, false)
        }
    }
}

nonisolated enum AIRefinementBenchmarkProfile: String, CaseIterable, Identifiable, Sendable {
    case systemTranslation
    case selective
    case periodic
    case context1
    case context2
    case context3
    case context4
    case context5
    case context6
    case context7
    case context8

    var id: String { rawValue }

    var level: Int {
        switch self {
        case .systemTranslation: 0
        case .selective: 15
        case .periodic: 45
        case .context1: 61
        case .context2: 70
        case .context3: 80
        case .context4: 81
        case .context5: 85
        case .context6: 90
        case .context7: 96
        case .context8: 100
        }
    }

    private var policy: AIRefinementPolicy {
        AIRefinementPolicy(level: level)
    }

    var usesPeriodicBatch: Bool {
        policy.batchesCompletedIntervals
    }

    var title: String {
        switch self {
        case .systemTranslation: String(localized: "0% · System translation only")
        case .selective: String(localized: "1–30% · Low-confidence only")
        case .periodic: String(localized: "31–60% · Periodic refinement")
        case .context1: String(localized: "61% · Every sentence, 1 caption")
        case .context2: String(localized: "70% · Every sentence, 2 captions")
        case .context3: String(localized: "80% · Every sentence, 3 captions")
        case .context4: String(localized: "81% · Every sentence, 4 captions")
        case .context5: String(localized: "85% · Every sentence, 5 captions")
        case .context6: String(localized: "90% · Every sentence, 6 captions")
        case .context7: String(localized: "96% · Every sentence, 7 captions")
        case .context8: String(localized: "100% · Every sentence, 8 captions")
        }
    }

    var contextCount: Int {
        policy.isEnabled ? policy.contextCount : 0
    }

    var detail: String {
        switch self {
        case .systemTranslation:
            String(localized: "No Foundation Models request; reports the AI add-on cost only.")
        case .selective:
            String(localized: "One real refinement with 3 captions; normal use only runs it for uncertain recognition.")
        case .periodic:
            String(localized: "One real refinement with 3 captions; normal use runs it every few sentences.")
        default:
            String(localized: "One real refinement with \(contextCount) fixed preceding captions.")
        }
    }

    func shouldRefine(
        _ caption: AIRefinementBenchmarkCaption,
        captionsSinceRefinement: inout Int,
        wordsSinceRefinement: inout Int
    ) -> Bool {
        switch policy.kind {
        case .off:
            return false
        case .lowConfidence(let threshold):
            return caption.confidence < threshold
                || (caption.confidence < min(0.92, threshold + 0.12)
                    && !caption.alternatives.isEmpty)
        case .periodic(let sentenceInterval, let wordInterval):
            captionsSinceRefinement += 1
            wordsSinceRefinement += max(1, caption.recognizedSource.split(whereSeparator: \.isWhitespace).count)
            guard captionsSinceRefinement >= sentenceInterval
                    || wordsSinceRefinement >= wordInterval else {
                return false
            }
            captionsSinceRefinement = 0
            wordsSinceRefinement = 0
            return true
        case .everySentence:
            return true
        }
    }
}

nonisolated struct AIRefinementBenchmarkResult: Sendable {
    let elapsedMilliseconds: Double
    let cpuMilliseconds: Double
    let memoryDeltaBytes: Int64
    let residentMemoryBytes: UInt64
    let thermalState: String
    let isLowPowerModeEnabled: Bool
    let captionResults: [AIRefinementBenchmarkCaptionResult]

    var refinedCaptionCount: Int {
        captionResults.filter(\.usedAI).count
    }
}

nonisolated struct AIRefinementBenchmarkCaption: Identifiable, Sendable {
    let id: Int
    let intervalSincePrevious: TimeInterval
    let confidence: Double
    let recognizedSource: String
    let alternatives: [String]
    let fastDraft: String
}

nonisolated struct AIRefinementBenchmarkCaptionResult: Identifiable, Sendable {
    let caption: AIRefinementBenchmarkCaption
    let translation: String
    let status: String
    let usedAI: Bool

    var id: Int { caption.id }
}

private nonisolated struct ProcessSnapshot: Sendable {
    let cpuMilliseconds: Double
    let residentMemoryBytes: UInt64
    let thermalState: String
    let isLowPowerModeEnabled: Bool

    static func capture() -> Self {
        var basicInfo = mach_task_basic_info()
        var basicInfoCount = mach_msg_type_number_t(
            MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride
        )
        let memoryStatus = withUnsafeMutablePointer(to: &basicInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicInfoCount)) {
                task_info(
                    mach_task_self_,
                    task_flavor_t(MACH_TASK_BASIC_INFO),
                    $0,
                    &basicInfoCount
                )
            }
        }

        var timeInfo = task_thread_times_info()
        var timeInfoCount = mach_msg_type_number_t(
            MemoryLayout<task_thread_times_info>.stride / MemoryLayout<integer_t>.stride
        )
        let timeStatus = withUnsafeMutablePointer(to: &timeInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(timeInfoCount)) {
                task_info(
                    mach_task_self_,
                    task_flavor_t(TASK_THREAD_TIMES_INFO),
                    $0,
                    &timeInfoCount
                )
            }
        }

        let cpuMilliseconds: Double
        if timeStatus == KERN_SUCCESS {
            cpuMilliseconds = milliseconds(timeInfo.user_time) + milliseconds(timeInfo.system_time)
        } else {
            cpuMilliseconds = 0
        }
        let residentMemoryBytes = memoryStatus == KERN_SUCCESS ? UInt64(basicInfo.resident_size) : 0
        return Self(
            cpuMilliseconds: cpuMilliseconds,
            residentMemoryBytes: residentMemoryBytes,
            thermalState: thermalDescription(ProcessInfo.processInfo.thermalState),
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private static func milliseconds(_ value: time_value_t) -> Double {
        Double(value.seconds) * 1_000 + Double(value.microseconds) / 1_000
    }

    private static func thermalDescription(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: String(localized: "Nominal")
        case .fair: String(localized: "Fair")
        case .serious: String(localized: "Serious")
        case .critical: String(localized: "Critical")
        @unknown default: String(localized: "Unknown")
        }
    }
}

nonisolated enum AIRefinementBenchmarkFixture {
    static let captions: [AIRefinementBenchmarkCaption] = [
        .init(
            id: 1,
            intervalSincePrevious: 0,
            confidence: 0.96,
            recognizedSource: "At the board meeting, Maya said the supplier moved the delivery date from July to September.",
            alternatives: [],
            fastDraft: "在董事会会议上，玛雅说供应商将交货日期从七月改到了九月。"
        ),
        .init(
            id: 2,
            intervalSincePrevious: 4.2,
            confidence: 0.93,
            recognizedSource: "The delay will raise storing costs by around twelve percent.",
            alternatives: ["The delay will raise storage costs by around twelve percent."],
            fastDraft: "延期将使储存成本增加约百分之十二。"
        ),
        .init(
            id: 3,
            intervalSincePrevious: 1.1,
            confidence: 0.51,
            recognizedSource: "Daniel asked her to get a revised rice before Friday.",
            alternatives: ["Daniel asked her to get a revised price before Friday."],
            fastDraft: "丹尼尔请她在周五前拿到修订后的米饭。"
        ),
        .init(
            id: 4,
            intervalSincePrevious: 8.5,
            confidence: 0.79,
            recognizedSource: "She said she would send it after legal checked the contract.",
            alternatives: [],
            fastDraft: "她说法务检查合同后会发送它。"
        ),
        .init(
            id: 5,
            intervalSincePrevious: 2.3,
            confidence: 0.89,
            recognizedSource: "But the chair said that was not enough for the board.",
            alternatives: [],
            fastDraft: "但主席说那对董事会来说还不够。"
        ),
        .init(
            id: 6,
            intervalSincePrevious: 1.8,
            confidence: 0.84,
            recognizedSource: "He wanted an explanation of the change and the risks behind it.",
            alternatives: [],
            fastDraft: "他想要一份对这项变更及其背后风险的说明。"
        ),
        .init(
            id: 7,
            intervalSincePrevious: 12,
            confidence: 0.86,
            recognizedSource: "The legal team prepared a note, although it did not include the new price.",
            alternatives: [],
            fastDraft: "法务团队准备了一份说明，尽管其中没有包含新价格。"
        ),
        .init(
            id: 8,
            intervalSincePrevious: 40,
            confidence: 0.91,
            recognizedSource: "They sent it to the directors just forty seconds before the call.",
            alternatives: [],
            fastDraft: "他们在电话会议前仅四十秒把它发给了董事们。"
        ),
        .init(
            id: 9,
            intervalSincePrevious: 3,
            confidence: 0.88,
            recognizedSource: "When they read it, several directors thought the figures were from last year.",
            alternatives: [],
            fastDraft: "当他们阅读它时，几位董事认为这些数字来自去年。"
        ),
        .init(
            id: 10,
            intervalSincePrevious: 2.1,
            confidence: 0.82,
            recognizedSource: "So the board delayed the vote until the supplier confirmed them.",
            alternatives: ["So the board delayed the vote until the supplier confirmed the figures."],
            fastDraft: "因此，董事会推迟了投票，直到供应商确认它们。"
        )
    ]
}
