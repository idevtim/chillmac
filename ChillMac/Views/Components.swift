import SwiftUI

// Small building blocks shared by the popover, Settings, detail panels and onboarding.

/// Thin rounded bar: track plus accent fill.
struct ProgressBar: View {
    let fraction: Double
    let color: Color
    var height: CGFloat = 5

    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(theme.track)
                Capsule()
                    .fill(color)
                    .frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: height)
        .animation(.easeInOut(duration: 0.4), value: fraction)
    }
}

/// 1px hairline between rows inside a card.
struct CardDivider: View {
    var leadingInset: CGFloat = 0
    @Environment(\.theme) private var theme

    var body: some View {
        theme.rowDivider
            .frame(height: 1)
            .padding(.leading, leadingInset)
    }
}

/// White SF Symbol on a coloured rounded square, the way System Settings marks its rows.
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 20

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: symbol)
                    .font(.system(size: size * 0.55, weight: .medium))
                    .foregroundColor(.white)
            )
            .accessibilityHidden(true)
    }
}

/// Title, optional caption and a trailing control, padded as a card row. An optional
/// `IconTile` leads the row, as in System Settings.
struct SettingsRow<Trailing: View>: View {
    let title: String
    var caption: Text? = nil
    var icon: String? = nil
    var iconColor: Color = .gray
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            if let icon {
                IconTile(symbol: icon, color: iconColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textPrimary)
                if let caption {
                    caption
                        .font(.system(size: 11))
                        .foregroundColor(theme.textQuaternary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

/// `SettingsRow` with a small switch.
struct SwitchRow: View {
    let title: String
    var caption: Text? = nil
    var icon: String? = nil
    var iconColor: Color = .gray
    @Binding var isOn: Bool
    var tint: Color

    var body: some View {
        SettingsRow(title: title, caption: caption, icon: icon, iconColor: iconColor) {
            Toggle(isOn: $isOn) { EmptyView() }
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(tint)
                .labelsHidden()
        }
    }
}

/// Filled teal button used for the main action of a card or onboarding step.
struct PrimaryButtonStyle: ButtonStyle {
    var color: Color
    var horizontalPadding: CGFloat = 12
    var cornerRadius: CGFloat = 6

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 5)
            .background(color.opacity(configuration.isPressed ? 0.8 : 1))
            .cornerRadius(cornerRadius)
            .contentShape(Rectangle())
    }
}

/// Icon-only button that lights up under the pointer: the icon brightens and a soft circle
/// appears behind it. The label should not set its own foreground colour.
struct HoverIconButtonStyle: ButtonStyle {
    var diameter: CGFloat = 30
    /// Circle shown at rest, for buttons that already sit on one (the panel close button).
    var restingFill: Color? = nil
    /// Overrides the default `textTertiary` → `textPrimary` colours.
    var tint: Color? = nil
    var hoverTint: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        HoverIconLabel(configuration: configuration, style: self)
    }

    private struct HoverIconLabel: View {
        let configuration: Configuration
        let style: HoverIconButtonStyle
        @State private var isHovered = false
        @Environment(\.theme) private var theme

        var body: some View {
            configuration.label
                .foregroundColor(isHovered ? style.hoverTint ?? theme.textPrimary : style.tint ?? theme.textTertiary)
                .frame(width: style.diameter, height: style.diameter)
                .background(Circle().fill(fill))
                .scaleEffect(configuration.isPressed ? 0.92 : 1)
                .contentShape(Circle())
                .onHover { isHovered = $0 }
                .animation(.easeInOut(duration: 0.12), value: isHovered)
                .animation(.easeInOut(duration: 0.08), value: configuration.isPressed)
        }

        private var fill: Color {
            if configuration.isPressed { return theme.cardBgHover }
            if isHovered { return style.restingFill == nil ? theme.cardBgClickable : theme.cardBgHover }
            return style.restingFill ?? .clear
        }
    }
}

/// Inline text action such as "Manage" or "Export". On hover a rounded highlight appears
/// behind the text. The highlight extends past the text without moving it, so swapping this
/// in for `.plain` leaves the layout as it was.
struct LinkButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LinkLabel(configuration: configuration)
    }

    private struct LinkLabel: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.theme) private var theme

        var body: some View {
            configuration.label
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isHovered && isEnabled ? theme.cardBgClickable : Color.clear)
                )
                .contentShape(Rectangle())
                .padding(.horizontal, -7)
                .padding(.vertical, -3)
                .onHover { isHovered = $0 }
                .animation(.easeInOut(duration: 0.12), value: isHovered)
        }
    }
}

