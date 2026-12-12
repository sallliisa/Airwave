import AppKit
import SwiftUI

@MainActor
struct HostVolumeSlider: NSViewRepresentable {
    @Binding var value: Double
    let maximum: Double
    let label: String
    let identifier: String
    var isMuted = false
    @Environment(\.isEnabled) private var isEnabled

    func makeNSView(context: Context) -> Control { Control() }

    func updateNSView(_ control: Control, context: Context) {
        control.value = $value
        control.isMuted = isMuted
        control.slider.maxValue = maximum
        control.slider.isEnabled = isEnabled
        control.slider.setAccessibilityLabel(label)
        control.slider.setAccessibilityIdentifier(identifier)
        control.showValue()
    }

    final class Control: NSView {
        let slider = NSSlider(frame: .zero)
        var value = Binding<Double>.constant(0)
        var isMuted = false
        private let bubble = NSView()
        private let percentage = NSTextField(labelWithString: "")

        init() {
            super.init(frame: .zero)
            appearance = NSAppearance(named: .darkAqua)
            let cell = DragSliderCell()
            cell.bubble = bubble
            slider.cell = cell
            slider.controlSize = .small
            slider.isContinuous = true
            slider.target = self
            slider.action = #selector(changeVolume)
            addSubview(slider)

            bubble.wantsLayer = true
            bubble.layer?.backgroundColor = NSColor(white: 0.24, alpha: 1).cgColor
            bubble.layer?.cornerRadius = 8
            bubble.isHidden = true
            addSubview(bubble)

            percentage.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
            percentage.textColor = .labelColor
            percentage.setAccessibilityElement(false)
            bubble.addSubview(percentage)
        }

        required init?(coder: NSCoder) { nil }

        override func layout() {
            super.layout()
            let sliderHeight = slider.intrinsicContentSize.height
            let horizontalInset: CGFloat = 12
            slider.frame = NSRect(x: horizontalInset, y: (bounds.height - sliderHeight) / 2 - 4,
                                  width: max(0, bounds.width - horizontalInset * 2), height: sliderHeight)
            guard let cell = slider.cell as? NSSliderCell else { return }
            let thumb = slider.convert(cell.knobRect(flipped: slider.isFlipped), to: self)
            let textSize = percentage.fittingSize
            let bubbleWidth = textSize.width + 6
            bubble.frame = NSRect(x: thumb.midX - bubbleWidth / 2, y: thumb.maxY + 1, width: bubbleWidth, height: 16)
            percentage.frame = NSRect(x: 3, y: (bubble.bounds.height - textSize.height) / 2,
                                      width: textSize.width, height: textSize.height)
        }

        @objc private func changeVolume() {
            value.wrappedValue = slider.doubleValue
            showValue()
        }

        func showValue() {
            let level = value.wrappedValue
            slider.doubleValue = level
            let text = (level / slider.maxValue).formatted(.percent.precision(.fractionLength(0)))
            percentage.stringValue = text
            slider.setAccessibilityValueDescription(isMuted ? "\(text), muted" : text)
            needsLayout = true
            if !bubble.isHidden { layoutSubtreeIfNeeded() }
        }
    }

    private final class DragSliderCell: NSSliderCell {
        weak var bubble: NSView?

        override func continueTracking(last lastPoint: NSPoint, current currentPoint: NSPoint, in controlView: NSView) -> Bool {
            if currentPoint != lastPoint { bubble?.isHidden = false }
            return super.continueTracking(last: lastPoint, current: currentPoint, in: controlView)
        }

        override func trackMouse(with event: NSEvent, in cellFrame: NSRect, of controlView: NSView,
                                 untilMouseUp: Bool) -> Bool {
            defer { bubble?.isHidden = true }
            return super.trackMouse(with: event, in: cellFrame, of: controlView, untilMouseUp: untilMouseUp)
        }
    }
}
