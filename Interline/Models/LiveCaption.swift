import Foundation

nonisolated struct LiveCaption: Identifiable, Equatable {
    let id: UUID
    var timestamp: TimeInterval
    var sourceText: String
    var translatedText: String
    var isSourceStable: Bool
    var translationState: TranslationState
    var orderIndex: Int
}
