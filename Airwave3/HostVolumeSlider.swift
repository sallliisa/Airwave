import SwiftUI

struct HostVolumeSlider: View {
    @Binding var value: Double
    let maximum: Double
    let label: String
    let identifier: String
    var isMuted = false
    @State private var editing = false

    var body: some View {
        let fraction = value / maximum
        let text = fraction.formatted(.percent.precision(.fractionLength(0)))
        Slider(value: $value, in: 0...maximum, onEditingChanged: { editing = $0 })
            .controlSize(.small)
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
            .accessibilityValue(isMuted ? "\(text), muted" : text)
            .overlay {
                if editing {
                    GeometryReader { frame in
                        Text(text)
                            .font(.caption.monospacedDigit())
                            .padding(.horizontal, 4)
                            .background(.regularMaterial, in: Capsule())
                            .position(x: 7 + (frame.size.width - 14) * fraction, y: -3)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
    }
}
