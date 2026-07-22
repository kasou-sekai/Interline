import Foundation
import SwiftData

@Model
final class SessionRecord {
    @Attribute(.unique) var id: UUID
    var title: String
    var startedAt: Date
    var endedAt: Date?
    var sourceLanguageCode: String
    var targetLanguageCode: String
    var glossaryText: String
    var wasAIAvailable: Bool
    var summary: String = ""
    var audioFilename: String?
    var capturedDuration: TimeInterval?

    @Relationship(deleteRule: .cascade, inverse: \CaptionRecord.session)
    var captions: [CaptionRecord]

    init(
        id: UUID = UUID(),
        title: String,
        startedAt: Date = .now,
        endedAt: Date? = nil,
        sourceLanguage: LanguageOption,
        targetLanguage: LanguageOption,
        glossaryText: String = "",
        wasAIAvailable: Bool = false,
        summary: String = "",
        audioFilename: String? = nil,
        capturedDuration: TimeInterval? = nil,
        captions: [CaptionRecord] = []
    ) {
        self.id = id
        self.title = title
        self.startedAt = startedAt
        self.endedAt = endedAt
        sourceLanguageCode = sourceLanguage.rawValue
        targetLanguageCode = targetLanguage.rawValue
        self.glossaryText = glossaryText
        self.wasAIAvailable = wasAIAvailable
        self.summary = summary
        self.audioFilename = audioFilename
        self.capturedDuration = capturedDuration
        self.captions = captions
    }

    var sourceLanguage: LanguageOption {
        LanguageOption(rawValue: sourceLanguageCode) ?? .english
    }

    var targetLanguage: LanguageOption {
        LanguageOption(rawValue: targetLanguageCode) ?? .simplifiedChinese
    }

    var duration: TimeInterval {
        if let capturedDuration {
            return max(0, capturedDuration)
        }
        if let endedAt {
            return max(0, endedAt.timeIntervalSince(startedAt))
        }
        return max(0, captions.map(\.timestamp).max() ?? 0)
    }

    var orderedCaptions: [CaptionRecord] {
        captions.sorted { $0.orderIndex < $1.orderIndex }
    }

    var audioURL: URL? {
        guard let audioFilename else { return nil }
        return AudioRecordingStore.url(for: audioFilename)
    }
}
