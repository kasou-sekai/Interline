import Foundation

enum TranscriptExporter {
    static func markdown(for session: SessionRecord) -> String {
        var lines = [
            "# \(session.title)",
            "",
            String(localized: "- Date: \(AppFormatters.sessionDate.string(from: session.startedAt))"),
            String(localized: "- Languages: \(session.sourceLanguage.name) → \(session.targetLanguage.name)"),
            String(localized: "- Duration: \(AppFormatters.duration(session.duration))"),
            ""
        ]
        if !session.summary.isEmpty {
            lines.append("## AI summary")
            lines.append("")
            lines.append(session.summary)
            lines.append("")
        }
        for caption in session.orderedCaptions {
            lines.append("**[\(AppFormatters.timestamp(caption.timestamp))] \(caption.sourceText)**")
            lines.append("")
            lines.append(caption.translatedText)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func plainText(for session: SessionRecord) -> String {
        var lines = [
            session.title,
            "\(session.sourceLanguage.name) → \(session.targetLanguage.name)",
            ""
        ]
        if !session.summary.isEmpty {
            lines.append(String(localized: "AI summary"))
            lines.append(session.summary)
            lines.append("")
        }
        for caption in session.orderedCaptions {
            lines.append("[\(AppFormatters.timestamp(caption.timestamp))] \(caption.sourceText)")
            lines.append(caption.translatedText)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static func temporaryFile(content: String, filename: String, extension fileExtension: String) -> URL? {
        do {
            let url = FileManager.default.temporaryDirectory
                .appending(path: filename)
                .appendingPathExtension(fileExtension)
            try Data(content.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
