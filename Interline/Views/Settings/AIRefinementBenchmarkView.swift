import SwiftUI

struct AIRefinementBenchmarkView: View {
    @Bindable var benchmark: AIRefinementBenchmark

    var body: some View {
        List {
            Section {
                Text("Each button starts an end-to-end measurement at the moment it is tapped. The test uses the same on-device Foundation Models refinement call as live captions, with a fixed English-to-Chinese example and the stated amount of preceding context.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Run all profiles", action: benchmark.runAll)
                    .disabled(benchmark.activeProfileID != nil)
            } header: {
                Text("How to measure")
            } footer: {
                Text("For a useful comparison, keep the phone in the same thermal state and repeat a profile after the first run. The first call may include model wake-up time.")
            }

            Section("Fixed 10-caption passage") {
                Text("The captions are processed in order. Each profile receives its own previous translated captions, timing, confidence, and recognition alternatives. The passage deliberately includes wrong ASR words and ambiguous pronouns.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                ForEach(AIRefinementBenchmarkFixture.captions) { caption in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(caption.id). \(caption.recognizedSource)")
                        Text(metadata(for: caption))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !caption.alternatives.isEmpty {
                            Text("Alternatives: \(caption.alternatives.joined(separator: " · "))")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }

            Section("Profiles") {
                ForEach(AIRefinementBenchmarkProfile.allCases) { profile in
                    profileRow(profile)
                }
            }

            Section("Metric notes") {
                Text("Time includes the button-to-result delay. CPU time is process CPU consumed during that interval. Memory is the process resident-memory change from start to finish, not a peak-memory or battery-energy measurement.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("On-device AI benchmark")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func profileRow(_ profile: AIRefinementBenchmarkProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.title)
                        .font(.headline)
                    Text(profile.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if benchmark.activeProfileID == profile.id {
                    ProgressView()
                } else {
                    Button(benchmark.result(for: profile) == nil ? "Test" : "Test again") {
                        benchmark.run(profile)
                    }
                    .buttonStyle(.bordered)
                    .disabled(benchmark.activeProfileID != nil)
                }
            }

            if let result = benchmark.result(for: profile) {
                Divider()
                HStack(spacing: 12) {
                    metric("Time", value: milliseconds(result.elapsedMilliseconds))
                    metric("CPU", value: milliseconds(result.cpuMilliseconds))
                    metric("Memory", value: memory(result.memoryDeltaBytes))
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                Text("Thermal: \(result.thermalState) · Low Power Mode: \(result.isLowPowerModeEnabled ? "On" : "Off")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("AI refined \(result.refinedCaptionCount) of 10 captions.")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                ForEach(result.captionResults) { captionResult in
                    captionResultRow(captionResult)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func captionResultRow(_ result: AIRefinementBenchmarkCaptionResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(result.caption.id). \(result.usedAI ? "AI" : "Fast")")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(result.usedAI ? .mint : .secondary)
                Text(result.status)
                    .font(.caption)
                    .foregroundStyle(result.usedAI ? Color.secondary : Color.orange)
            }
            Text("ASR: \(result.caption.recognizedSource)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Fast: \(result.caption.fastDraft)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Shown: \(result.translation)")
                .font(.footnote)
        }
        .padding(.vertical, 4)
    }

    private func metadata(for caption: AIRefinementBenchmarkCaption) -> String {
        let interval = String(format: "+%.1f s", caption.intervalSincePrevious)
        let confidence = String(format: "%.0f%% confidence", caption.confidence * 100)
        return "\(interval) · \(confidence)"
    }

    private func metric(_ label: String, value: String) -> some View {
        Text("\(label) \(value)")
    }

    private func milliseconds(_ value: Double) -> String {
        value >= 1_000
            ? String(format: "%.2f s", value / 1_000)
            : String(format: "%.0f ms", value)
    }

    private func memory(_ bytes: Int64) -> String {
        let megabytes = Double(abs(bytes)) / 1_048_576
        let prefix = bytes >= 0 ? "+" : "−"
        return "\(prefix)\(String(format: "%.1f", megabytes)) MB"
    }
}