/// Full-width tappable row inside a card. Highlights on hover like the popover's vitals rows.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowLabel(configuration: configuration)
    }

    private struct RowLabel: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.theme) private var theme

        var body: some View {
            configuration.label
                .opacity(isEnabled ? 1 : 0.4)
                .background(highlighted ? theme.cardBgHover : Color.clear)
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
                .animation(.easeInOut(duration: 0.12), value: isHovered)
        }

        private var highlighted: Bool {
            isEnabled && (isHovered || configuration.isPressed)
        }
    }
}

// MARK: - Detail panels

/// Chrome every detail panel shares: system material, an icon tile with title and subtitle,
/// scrolling content and a resize handle. The close button is overlaid by
/// `DetailPanelController`.
struct DetailPanelScaffold<Content: View>: View {
    static var width: CGFloat { 360 }

    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var iconColor: Color = .blue
    @ViewBuilder let content: () -> Content

    @Environment(\.theme) private var theme
    @State private var panelHeight: CGFloat = CGFloat(AppSettings.shared.detailPanelHeight)

    var body: some View {
        ZStack {
            theme.background

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    if let icon {
                        IconTile(symbol: icon, color: iconColor, size: 28)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 11))
                                .foregroundColor(theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 48)
                .padding(.top, 16)
                .padding(.bottom, 12)

                ScrollView(.vertical, showsIndicators: AppSettings.shared.showScrollIndicators) {
                    VStack(alignment: .leading, spacing: 10) {
                        content()
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }

                PanelResizeHandle(panelHeight: $panelHeight) {
                    AppSettings.shared.detailPanelHeight = Double(panelHeight)
                }
            }
        }
        .frame(width: Self.width, height: panelHeight)
    }
}

/// Plain-language status line, then a hero number with its context.
struct PanelHero: View {
    let status: String
    let statusColor: Color
    let value: String
    let context: String
    var trailing: String? = nil

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(status)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(statusColor)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(value)
                    .font(.system(size: 28, weight: .medium).monospacedDigit())
                    .foregroundColor(theme.textPrimary)
                Text(context)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textSecondary)
                Spacer(minLength: 0)
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 11))
                        .foregroundColor(theme.textSecondary)
                }
            }
        }
        .padding(.horizontal, 6)
    }
}

/// Icon, title with optional caption, and a coloured value. One row of a panel card.
struct PanelValueRow<Accessory: View>: View {
    let icon: String
    let iconColor: Color
    let title: String
    var caption: String? = nil
    let value: String
    var valueColor: Color? = nil
    @ViewBuilder var accessory: () -> Accessory

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                IconTile(symbol: icon, color: iconColor, size: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 13))
                        .foregroundColor(theme.textPrimary)
                    if let caption {
                        Text(caption)
                            .font(.system(size: 11))
                            .foregroundColor(theme.textSecondary)
                    }
                }
                Spacer(minLength: 8)
                Text(value)
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundColor(valueColor ?? theme.textSecondary)
            }
            accessory()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }
}

extension PanelValueRow where Accessory == EmptyView {
    init(icon: String, iconColor: Color, title: String, caption: String? = nil, value: String, valueColor: Color? = nil) {
        self.init(icon: icon, iconColor: iconColor, title: title, caption: caption, value: value, valueColor: valueColor) { EmptyView() }
    }
}

/// One row of a "Using the most" list. The bar is relative to the top consumer.
struct TopConsumerRow: View {
    let icon: NSImage?
    let name: String
    let fraction: Double
    let value: String
    let color: Color

    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .cornerRadius(5)
                } else {
                    Image(systemName: "app.fill")
                        .font(.system(size: 18))
                        .foregroundColor(color.opacity(0.5))
                }
            }
            .frame(width: 20, height: 20)

            Text(name)
                .font(.system(size: 13))
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 110, alignment: .leading)

            ProgressBar(fraction: fraction, color: color, height: 4)

            Text(value)
                .font(.system(size: 12).monospacedDigit())
                .foregroundColor(theme.textSecondary)
                .frame(width: 64, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

/// Rounded card background used throughout.
extension View {
    func cardBackground(_ theme: AppTheme, radius: CGFloat = 10) -> some View {
        background(theme.cardBg)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// A row in the popover's bottom menu ("Settings…", "Quit ChillMac"): highlights in the
/// accent colour under the pointer, like an `NSMenu` item.
struct MenuItemButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuItemLabel(configuration: configuration)
    }

    private struct MenuItemLabel: View {
        let configuration: Configuration
        @State private var isHovered = false
        @Environment(\.theme) private var theme

        var body: some View {
            configuration.label
                .font(.system(size: 13))
                .foregroundColor(isHovered ? .white : theme.textPrimary)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? Color.accentColor : Color.clear)
                )
                .contentShape(Rectangle())
                .onHover { isHovered = $0 }
        }
    }
}
