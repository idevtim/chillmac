import Combine
import SwiftUI

struct PopoverView: View {
    /// Close to Control Center's width. `StatusBarController` sizes the popover from it.
    static let width: CGFloat = 360

    @ObservedObject var monitor: FanMonitor
    @ObservedObject var settings: AppSettings
    @ObservedObject var systemInfo: SystemInfo
    @ObservedObject var batteryInfo: BatteryInfo
    @ObservedObject var cpuInfo: CpuInfo
    @ObservedObject var memoryInfo: MemoryInfo
    @ObservedObject var fpsMonitor: DisplayFPSMonitor
    @ObservedObject var updateController: UpdateController
    let helper: HelperConnection
    var onMemoryTap: (() -> Void)?
    var onDiskTap: (() -> Void)?
    var onBatteryTap: (() -> Void)?
    var onCpuTap: (() -> Void)?
    var onTemperatureTap: (() -> Void)?
    var onInstallUpdate: (() -> Void)?
    var onShowWelcome: (() -> Void)?

    @State private var appeared = false
    @State private var showingSettings = false
    @State private var liveHeight: CGFloat = 0
    /// Natural height of the main page: header, scrolling content and footer together.
    @State private var fittedHeight: CGFloat = 0
    @State private var dragStartHeight: CGFloat = 0
    @State private var activePanelID: String?
    @State private var badgeHovered = false
    @Environment(\.colorScheme) private var colorScheme

    private var theme: AppTheme {
        AppTheme.forScheme(settings.preferredColorScheme ?? colorScheme)
    }

    var body: some View {
        ZStack {
            theme.background

            if showingSettings {
                SettingsView(
                    settings: settings,
                    updateController: updateController,
                    systemInfo: systemInfo,
                    fanMonitor: monitor,
                    cpuInfo: cpuInfo,
                    memoryInfo: memoryInfo,
                    batteryInfo: batteryInfo,
                    onShowWelcome: onShowWelcome
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showingSettings = false
                    }
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                mainContent
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: Self.width, height: targetHeight)
        .onPreferenceChange(PopoverContentHeightKey.self) { fittedHeight = $0 }
        .onChange(of: targetHeight) { height in
            guard liveHeight == 0 else { return }  // the drag posts its own sizes
            settings.fittedPopoverHeight = showingSettings ? nil : height
            NotificationCenter.default.post(name: .popoverHeightChanged, object: nil, userInfo: ["height": height])
        }
        .environment(\.theme, theme)
        .preferredColorScheme(settings.preferredColorScheme)
        // Every content section is gated on `appeared`, so whatever sets it has to be
        // something that cannot be missed. `.popoverDidShow` alone could be: the controller
        // posts it synchronously right after `popover.show(...)`, and if SwiftUI has not
        // mounted this view yet there is no subscriber to receive it, leaving the whole
        // popover at opacity 0 over the gradient forever. `.onAppear` fires on mount by
        // definition, so it cannot lose that race.
        .onAppear { revealContent() }
        .onReceive(NotificationCenter.default.publisher(for: .popoverDidShow)) { _ in
            showingSettings = false
            revealContent()
        }
        .onReceive(NotificationCenter.default.publisher(for: .popoverDidClose)) { _ in
            appeared = false
            activePanelID = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: .detailPanelChanged)) { notification in
            activePanelID = notification.userInfo?["panelID"] as? String
        }
    }

