import Foundation
import SwiftData

@MainActor
enum InterruptedSessionRecovery {
    @discardableResult
    static func recover(in context: ModelContext, startedBefore launchDate: Date) throws -> Int {
        let sessions = try context.fetch(FetchDescriptor<SessionRecord>())
        var recoveredCount = 0
        for session in sessions where session.endedAt == nil && session.startedAt < launchDate {
            let lastTimestamp = session.captions.map(\.timestamp).max() ?? 0
            session.endedAt = session.startedAt.addingTimeInterval(max(0, lastTimestamp))
            for caption in session.captions {
                switch caption.translationState {
                case .queued, .preview:
                    caption.translatedText = String(localized: "Translation failed")
                    caption.translationState = .failed
                case .draft, .refining:
                    caption.translationState = .unrefined
                case .refined, .finalized, .unrefined, .aiDisabled, .failed:
                    break
                }
            }
            recoveredCount += 1
        }
        if recoveredCount > 0 { try context.save() }
        return recoveredCount
    }
}
