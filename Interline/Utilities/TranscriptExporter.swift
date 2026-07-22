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

    static func subtitles(for session: SessionRecord) -> String {
        let captions = session.orderedCaptions
        return captions.enumerated().map { index, caption in
            let end: TimeInterval
            if captions.indices.contains(index + 1) {
                end = max(caption.timestamp + 0.5, captions[index + 1].timestamp - 0.001)
            } else {
                end = max(caption.timestamp + 2, session.duration)
            }
            return [
                "\(index + 1)",
                "\(srtTimestamp(caption.timestamp)) --> \(srtTimestamp(end))",
                caption.sourceText,
                caption.translatedText
            ].joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private static func srtTimestamp(_ interval: TimeInterval) -> String {
        let milliseconds = max(0, Int((interval * 1_000).rounded()))
        let hours = milliseconds / 3_600_000
        let minutes = (milliseconds / 60_000) % 60
        let seconds = (milliseconds / 1_000) % 60
        let remainder = milliseconds % 1_000
        return String(format: "%02d:%02d:%02d,%03d", hours, minutes, seconds, remainder)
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
