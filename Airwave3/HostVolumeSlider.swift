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
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        Slider(value: $value, in: 0...maximum, onEditingChanged: { editing = $0 })
            .controlSize(.small).padding(.horizontal, 12).offset(y: 4).frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if editing {
                    GeometryReader { geometry in
                        Text(percent).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                            .padding(.horizontal, 3).frame(height: 16)
                            .background(Color(white: 0.24), in: .capsule)
                            .position(x: 18 + max(0, geometry.size.width - 36) * fraction, y: 8)
                    }
                    .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .accessibilityLabel(label).accessibilityValue(isMuted ? "\(percent), muted" : percent)
            .accessibilityIdentifier(identifier)
    }
}
