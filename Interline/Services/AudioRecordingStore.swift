import Foundation

nonisolated enum AudioRecordingStore {
    static func filename(for sessionID: UUID) -> String {
        "\(sessionID.uuidString).m4a"
    }

    static func url(for filename: String) -> URL? {
        guard !filename.isEmpty else { return nil }
        return try? recordingsDirectory().appending(path: filename)
    }

    static func prepareURL(for sessionID: UUID) throws -> URL {
        try recordingsDirectory().appending(path: filename(for: sessionID))
    }

    static func remove(filename: String?) {
        guard let filename, let url = url(for: filename) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func recordingsDirectory() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = applicationSupport.appending(path: "Recordings", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }
}
