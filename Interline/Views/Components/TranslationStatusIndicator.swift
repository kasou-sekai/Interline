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
