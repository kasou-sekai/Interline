import Foundation
import FoundationModels

nonisolated struct ConversationTranscriptItem: Sendable {
    let source: String
    let translation: String
}

@Generable
nonisolated struct ConversationSummaryOutput: Sendable {
    @Guide(description: "A specific, natural title of no more than 12 words. Do not use generic titles such as Conversation Summary.")
    let title: String

    @Guide(description: "A concise summary of the entire conversation in 3 to 5 sentences, preserving important decisions, facts, and follow-up actions.")
    let summary: String
}

actor ConversationSummarizer {
    private let maximumChunkLength = 8_000

    func summarize(
        _ items: [ConversationTranscriptItem],
        sourceLanguage: LanguageOption,
        targetLanguage: LanguageOption
    ) async -> ConversationSummaryOutput? {
        guard !items.isEmpty,
              case .available = SystemLanguageModel.default.availability else {
            return nil
        }

        let transcript = items.enumerated().map { index, item in
            let translation = item.translation.isEmpty ? "(no translation)" : item.translation
            return """
            [\(index + 1)] Source: \(item.source)
            Translation: \(translation)
            """
        }
        var summaries = split(transcript, maximumLength: maximumChunkLength)

        if summaries.count > 1 {
            var compressed: [String] = []
            for chunk in summaries {
                guard let summary = await summarizeChunk(chunk) else { return nil }
                compressed.append(summary)
            }
            summaries = compressed

            while summaries.joined(separator: "\n\n").count > maximumChunkLength {
                let groups = split(summaries, maximumLength: maximumChunkLength)
                var nextLevel: [String] = []
                for group in groups {
                    guard let summary = await summarizeChunk(group) else { return nil }
                    nextLevel.append(summary)
                }
                summaries = nextLevel
            }
        }

        let instructions = """
        Create a faithful title and summary for a completed bilingual conversation.
        Cover the entire conversation. Preserve important facts, decisions, names, numbers, and follow-up actions without inventing details.
        Use the language that best matches the conversation and is most useful to its participants.
        Return only the requested structured output.
        """
        let prompt = """
        Spoken language: \(sourceLanguage.rawValue)
        Translation language: \(targetLanguage.rawValue)

        COMPLETE CONVERSATION OR HIERARCHICAL SUMMARIES:
        \(summaries.joined(separator: "\n\n"))
        """

        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(
                to: prompt,
                generating: ConversationSummaryOutput.self
            )
            let title = Self.clean(response.content.title)
            let summary = Self.clean(response.content.summary)
            guard !title.isEmpty, !summary.isEmpty else { return nil }
            return ConversationSummaryOutput(title: title, summary: summary)
        } catch {
            return nil
        }
    }

    private func summarizeChunk(_ chunk: String) async -> String? {
        let instructions = """
        Summarize every part of this conversation segment faithfully and compactly.
        Preserve decisions, names, numbers, important facts, and follow-up actions.
        Do not add facts or commentary. Return only the summary.
        """
        do {
            let session = LanguageModelSession(instructions: instructions)
            let response = try await session.respond(to: chunk)
            let result = Self.clean(response.content)
            return result.isEmpty ? nil : result
        } catch {
            return nil
        }
    }

    private func split(_ entries: [String], maximumLength: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        for entry in entries {
            if !current.isEmpty, current.count + entry.count + 2 > maximumLength {
                chunks.append(current)
                current = ""
            }
            if entry.count > maximumLength {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                }
                var start = entry.startIndex
                while start < entry.endIndex {
                    let end = entry.index(start, offsetBy: maximumLength, limitedBy: entry.endIndex)
                        ?? entry.endIndex
                    chunks.append(String(entry[start..<end]))
                    start = end
                }
            } else {
                current += current.isEmpty ? entry : "\n\n\(entry)"
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    nonisolated private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
