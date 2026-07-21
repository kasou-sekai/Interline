@preconcurrency import AVFoundation
import Foundation
import Observation

@MainActor
@Observable
final class SessionAudioPlayer {
    private var player: AVAudioPlayer?
    private var progressTask: Task<Void, Never>?
    private var wasPlayingBeforeScrubbing = false

    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var errorMessage: String?

    func toggle(url: URL) async {
        do {
            try loadIfNeeded(url: url)
            guard let player else { return }
            if player.isPlaying {
                player.pause()
                isPlaying = false
                progressTask?.cancel()
            } else {
                try await AudioSessionBridge.configureForPlaybackAndActivate()
                guard player.play() else {
                    throw SessionAudioPlaybackError.couldNotStart
                }
                isPlaying = true
                startProgressUpdates()
            }
        } catch {
            errorMessage = String(localized: "Unable to play audio: \(error.localizedDescription)")
        }
    }

    func seek(to time: TimeInterval, url: URL) {
        do {
            try loadIfNeeded(url: url)
            let target = min(max(0, time), duration)
            player?.currentTime = target
            currentTime = target
        } catch {
            errorMessage = String(localized: "Unable to play audio: \(error.localizedDescription)")
        }
    }

    func setScrubbing(_ isScrubbing: Bool) {
        guard let player else { return }
        if isScrubbing {
            wasPlayingBeforeScrubbing = player.isPlaying
            guard player.isPlaying else { return }
            player.pause()
            isPlaying = false
            progressTask?.cancel()
            progressTask = nil
        } else {
            defer { wasPlayingBeforeScrubbing = false }
            guard wasPlayingBeforeScrubbing else { return }
            guard player.play() else {
                errorMessage = String(
                    localized: "Unable to play audio: \(SessionAudioPlaybackError.couldNotStart.localizedDescription)"
                )
                return
            }
            isPlaying = true
            startProgressUpdates()
        }
    }

    func stop() {
        player?.stop()
        progressTask?.cancel()
        progressTask = nil
        wasPlayingBeforeScrubbing = false
        isPlaying = false
    }

    func clearError() {
        errorMessage = nil
    }

    private func loadIfNeeded(url: URL) throws {
        guard player?.url != url else { return }
        let player = try AVAudioPlayer(contentsOf: url)
        guard player.duration > 0.05 else {
            throw SessionAudioPlaybackError.emptyRecording
        }
        guard player.prepareToPlay() else {
            throw SessionAudioPlaybackError.couldNotPrepare
        }
        self.player = player
        duration = player.duration
        currentTime = 0
    }

    private func startProgressUpdates() {
        progressTask?.cancel()
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player else { return }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    return
                }
                do {
                    try await Task.sleep(for: .milliseconds(100))
                } catch {
                    return
                }
            }
        }
    }
}

private enum SessionAudioPlaybackError: LocalizedError {
    case emptyRecording
    case couldNotPrepare
    case couldNotStart

    var errorDescription: String? {
        switch self {
        case .emptyRecording:
            String(localized: "This recording does not contain playable audio.")
        case .couldNotPrepare:
            String(localized: "The recording could not be prepared for playback.")
        case .couldNotStart:
            String(localized: "Audio playback could not start.")
        }
    }
}
