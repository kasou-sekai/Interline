import Foundation
import SwiftData

nonisolated enum TranslationState: String, Codable, Sendable {
    case queued
    case draft
    case refining
    case refined
    /// A high-confidence translation was completed without spending additional
    /// local language-model compute on a speculative rewrite.
    case finalized
    case unrefined
    case aiDisabled
    case failed
}

@Model
final class CaptionRecord {
    @Attribute(.unique) var id: UUID
    var timestamp: TimeInterval
    var sourceText: String
    var translatedText: String
    var isSourceStable: Bool
    var translationStateRaw: String
    var orderIndex: Int
    var session: SessionRecord?

    init(
        id: UUID = UUID(),
        timestamp: TimeInterval,
        sourceText: String,
        translatedText: String = "",
        isSourceStable: Bool = true,
        translationState: TranslationState = .queued,
        orderIndex: Int,
        session: SessionRecord? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.isSourceStable = isSourceStable
        translationStateRaw = translationState.rawValue
        self.orderIndex = orderIndex
        self.session = session
    }

    var translationState: TranslationState {
        get { TranslationState(rawValue: translationStateRaw) ?? .queued }
        set { translationStateRaw = newValue.rawValue }
    }
}