    /// Runs the staggered fade-in. Safe to call more than once per open: both triggers fire
    /// when the notification arrives in time, and re-entering during the 50ms window just
    /// restarts a window that has not visibly begun.
    private func revealContent() {
        guard !appeared else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            appeared = true
        }
    }

    /// The main page shrinks to fit its content, so a short page does not end in a block of
    /// empty gradient. The height set with the drag handle is the ceiling: past it the page
    /// scrolls. Settings and the SMC error state always use the full height.
    private var targetHeight: CGFloat {
        if liveHeight > 0 { return liveHeight }
        let stored = CGFloat(settings.popoverHeight)
        guard !showingSettings, monitor.smcError == nil, fittedHeight > 0 else { return stored }
        return min(stored, max(AppSettings.popoverMinHeight, fittedHeight.rounded(.up)))
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            headerSection
                .measuredHeight()

            if let error = monitor.smcError {
                errorSection(error)
            } else {
                ScrollView(.vertical, showsIndicators: settings.showScrollIndicators) {
                    VStack(alignment: .leading, spacing: 10) {
                        if updateController.updateAvailable, let version = updateController.latestVersion {
                            UpdateBannerView(version: version) { onInstallUpdate?() }
                                .opacity(appeared ? 1 : 0)
                                .animation(.easeOut(duration: 0.3), value: appeared)
                        }

                        vitalsCard
                            .opacity(appeared ? 1 : 0)
                            .offset(y: appeared ? 0 : 12)
                            .animation(.easeOut(duration: 0.3).delay(0.05), value: appeared)

                        coolingSection
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                    .measuredHeight()
                }
            }

            footerSection
                .measuredHeight()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(machineLine)
                    .font(.system(size: 11))
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)

                Text(statusTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(theme.textPrimary)

                Text(statusSubtitle)
                    .font(.system(size: 12))
                    .foregroundColor(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            temperatureBadge
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .opacity(appeared ? 1 : 0)
        .offset(y: appeared ? 0 : 8)
        .animation(.easeOut(duration: 0.3), value: appeared)
    }

    /// "MacBook Pro · Apple M3 Max". Stands in for the old Processor card.
    private var machineLine: String {
        var parts = [systemInfo.machineModel, systemInfo.chipName].filter { $0 != "..." && !$0.isEmpty }
        if settings.showFPS { parts.append("\(fpsMonitor.fps) FPS") }
        return parts.joined(separator: " · ")
    }

    private var peakTemperature: Double? {
        monitor.sensors.map(\.temperature).max()
    }

    /// Shared with the menu bar via `ThermalStatus`, so "warm" means the same in both places.
    private var thermalStatus: ThermalStatus {
        ThermalStatus.forTemperature(peakTemperature ?? 0)
    }

    private var statusTitle: String {
        switch thermalStatus {
        case .good: return "Running cool"
        case .warm: return "Getting warm"
        case .hot: return "Running hot"
        }
    }

    /// True when every fan is stopped or close to its minimum. Above that a MacBook Pro is
    /// audible even while temperatures are fine, e.g. Smart on Cool or Max holds a high floor,
    /// so "quiet" has to come from the fans themselves rather than from the temperature.
    private var fansAreQuiet: Bool {
        monitor.fans.allSatisfy { $0.currentRPM <= $0.minRPM * 1.15 }
    }

    private var statusSubtitle: String {
        guard monitor.helperReady else { return "macOS is handling the fans." }
        let level = settings.performanceLevel
        switch (thermalStatus, settings.coolingMode) {
        case (.good, _) where fansAreQuiet:
            return "Nothing to do — fans are quiet."
        case (.good, .smart):
            return "Smart cooling is keeping it that way."
        case (.good, .manual):
            return "Fans are holding the speed you set."
        case (.good, .auto):
            return "macOS has the fans spinning."
        case (.warm, .smart):
            return "Smart cooling is on it."
        case (.warm, .manual):
            return "Fans are holding the speed you set."
        case (.warm, .auto):
            return "Smart cooling can bring it down."
        case (.hot, .smart) where level == .high || level == .max:
            return "Fans are working hard to cool it down."
        case (.hot, _):
            return "Try Smart cooling on Cool or Max."
        }
    }

    private var temperatureBadge: some View {
        let color = theme.tempColor(peakTemperature ?? 0)
        return Button(action: { onTemperatureTap?() }) {
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 3) {
                    // The thermometer's level follows the status, so it reads at a glance.
                    Image(systemName: thermometerSymbol)
                        .font(.system(size: 18))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundColor(color)
                    // Sized to the widest reading in the current unit, so the badge and the
                    // header beside it hold still as the value ticks up and down.
                    ZStack(alignment: .trailing) {
                        Text(settings.useFahrenheit ? "188.8°" : "88.8°").hidden()
                        Text(peakTemperature.map(settings.formatBadgeTemperature) ?? "--")
                    }
                    .font(.system(size: 22, weight: .medium).monospacedDigit())
                    .foregroundColor(theme.textPrimary)
                }

                HStack(spacing: 2) {
                    Text("Hottest sensor")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 11))
                .foregroundColor(theme.textSecondary)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(activePanelID == "temperature" || badgeHovered ? theme.cardBgHover : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { badgeHovered = $0 }
        .animation(.easeInOut(duration: 0.15), value: badgeHovered)
    }

    private var thermometerSymbol: String {
        switch thermalStatus {
        case .good: return "thermometer.low"
        case .warm: return "thermometer.medium"
        case .hot: return "thermometer.high"
        }
    }

    // MARK: - Vitals

    private var vitalsCard: some View {
        let usedMemory = memoryInfo.activeMemory + memoryInfo.wiredMemory + memoryInfo.compressedMemory
        let totalMemory = memoryInfo.totalMemory
        let diskTotal = systemInfo.diskTotalBytes
        let diskUsed = diskTotal - systemInfo.diskAvailableBytes

        let rows: [VitalRow.Model] = [
            .init(id: "cpu", icon: "cpu", label: "CPU", color: Color(red: 0.188, green: 0.69, blue: 0.78),
                  fraction: cpuInfo.totalUsage / 100,
                  value: "\(Int(cpuInfo.totalUsage.rounded()))% busy", onTap: onCpuTap),
            .init(id: "memory", icon: "memorychip", label: "Memory", color: Color(red: 0.204, green: 0.78, blue: 0.349),
                  fraction: totalMemory > 0 ? Double(usedMemory) / Double(totalMemory) : 0,
                  value: "\(Self.wholeGB(usedMemory)) of \(Self.wholeGB(totalMemory)) GB", onTap: onMemoryTap),
            .init(id: "battery", icon: batterySymbol, label: "Battery", color: Color(red: 1.0, green: 0.624, blue: 0.039),
                  fraction: Double(batteryInfo.currentCharge) / 100,
                  value: "\(batteryInfo.currentCharge)% · \(batteryState)", onTap: onBatteryTap),
            .init(id: "disk", icon: "internaldrive", label: "Disk", color: Color(red: 0.039, green: 0.518, blue: 1.0),
                  fraction: diskTotal > 0 ? Double(diskUsed) / Double(diskTotal) : 0,
                  value: diskTotal > 0 ? "\(SystemInfo.formatDiskBytes(systemInfo.diskAvailableBytes)) free" : "…",
                  onTap: onDiskTap),
        ]

        return VStack(spacing: 0) {
            ForEach(rows) { row in
                VitalRow(model: row, isActive: activePanelID == row.id)
            }
        }
        .padding(4)
        .cardBackground(theme)
    }

    /// Level-specific battery symbol, as the HIG asks for values that change.
    private var batterySymbol: String {
        if batteryInfo.isCharging { return "battery.100.bolt" }
        switch batteryInfo.currentCharge {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }

    private var batteryState: String {
        if batteryInfo.isCharging { return "charging" }
        if batteryInfo.isPluggedIn { return batteryInfo.currentCharge >= 100 ? "charged" : "plugged in" }
        return "on battery"
    }

    private static func wholeGB(_ bytes: UInt64) -> Int {
        Int((Double(bytes) / 1_073_741_824).rounded())
    }

    // MARK: - Cooling

    private var coolingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            CardSectionHeader(title: "Cooling")
                .opacity(appeared ? 1 : 0)
                .animation(.easeOut(duration: 0.3).delay(0.1), value: appeared)

            Group {
                if monitor.helperReady {
                    CoolingCard(monitor: monitor, settings: settings)
                } else {
                    VStack(spacing: 12) {
                        HelperStatusCard(
                            state: monitor.helperState,
                            isBusy: monitor.helperBusy,
                            errorMessage: monitor.helperProblem,
                            offerLegacyRemoval: monitor.shouldOfferLegacyRemoval,
                            onRemoveLegacy: { monitor.removeLegacyHelperAndInstall() },
                            onInstall: { monitor.installHelper() },
                            onOpenLoginItems: { HelperInstaller.openLoginItemsSettings() },
                            isCollapsed: $settings.helperInviteCollapsed
                        )
                        readOnlyFans
                    }
                }
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared ? 0 : 12)
            .animation(.easeOut(duration: 0.3).delay(0.15), value: appeared)
        }
    }

    /// Fans while macOS owns them: name, "macOS", RPM. Nothing to adjust.
    private var readOnlyFans: some View {
        VStack(spacing: 0) {
            if monitor.fans.isEmpty {
                FanListPlaceholder(monitor: monitor)
            }
            ForEach(Array(monitor.fans.enumerated()), id: \.element.id) { index, fan in
                if index > 0 { CardDivider() }
                FanRowView(fan: fan, monitor: monitor, mode: nil)
            }
        }
        .cardBackground(theme)
    }

    // MARK: - Error

    private func errorSection(_ error: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundColor(.orange)
            Text("SMC Error")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(theme.textPrimary)
            Text(error)
                .font(.system(size: 14))
                .foregroundColor(theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Footer

    /// Settings and Quit as menu items, the way a menu bar extra's menu ends. The resize
    /// handle sits above them.
    private var footerSection: some View {
        VStack(spacing: 0) {
            resizeHandle

            theme.rowDivider
                .frame(height: 1)
                .padding(.horizontal, 10)

            VStack(spacing: 0) {
                Button(action: {
                    NotificationCenter.default.post(name: .detailPanelHeightReset, object: nil)
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showingSettings = true
                    }
                }) {
                    HStack(spacing: 6) {
                        Text("Settings…")
                        if updateController.updateAvailable {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 6, height: 6)
                                .accessibilityLabel("Update available")
                        }
                        Spacer()
                        Text("⌘,").opacity(0.6)
                    }
                }
                .buttonStyle(MenuItemButtonStyle())
                .keyboardShortcut(",", modifiers: .command)

                Button(action: { NSApp.terminate(nil) }) {
                    HStack {
                        Text("Quit ChillMac")
                        Spacer()
                        Text("⌘Q").opacity(0.6)
                    }
                }
                .buttonStyle(MenuItemButtonStyle())
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 5)
        }
        .opacity(appeared ? 1 : 0)
        .animation(.easeOut(duration: 0.3).delay(0.15), value: appeared)
    }

    private var resizeHandle: some View {
        Capsule()
            .fill(theme.textQuaternary.opacity(0.4))
            .frame(width: 32, height: 4)
            .padding(.top, 2)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        if liveHeight == 0 {
                            liveHeight = targetHeight
                            dragStartHeight = liveHeight
                        }
                        let delta = value.location.y - value.startLocation.y
                        let newHeight = min(max(dragStartHeight + delta, AppSettings.popoverMinHeight), AppSettings.popoverMaxHeight)
                        liveHeight = newHeight
                        NotificationCenter.default.post(name: .popoverHeightChanged, object: nil, userInfo: ["height": newHeight])
                    }
                    .onEnded { _ in
                        settings.popoverHeight = Double(liveHeight)
                        liveHeight = 0
                        dragStartHeight = 0
                    }
            )
            .onHover { hovering in
                if hovering { NSCursor.resizeUpDown.push() }
                else { NSCursor.pop() }
            }
    }
}

