import SwiftUI

struct TranslationStatusIndicator: View {
    let state: TranslationState

    var body: some View {
        if let appearance {
            Image(systemName: "circle.fill")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(appearance.color)
                .accessibilityLabel(appearance.label)
        }
    }

    private var appearance: (color: Color, label: LocalizedStringKey)? {
        switch state {
        case .preview:
            (.blue, "Live rough translation")
        case .queued:
            (.orange, "Waiting for translation")
        case .draft, .refining:
            (.orange, "Waiting for Apple Intelligence refinement")
        case .refined:
            (.green, "Apple Intelligence refinement complete")
        case .finalized, .aiDisabled:
            nil
        case .unrefined, .failed:
            (.red, "Refinement unavailable or translation failed")
        }
    }
}

struct TranslationStatusLegend: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            legendRow(color: .blue, text: "Blue — live rough translation")
            legendRow(color: .orange, text: "Orange — waiting for translation or AI refinement")
            legendRow(color: .green, text: "Green — AI refinement complete")
            legendRow(color: .red, text: "Red — refinement unavailable or translation failed")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private func legendRow(color: Color, text: LocalizedStringKey) -> some View {
        HStack(spacing: 9) {
            Image(systemName: "circle.fill")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(text)
        }
    }
}
