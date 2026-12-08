import SwiftUI

/// The popover's single fan control: Automatic, Smart or Manual, with the fans listed below.
/// Shown only once the helper can carry out commands; `HelperStatusCard` stands in otherwise.
struct CoolingCard: View {
    @ObservedObject var monitor: FanMonitor
    @ObservedObject var settings: AppSettings

    @Environment(\.theme) private var theme

    private var mode: CoolingMode { settings.coolingMode }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if monitor.batterySaverActive {
                    batterySaverBanner
                }

                CoolingModePicker(selection: Binding(
                    get: { mode },
                    set: { newMode in
                        withAnimation(.easeInOut(duration: 0.2)) {
                            monitor.setCoolingMode(newMode)
                        }
                    }
                ))

                Text(mode.description)
                    .font(.system(size: 11))
                    .foregroundColor(theme.textSecondary)
                    .lineSpacing(1)
                    .fixedSize(horizontal: false, vertical: true)

                if let notice = monitor.fanControlNotice {
                    FanControlNoticeView(notice: notice)
                }

                if mode == .smart {
                    IntensityGrid(selection: Binding(
                        get: { settings.performanceLevel },
                        set: { monitor.setPerformanceLevel($0) }
                    ))
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(12)

            fanList
        }
        .cardBackground(theme)
        .animation(.easeInOut(duration: 0.2), value: mode)
        .animation(.easeInOut(duration: 0.2), value: monitor.batterySaverActive)
    }

    private var batterySaverBanner: some View {
        HStack(spacing: 8) {
            IconTile(symbol: "battery.25", color: .yellow, size: 20)
            Text("Battery saver is on, so macOS runs the fans.")
                .font(.system(size: 11))
                .foregroundColor(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Override") { settings.forcePerformanceOnBattery = true }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.accentColor)
        }
        .padding(8)
        .background(theme.segmentedBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var fanList: some View {
        if monitor.fans.isEmpty {
            CardDivider()
            FanListPlaceholder(monitor: monitor)
        } else {
            ForEach(monitor.fans) { fan in
                CardDivider()
                FanRowView(fan: fan, monitor: monitor, mode: mode)
            }
        }
    }
}

/// Status line for fan control that has not taken effect yet.
private struct FanControlNoticeView: View {
    let notice: FanControlNotice
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            switch notice {
            case .handingOver:
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 14)
                Text("Taking over the fans from macOS. This can take a few seconds after ChillMac starts.")
                    .foregroundColor(theme.textTertiary)
            case .refused(let reason):
                Image(systemName: "exclamationmark.triangle.fill")
                Text("macOS kept control of the fans. \(reason ?? "The helper did not say why.")")
            }
        }
        .font(.system(size: 12))
        .foregroundColor(theme.red)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// "Reading fans…" before the first poll, "No fans detected" after it.
struct FanListPlaceholder: View {
    @ObservedObject var monitor: FanMonitor
    @Environment(\.theme) private var theme

    var body: some View {
        Group {
            // Until the first poll publishes, an empty array only means "not read yet":
            // claiming "No fans detected" there would be wrong on every Mac.
            if !monitor.hasCompletedFirstPoll && monitor.smcError == nil {
                PanelLoadingView(message: "Reading fans…", minHeight: 24)
            } else {
                HStack {
                    Image(systemName: "fan.slash")
                        .font(.system(size: 16))
                    Text("No fans detected")
                        .font(.system(size: 13))
                }
                .foregroundColor(theme.textQuaternary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(14)
    }
}

// MARK: - Mode picker

/// Three-segment control drawn like a native macOS segmented control. Drawn by hand
/// rather than as a segmented `Picker` so the segments fill the card's width and the
/// hover state matches the rest of the popover.
struct CoolingModePicker: View {
    @Binding var selection: CoolingMode
    @State private var hovered: CoolingMode?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(CoolingMode.allCases, id: \.self) { mode in
                let isSelected = selection == mode
                let isHovered = hovered == mode && !isSelected
                Button(action: { selection = mode }) {
                    Text(mode.label)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                        .foregroundColor(theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? selectedFill : isHovered ? hoverFill : Color.clear)
                                .shadow(color: isSelected ? .black.opacity(theme.isLight ? 0.15 : 0.3) : .clear, radius: 1, y: 1)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hovered = mode } else if hovered == mode { hovered = nil }
                }
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .animation(.easeInOut(duration: 0.12), value: hovered)
        .padding(2)
        .background(theme.segmentedBg, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var selectedFill: Color {
        theme.isLight ? .white : Color.white.opacity(0.2)
    }

    /// Halfway to selected, so a hovered segment reads as clickable without looking chosen.
    private var hoverFill: Color {
        theme.isLight ? Color.white.opacity(0.5) : Color.white.opacity(0.08)
    }
}

// MARK: - Intensity

/// Smart cooling's four levels as chips, with the selected level's description underneath.
struct IntensityGrid: View {
    @Binding var selection: PerformanceLevel
    @State private var hovered: PerformanceLevel?
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ForEach(PerformanceLevel.allCases, id: \.self) { level in
                    chip(level)
                }
            }

            Text(selection.description)
                .font(.system(size: 11))
                .foregroundColor(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func chip(_ level: PerformanceLevel) -> some View {
        let isSelected = selection == level
        let isHovered = hovered == level && !isSelected
        return Button(action: { withAnimation(.easeInOut(duration: 0.15)) { selection = level } }) {
            VStack(spacing: 3) {
                Image(systemName: level.symbol)
                    .font(.system(size: 15, weight: .medium))
                    .frame(height: 18)
                Text(level.label)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(isSelected ? .white : theme.textPrimary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(isHovered ? theme.cardBgHover : theme.segmentedBg))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = level } else if hovered == level { hovered = nil }
        }
        .animation(.easeInOut(duration: 0.12), value: hovered)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
