import SwiftUI

struct OnboardingProgressIndicator: View {
    @ObservedObject var model: OnboardingViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            ForEach(OnboardingStepV2.allCases, id: \.self) { step in
                let current = model.currentStep == step
                let status = status(for: step)
                AirwaveIconButton(systemImage: step.systemImage, accessibilityLabel: step.title,
                                  help: "\(step.title) — \(status.description)", isProminent: current,
                                  size: 32, tint: status.tint) {
                    withAnimation(AirwaveMotion.onboarding(reduceMotion)) { model.selectStep(step) }
                }
                .accessibilityValue(current ? "Current page, \(status.description)" : status.description)
                .accessibilityAddTraits(current ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Onboarding progress")
    }

    private func status(for step: OnboardingStepV2) -> (description: String, tint: Color) {
        switch step {
        case .welcome, .hrirPreset: return ("Complete", .white)
        case .liveHealth: return model.runtime.isSetupHealthy ? ("Complete", .white) : ("Needs setup", .secondary)
        case .systemAudio:
            if model.captureFailureGuidance != nil { return ("Action needed", .orange) }
            switch model.permissionPresentation {
            case .verified: return ("Complete", .white)
            case .permissionRequired, .failed: return ("Action needed", .orange)
            case .checking, .unverified: return ("Not checked", .primary)
            }
        }
    }
}
