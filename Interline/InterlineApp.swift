import SwiftData
import SwiftUI

@main
struct InterlineApp: App {
    private let container: ModelContainer?
    private let startupError: String?

    init() {
        do {
            container = try ModelContainer(for: SessionRecord.self, CaptionRecord.self)
            startupError = nil
        } catch {
            container = nil
            startupError = String(
                localized: "Unable to create the local database: \(error.localizedDescription)"
            )
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container {
                RootView()
                    .modelContainer(container)
            } else {
                ContentUnavailableView(
                    "Local database unavailable",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text(startupError ?? String(localized: "Unknown error"))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.ignoresSafeArea())
                .preferredColorScheme(.dark)
            }
        }
    }
}

nonisolated enum AppLaunch {
    static let startedAt = Date.now
}