// MARK: - Supporting Views

/// Sums the heights of every view marked `measuredHeight()`.
private struct PopoverContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value += nextValue()
    }
}

private extension View {
    func measuredHeight() -> some View {
        background(GeometryReader { geo in
            Color.clear.preference(key: PopoverContentHeightKey.self, value: geo.size.height)
        })
    }
}

struct CardSectionHeader: View {
    let title: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(theme.textSecondary)
            .padding(.leading, 10)
            .padding(.top, 4)
    }
}

/// One line of the vitals card: icon, label, bar, value, chevron. Opens a detail panel.
struct VitalRow: View {
    struct Model: Identifiable {
        let id: String
        let icon: String
        let label: String
        let color: Color
        let fraction: Double
        let value: String
        let onTap: (() -> Void)?
    }

    let model: Model
    var isActive = false

    @State private var isHovered = false
    @Environment(\.theme) private var theme

    var body: some View {
        Button(action: { model.onTap?() }) {
            HStack(spacing: 10) {
                IconTile(symbol: model.icon, color: model.color, size: 22)

                Text(model.label)
                    .font(.system(size: 13))
                    .foregroundColor(theme.textPrimary)
                    .frame(width: 60, alignment: .leading)

                ProgressBar(fraction: model.fraction, color: model.color, height: 4)

                Text(model.value)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundColor(theme.textSecondary)
                    .lineLimit(1)
                    .frame(width: 100, alignment: .trailing)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(isHovered || isActive ? theme.textSecondary : theme.textQuaternary)
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive || isHovered ? theme.cardBgHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeInOut(duration: 0.15), value: isHovered)
        .animation(.easeInOut(duration: 0.2), value: isActive)
    }
}

struct SectionHeader: View {
    let title: String

    var body: some View {
        CardSectionHeader(title: title)
    }
}
