import Foundation

/// A continuous, on-device quality-versus-heat control. The slider deliberately
/// exposes more than a handful of presets while still mapping every position to
/// a predictable scheduling policy.
nonisolated struct AIRefinementPolicy: Equatable, Sendable {
    enum Kind: Sendable {
        case off
        case lowConfidence(confidenceThreshold: Double)
        case periodic(sentenceInterval: Int, wordInterval: Int)
        case everySentence(contextCount: Int)
    }

    let level: Int

    init(level: Int) {
        self.level = min(max(level, 0), 100)
    }

    var kind: Kind {
        switch level {
        case 0:
            return .off
        case 1...30:
            // At the top of this range, a moderately uncertain result is also
            // reviewed. Alternatives remain a separate uncertainty signal.
            let progress = Double(level - 1) / 29
            return .lowConfidence(confidenceThreshold: 0.50 + progress * 0.30)
        case 31...60:
            let progress = Double(level - 31) / 29
            let sentenceInterval = Int((7 - progress * 5).rounded())
            let wordInterval = Int((72 - progress * 42).rounded())
            return .periodic(
                sentenceInterval: max(2, sentenceInterval),
                wordInterval: max(30, wordInterval)
            )
        case 61...80:
            let progress = Double(level - 61) / 19
            return .everySentence(contextCount: 1 + Int((progress * 2).rounded()))
        default:
            let progress = Double(level - 81) / 19
            return .everySentence(contextCount: 4 + Int((progress * 4).rounded()))
        }
    }

    var isEnabled: Bool {
        if case .off = kind { return false }
        return true
    }

    /// In this range, AI receives every caption accumulated since the prior
    /// checkpoint as one coherent passage rather than only the trigger caption.
    var batchesCompletedIntervals: Bool {
        if case .periodic = kind { return true }
        return false
    }

    var contextCount: Int {
        if case .everySentence(let contextCount) = kind { return contextCount }
        // Selective and periodic refinement still need enough local context to
        // resolve pronouns and continuations without paying for the longest prompt.
        return 3
    }
}
