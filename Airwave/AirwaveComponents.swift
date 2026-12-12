import SwiftUI

extension View {
    func airwaveCard(_ color: Color = AirwavePalette.raised) -> some View {
        background(color, in: RoundedRectangle(cornerRadius: AirwaveLayout.cardCornerRadius))
    }

    func airwaveActionButton() -> some View {
        buttonStyle(.borderedProminent).controlSize(.small)
            .fixedSize().frame(width: 180, alignment: .trailing)
    }
}

struct AirwavePreferences: View {
    var onboarding = false
    @ObservedObject private var login = LaunchAtLoginManager.shared
    @ObservedObject private var menu = MenuBarVisibilityManager.shared

    var body: some View {
        VStack(spacing: 0) {
            AirwaveSettingsRow(icon: "play.circle.fill", title: "Launch at Login",
                               subtitle: onboarding ? "Start Airwave automatically when you log in" : "Open Airwave automatically when you log in") {
                Toggle("", isOn: $login.isEnabled).labelsHidden().toggleStyle(.switch)
            }
            Divider().padding(.leading, onboarding ? 42 : 30)
            AirwaveSettingsRow(icon: "menubar.rectangle", title: "Show in Menu Bar",
                               subtitle: "Keep Airwave available from the macOS menu bar.") {
                Toggle("", isOn: menu.visibilityBinding).labelsHidden().toggleStyle(.switch)
            }
        }
    }
}

struct AirwavePageLayout<Page: Hashable, Content: View>: View {
    let mode: AirwavePageLayoutMode
    let page: Page
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: AirwaveLayout.pageHeaderContentMinimumSpacing, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(page)
                .transition(reduceMotion ? .opacity : .airwaveBlurScaleReveal)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(mode.contentPadding)
        .frame(maxWidth: mode.maxContentWidth, maxHeight: .infinity, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .top)
    }
}

private struct AirwaveBlurScaleTransitionModifier: ViewModifier {
    let isIdentity: Bool

    func body(content: Content) -> some View {
        content
            .scaleEffect(isIdentity ? 1 : 0.97)
            .blur(radius: isIdentity ? 0 : 8)
            .opacity(isIdentity ? 1 : 0)
    }
}

extension AnyTransition {
    static var airwaveBlurScaleReveal: AnyTransition {
        .modifier(
            active: AirwaveBlurScaleTransitionModifier(isIdentity: false),
            identity: AirwaveBlurScaleTransitionModifier(isIdentity: true)
        )
    }
}

struct AirwaveEqualHeightColumnsLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let columnWidth = proposal.width.map { max(0, ($0 - spacing * CGFloat(max(0, subviews.count - 1))) / CGFloat(max(1, subviews.count))) }
        let sizes = subviews.map { subview in
            subview.sizeThatFits(ProposedViewSize(width: columnWidth, height: nil))
        }
        let intrinsicWidth = sizes.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, sizes.count - 1))
        let intrinsicHeight = sizes.map(\.height).max() ?? 0

        return CGSize(
            width: proposal.width ?? intrinsicWidth,
            height: proposal.height ?? intrinsicHeight
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }

        let columnWidth = max(0, (bounds.width - spacing * CGFloat(subviews.count - 1)) / CGFloat(subviews.count))
        var x = bounds.minX
        for subview in subviews {
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: columnWidth, height: bounds.height)
            )
            x += columnWidth + spacing
        }
    }
}

/// Airwave mark plus wordmark. One definition for the menu header and top bar.
struct AirwaveBrandHeader: View {
    var markSize: CGFloat = 24
    var titleFont: Font = .headline

    var body: some View {
        HStack(spacing: markSize > 16 ? 12 : 8) {
            Image("AirwaveMark")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.primary)
                .frame(width: markSize, height: markSize)
                .accessibilityLabel("Airwave")
            Text("Airwave").font(titleFont)
        }
    }
}

struct AirwaveTopBar<Center: View, Trailing: View>: View {
    @ViewBuilder let center: () -> Center
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        ZStack {
            HStack(spacing: 12) {
                AirwaveBrandHeader()
                Spacer(minLength: 12)
                trailing()
            }

            center()
        }
        .frame(height: 32)
        .padding(.horizontal, 24)
        .padding(.top, 14)
        .padding(.bottom, 24)
    }
}

struct AirwaveEmptyLibraryState: View {
    let systemImage: String
    let title: String
    let description: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
            Text(description)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(AirwaveLayout.cardPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title). \(description)")
    }
}

struct AirwaveScrollEdgeFades: View {
    var bottomHeight: CGFloat = 110

    var body: some View {
        VStack(spacing: 0) {
            LinearGradient(
                stops: [
                    .init(color: AirwavePalette.canvas, location: 0),
                    .init(color: AirwavePalette.canvas, location: 0.3),
                    .init(color: AirwavePalette.canvas.opacity(0.55), location: 0.58),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 112)

            Spacer(minLength: 0)

            LinearGradient(
                colors: [.clear, AirwavePalette.canvas.opacity(0.94), AirwavePalette.canvas],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: bottomHeight)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

struct AirwaveIconButton: View {
    let systemImage: String
    let accessibilityLabel: String
    var help: String?
    var isProminent = false
    var isEnabled = true
    var size: CGFloat = 34
    var tint: Color?
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isProminent ? AirwavePalette.canvas : tint ?? (isHovering ? Color.primary : Color.secondary))
                .frame(width: size, height: size)
                .background { Circle().fill(buttonBackground) }
                .contentShape(Circle())
        }
        .buttonStyle(AirwavePressedButtonStyle())
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.35)
        .help(help ?? accessibilityLabel)
        .accessibilityLabel(accessibilityLabel)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { isHovering = hovering }
        }
    }

    private var buttonBackground: Color {
        if isProminent {
            return Color.primary.opacity(isHovering ? 0.78 : 0.92)
        }
        return isHovering ? AirwavePalette.hover : .clear
    }
}

struct AirwaveSectionHeader: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.title3.weight(.semibold))
            Text(subtitle).font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct AirwaveNavigationCard: View {
    let systemImage: String
    let title: String
    let subtitle: String
    var showsWarning = false
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(AirwaveLayout.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            showsWarning
                ? Color.orange.opacity(isHovering ? 0.18 : 0.10)
                : (isHovering ? AirwavePalette.hover : AirwavePalette.raised),
            in: RoundedRectangle(cornerRadius: AirwaveLayout.cardCornerRadius)
        )
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) { isHovering = hovering }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(subtitle)")
        .accessibilityHint("Open \(title) settings")
    }
}

/// One settings/onboarding row: icon, title, subtitle, and whatever control the
/// caller puts on the trailing edge (toggle, button, progress, value label).
struct AirwaveSettingsRow<Trailing: View>: View {
    let icon: String
    let title: String
    var subtitle: String?
    var iconColor: Color = .secondary
    var subtitleLineLimit: Int = 1
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: subtitle == nil ? .top : .center, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: subtitle == nil ? 12 : 13))
                .foregroundStyle(iconColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12))
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(subtitleLineLimit)
                }
            }
            Spacer()
            trailing()
        }
        .padding(.horizontal, AirwaveLayout.rowHorizontalPadding)
        .padding(.vertical, AirwaveLayout.rowVerticalPadding)
    }
}
