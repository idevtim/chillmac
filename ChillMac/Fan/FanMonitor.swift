import Cocoa
import Combine
import IOKit.ps

final class FanMonitor: ObservableObject {
    @Published var fans: [FanInfo] = []
    @Published var sensors: [TemperatureSensor] = []
    @Published var smcError: String?

    /// What the privileged helper can currently do for us. Drives both the fan-control UI
    /// and whether performance mode is allowed to engage.
    @Published private(set) var helperState: HelperInstaller.HelperState = .checking

    /// True only when the helper has actually answered over XPC. This used to be a stored
    /// flag set to `true` at launch regardless of whether the daemon existed, so the popover
    /// offered Performance Mode and manual sliders on machines where every fan command was
    /// silently failing. Deriving it from `helperState` makes that impossible.
    var helperReady: Bool { helperState.canControlFans }
    /// False until the first poll has published results. Lets the UI tell "still reading the
    /// SMC" apart from "this Mac genuinely has no fans" — a fanless MacBook Air must end up
    /// with the empty-state message, not a spinner that never stops.
    @Published var hasCompletedFirstPoll = false

    /// The hottest sensor temperature from the last poll (used by performance mode UI)
    @Published var peakTemperature: Double = 0
    /// Label of the sensor currently holding `peakTemperature` (e.g. "CPU Die (Peak)")
    @Published var peakTemperatureLabel: String = ""
    /// Peak temperature for the CPU zone (nil if no CPU sensors discovered)
    @Published var peakCpuTemperature: Double = 0
    /// Peak temperature for the GPU zone
    @Published var peakGpuTemperature: Double = 0
    /// Peak temperature for the SSD zone
    @Published var peakSsdTemperature: Double = 0
    /// The target RPM % that performance mode is currently requesting (0–100)
    @Published var performanceCurvePercent: Double = 0
    /// True when battery saver has suppressed performance mode
    @Published var batterySaverActive = false

    /// User overrides that persist across poll cycles
    @Published var manualOverrides: [Int: Bool] = [:]   // fanIndex → manual on/off
    @Published var targetOverrides: [Int: Double] = [:]  // fanIndex → target RPM
    /// Shown in the Cooling card while a fan command has not taken. Cleared by the next
    /// command that does, and by switching mode.
    @Published var fanControlNotice: FanControlNotice?
    /// Per fan: Smart cooling holds off sending to that fan until then after a refused
    /// command. Per fan so one fan refusing does not freeze the others at their last speed.
    private var fanControlBackoffUntil: [Int: Date] = [:]
    /// Fans whose last Smart command was refused. The notice clears only once none are left,
    /// so one fan succeeding cannot hide another one failing.
    private var smartFailingFans: Set<Int> = []

    /// Bumped every time the fans change hands (any mode switch, hand back to macOS, helper
    /// loss). Replies and delayed sends from an earlier Manual session compare against it and
    /// are dropped, so they cannot take a fan back after the user picked another mode.
    /// Main thread only.
    private var fanSession = 0

    /// Not published, and updated by every poll whether or not the popover is open. For
    /// readers that need current values while the UI-facing `fans`/`sensors` are left alone
    /// to save SwiftUI work, i.e. diagnostics. Main thread only.
    private(set) var latestFans: [FanInfo] = []
    private(set) var latestSensors: [TemperatureSensor] = []
    /// A poll has read the fans at least once, popover open or not.
    private(set) var hasPolledFans = false

    /// Set by AppDelegate after helper is ready
    var helper: HelperConnection?

    /// Set by StatusBarController when popover opens/closes — controls adaptive poll interval
    var isPopoverVisible = false {
        didSet { updatePollInterval() }
    }

    private var smc: SMCConnection?
    private var timer: Timer?
    private var discoveredSensors: [String: TemperatureSensor] = [:]
    /// After initial discovery, only poll keys that have been found at least once
    private var activeSensorKeys: Set<String>?
    private var discoveryPollCount: Int = 0
    /// Consecutive failed reads per sensor key. A reading stays in use for a couple of misses
    /// so one dropped read does not make it flicker, then it is treated as gone rather than
    /// left frozen at its last value. Owned by `smcQueue`.
    private var sensorMisses: [String: Int] = [:]
    private static let sensorMissLimit = 3
    /// With the key set locked, the full list is still probed this often (in polls) so a
    /// sensor that was not answering during discovery is picked up later.
    private static let rediscoveryInterval = 30
    /// Track whether performance mode was active last poll so we can reset fans on toggle-off
    private var wasPerformanceModeActive = false

    // MARK: - Static Fan Property Cache
    private var cachedFanCount: Int?
    private var cachedMinRPM: [Int: Double] = [:]
    private var cachedMaxRPM: [Int: Double] = [:]

    // MARK: - Background Queue
    private let smcQueue = DispatchQueue(label: "com.idevtim.ChillMac.smc")
    /// Guard against overlapping poll cycles
    private var pollInFlight = false
    /// When target/mode were last read from SMC. Drives the reduced-rate refresh while hidden.
    private var lastFullFanRead: Date?
    /// Last target/mode actually read from the hardware, per fan index. Reused on cycles that
    /// skip those reads so diagnostics record a measurement rather than an echo of our own
    /// commands. Cleared whenever we hand the fans back to macOS.
    private var lastMeasuredTarget: [Int: Double] = [:]
    private var lastMeasuredMode: [Int: Bool] = [:]

    // MARK: - Thermal Zones

    private enum ThermalZone: String, CaseIterable {
        case cpu, gpu, memory, ssd, dieVRM, battery, ambient
    }

    /// Which SMC sensor keys belong to each thermal zone
    private static let zoneSensorKeys: [ThermalZone: Set<String>] = [
        .cpu:     ["Tp09","Tp0T","Tp01","Tp05","Tp0D","Tp0H","Tp0L","Tp0P","Tp0X","Tp0b",
                   "Tp00","Tp04","Tp08","Tp0C","Tp0G","Tp0K","Tp0O","Tp0R","Tp0U","Tp0a",
                   "Tp0d","Tp0g","Tp0j","Tp0m","Tp0p","Tp0u","Tp0y",
                   "TCDX","TCMb","TCMz","TCHP","TC0P","TC0D"],
        .gpu:     ["TPDX","TPMP","TPSP","TG0P","TG0D",
                   "Tg0U","Tg0X","Tg0d","Tg0g","Tg0j","Tg1Y","Tg1c"],
        .memory:  ["TRDX","TRD0","TMVR","Tm0P"],
        .ssd:     ["TH0x","TH0a","TH0b"],
        .dieVRM:  ["TDVx","TDTP","TDBP","TDCR"],
        .battery: ["TB0T","TB1T","TB2T"],
        .ambient: ["TAOL","TDEL","TDER","TDeL","TDeR","Ts0P","TA0P"],
    ]

    /// Fan affinity weights per zone: (Fan 0 / Left, Fan 1 / Right)
    /// Higher weight = this fan is more responsible for cooling this zone
    private static let zoneFanAffinity: [ThermalZone: (left: Double, right: Double)] = [
        .cpu:     (1.0, 1.0),   // SoC is center — both fans equally
        .gpu:     (1.0, 1.0),   // GPU is on-die with CPU on Apple Silicon
        .memory:  (1.0, 1.0),   // On-package DRAM — both fans
        .ssd:     (0.4, 1.0),   // SSD controller typically near right side
        .dieVRM:  (0.8, 0.8),   // Distributed power delivery
        .battery: (0.6, 0.6),   // Batteries span both sides, low priority
        .ambient: (0.5, 0.5),   // General — minimal contribution
    ]

    // MARK: - Fan Speed Smoothing

    /// Per-zone exponential moving average of peak temperature
    private var smoothedZoneTemps: [ThermalZone: Double] = [:]
    /// Track the last RPM we actually sent to each fan for gradual ramping
    private var lastSentRPM: [Int: Double] = [:]

    /// Track whether system is asleep so we skip fan commands
    private var systemAsleep = false
    /// Guard against double-registering system observers
    private var observersInstalled = false
    /// Track whether performance curve is suspended (screen sleep/lock)
    private var performanceSuspended = false
    /// Manual is on but the fans are not ours yet: just launched, helper just came back, or
    /// waking from sleep/lock. The next poll that has fan data takes them at the saved speeds.
    private var manualRestorePending = false

    // MARK: - Helper Readiness

    /// Serial, so overlapping checks queue behind each other rather than racing launchd.
    private let helperQueue = DispatchQueue(label: "com.idevtim.ChillMac.helperState")
    /// Guards the automatic path only. The user-initiated install has its own flag so a
    /// button tap is never swallowed by a background refresh that happens to be in flight.
    private var helperRefreshInFlight = false
    private var helperInstallInFlight = false {
        didSet {
            if helperBusy != helperInstallInFlight { helperBusy = helperInstallInFlight }
        }
    }

    /// True while a registration is under way. Registering, waiting for launchd, and probing
    /// can take several seconds, so the UI needs something to show for the button press.
    @Published private(set) var helperBusy = false

    /// Why the last install attempt did not get the helper running, in words the user can
    /// act on. Nil after a success, or once the state moves on to something that explains
    /// itself. Without this a refused registration left the Install button looking dead.
    @Published private(set) var helperInstallError: String?

    /// A helper from ChillMac before 1.8.1 is still installed and blocks ours. The UI then
    /// offers to remove it instead of an install that cannot succeed.
    @Published private(set) var legacyHelperDetected = false

    /// What to tell the user about fan control setup, if anything: the last install failure,
    /// or the leftover helper even before they have pressed anything.
    var helperProblem: String? {
        helperInstallError ?? (shouldOfferLegacyRemoval ? HelperInstaller.legacyHelperMessage : nil)
    }

    /// Whether setup should offer to remove the leftover helper instead of installing.
    /// Only where it actually blocks us: once ours is registered (running or awaiting
    /// approval) the old files are inert and the normal next step stays in place.
    var shouldOfferLegacyRemoval: Bool {
        guard legacyHelperDetected else { return false }
        switch helperState {
        case .needsInstall, .needsUpdate, .unresponsive: return true
        case .checking, .running, .needsApproval: return false
        }
    }

    /// Re-reads the helper's state without trying to install anything.
    ///
    /// Called on launch and every time the popover opens. That second call is what makes
    /// approval recoverable: a user who enables ChillMac under Login Items & Extensions has
    /// no way to tell the app about it, so without a re-check the app would keep insisting
    /// the helper was missing until the next relaunch.
    func refreshHelperState() {
        guard !helperRefreshInFlight, !helperInstallInFlight else { return }
        helperRefreshInFlight = true

        helperQueue.async { [weak self] in
            let state = HelperInstaller.currentState()
            let legacy = HelperInstaller.legacyHelperInstalled
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperRefreshInFlight = false
                self.legacyHelperDetected = legacy
                self.applyHelperState(state)
            }
        }
    }

    /// Reads the helper's state and registers the daemon only if it has never been installed
    /// or is out of date. States the user has to resolve themselves, approval in particular,
    /// are reported rather than retried, because retrying them silently is what hid the
    /// problem from the user in the first place.
    ///
    /// `installIfMissing` is false on a first run: onboarding explains the helper before
    /// asking for it, and registering here would put the macOS approval prompt up first.
    func resolveHelperAtLaunch(installIfMissing: Bool = true, completion: @escaping () -> Void) {
        helperInstallInFlight = true

        helperQueue.async { [weak self] in
            var state = HelperInstaller.currentState()
            var failure: String?
            NSLog("FanMonitor: helper state at launch — \(state)")

            if (state == .needsInstall && installIfMissing) || state == .needsUpdate {
                let result = Self.installAndSettle()
                state = result.state
                failure = result.failure
            }
            let legacy = HelperInstaller.legacyHelperInstalled

            DispatchQueue.main.async {
                guard let self else { return }
                self.helperInstallInFlight = false
                self.legacyHelperDetected = legacy
                self.applyHelperState(state)
                self.helperInstallError = failure
                completion()
            }
        }
    }

    /// Registers or re-registers the daemon, then re-reads the state.
    /// Sits behind the popover's Install / Update / Reinstall button.
    func installHelper() {
        guard !helperInstallInFlight else { return }
        helperInstallInFlight = true

        helperInstallError = nil

        helperQueue.async { [weak self] in
            let result = Self.installAndSettle()
            let legacy = HelperInstaller.legacyHelperInstalled
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperInstallInFlight = false
                self.legacyHelperDetected = legacy
                self.applyHelperState(result.state)
                self.helperInstallError = result.failure
            }
        }
    }

    /// Removes the pre-1.8.1 helper (macOS asks for an administrator password), then
    /// installs the current one. Sits behind the "Remove old helper" button.
    func removeLegacyHelperAndInstall() {
        guard !helperInstallInFlight else { return }
        helperInstallInFlight = true
        helperInstallError = nil

        helperQueue.async { [weak self] in
            var result: HelperInstaller.InstallResult
            if let failure = HelperInstaller.removeLegacyHelper() {
                result = HelperInstaller.InstallResult(state: HelperInstaller.currentState(), failure: failure)
            } else {
                result = Self.installAndSettle()
                // launchd can keep the old registration until restart even once the files
                // are gone. Say so rather than leave the user retrying.
                if let failure = result.failure {
                    result = HelperInstaller.InstallResult(
                        state: result.state,
                        failure: failure + " The old helper was removed; restart your Mac, then set up fan control again."
                    )
                }
            }
            let legacy = HelperInstaller.legacyHelperInstalled
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperInstallInFlight = false
                self.legacyHelperDetected = legacy
                self.applyHelperState(result.state)
                self.helperInstallError = result.failure
            }
        }
    }

    /// Installs, then waits for the result to settle before believing it.
    ///
    /// Registration is asynchronous on launchd's side and `SMAppService.status` lags it by a
    /// moment, so the first read after registering routinely reports "not installed" or "not
    /// answering" for a helper that is a second away from serving requests. Reading once made
    /// the button look broken: the first tap really did register the daemon, reported a stale
    /// status, and left the user to tap again for the state that had already arrived.
    ///
    /// Polls until the state is conclusive: `running` means done, `needsApproval` means the
    /// user has to act and no amount of waiting changes it. Must be called on `helperQueue`.
    ///
    /// Any other outcome comes back with a reason. The state alone cannot carry one: a
    /// refused registration leaves it at `needsInstall`, exactly where it started, so the UI
    /// saw no change at all and the button simply reappeared.
    private static func installAndSettle() -> HelperInstaller.InstallResult {
        let attempt = HelperInstaller.install()
        // Nothing was registered, so there is nothing to wait for.
        if HelperInstaller.locationProblem != nil || HelperInstaller.legacyHelperInstalled { return attempt }

        var state = attempt.state
        let deadline = Date().addingTimeInterval(6)
        while state != .running, state != .needsApproval, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.75)
            state = HelperInstaller.currentState()
        }

        switch state {
        case .running, .needsApproval:
            return HelperInstaller.InstallResult(state: state, failure: nil)
        case .unresponsive:
            return HelperInstaller.InstallResult(
                state: state,
                failure: attempt.failure ?? "The helper was installed but did not start. Check that only one copy of ChillMac is on this Mac, in Applications, then try again."
            )
        default:
            return HelperInstaller.InstallResult(
                state: state,
                failure: attempt.failure ?? "macOS did not install the helper. Make sure ChillMac is in your Applications folder, then try again."
            )
        }
    }

    /// Main thread only.
    private func applyHelperState(_ state: HelperInstaller.HelperState) {
        scheduleHelperRecheck(after: state)
        if state == .running || state == .needsApproval { helperInstallError = nil }
        guard helperState != state else { return }
        let couldControlFans = helperState.canControlFans
        helperState = state

        // Losing the helper mid-session leaves the fans wherever we last put them and the
        // override caches claiming we still own them. Neither is true any more.
        if couldControlFans && !state.canControlFans {
            NSLog("FanMonitor: helper became unavailable (\(state)) — dropping fan overrides")
            beginNewFanSession()
            wasPerformanceModeActive = false
            manualOverrides.removeAll()
            targetOverrides.removeAll()
            lastSentRPM.removeAll()
            smoothedZoneTemps.removeAll()
            if performanceCurvePercent != 0 { performanceCurvePercent = 0 }
            // The mode stays: Manual's speeds are saved, so it is picked back up when the
            // helper answers again, the same way Smart is.
        }

        // Covers launch as well: the helper starts out `.checking`. After a restart it often
        // only answers on a later re-check, so this is the one place to pick Manual back up.
        if !couldControlFans && state.canControlFans {
            resumeManualControl()
        }
    }

    /// Pending background re-check while the daemon is not answering, and the wait before
    /// the next one. Main thread only.
    private var helperRecheck: DispatchWorkItem?
    private var helperRecheckDelay: TimeInterval = 2

    /// Keeps probing a helper that is registered but did not answer. launchd starts the
    /// daemon on demand, and at login or right after an update it can miss the probe's
    /// timeout. The popover re-checks on every open, but Smart cooling has to take over
    /// the fans without anyone opening it, so until the daemon answers it is asked again
    /// here, backing off to once a minute. Main thread only.
    private func scheduleHelperRecheck(after state: HelperInstaller.HelperState) {
        helperRecheck?.cancel()
        helperRecheck = nil
        guard state == .unresponsive else {
            helperRecheckDelay = 2
            return
        }

        let work = DispatchWorkItem { [weak self] in self?.refreshHelperState() }
        helperRecheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + helperRecheckDelay, execute: work)
        helperRecheckDelay = min(helperRecheckDelay * 2, 60)
    }

    // MARK: - System Event Observers

    /// Call once after helper is ready. Listens for sleep/wake/lid-close to reset fans.
    func setupSystemObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        let ws = NSWorkspace.shared.notificationCenter

        ws.addObserver(self, selector: #selector(handleSleep), name: NSWorkspace.willSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleScreenSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(handleScreenWake), name: NSWorkspace.screensDidWakeNotification, object: nil)

        // Screen lock/unlock (Ctrl+Cmd+Q, fast user switch, etc.)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleScreenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(handleScreenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    /// Whether fans should stay under app control across display sleep, screen lock or
    /// system sleep, rather than being handed back to macOS.
    ///
    /// "Keep on power" is scoped to AC deliberately. Leaving fans pinned at a fixed RPM is
    /// cheap when plugged in and expensive on battery, so on battery this falls through to
    /// the plain screen-sleep preference and nothing changes.
    private func shouldKeepFansDuringSleep() -> Bool {
        if AppSettings.shared.keepFansClosedOnPower, PowerSource.isOnAC {
            return true
        }
        return AppSettings.shared.keepFansOnScreenSleep
    }

    @objc private func handleSleep() {
        // Set regardless: no fan commands should go out while the machine is down, whether
        // or not we keep the speeds we already set.
        systemAsleep = true

        // Closing the lid in clamshell posts this even when the Mac stays awake on an
        // external display, and resetting here is what undid "keep fans" for that setup.
        if shouldKeepFansDuringSleep() {
            NSLog("FanMonitor: system sleep — keeping fans as set (user preference)")
            return
        }

        NSLog("FanMonitor: system going to sleep — resetting fans to auto")
        resetAllFansToAuto()
    }

    @objc private func handleWake() {
        NSLog("FanMonitor: system woke up")
        systemAsleep = false
        // Performance curve will reapply on next poll cycle automatically
        resumeManualControl()
    }

    @objc private func handleScreenSleep() {
        if shouldKeepFansDuringSleep() {
            NSLog("FanMonitor: screen sleep — keeping fans active (user preference)")
            return
        }
        NSLog("FanMonitor: screen sleep (lid closed) — suspending performance, resetting fans")
        performanceSuspended = true
        resetAllFansToAuto()
    }

    @objc private func handleScreenWake() {
        NSLog("FanMonitor: screen woke (lid opened)")
        performanceSuspended = false
        resumePerformanceImmediately()
        resumeManualControl()
    }

    @objc private func handleScreenLocked() {
        if shouldKeepFansDuringSleep() {
            NSLog("FanMonitor: screen locked — keeping fans active (user preference)")
            return
        }
        NSLog("FanMonitor: screen locked — suspending performance, resetting fans")
        performanceSuspended = true
        resetAllFansToAuto()
    }

    @objc private func handleScreenUnlocked() {
        NSLog("FanMonitor: screen unlocked")
        performanceSuspended = false
        resumePerformanceImmediately()
        resumeManualControl()
    }

    /// Ends the current fan session: replies and queued slider sends from it are dropped from
    /// now on. Main thread only.
    private func beginNewFanSession() {
        fanSession += 1
        pendingManualRPM.removeAll()
    }

    /// How many times a refused hand-back to macOS is retried, 2 s apart.
    private static let releaseRetries = 3

    /// Asks the helper to put one fan back on automatic. A refusal is retried, as long as
    /// nothing has taken the fans since; if it still fails the user is told rather than left
    /// believing macOS has the fans. Safe from any thread.
    ///
    /// On Apple Silicon a refusal only counts if the fan is still forced. On M3/M4
    /// thermalmonitord holds idle fans in mode 3, and once `Ftst` is off the SMC refuses a
    /// write of auto to such a fan (result 130), though macOS already has it. So the mode is
    /// read back before retrying or warning. Intel tracks forcing in `FS!`, not the mode key,
    /// so there every refusal counts.
    private func sendFanToAuto(_ fanIndex: Int, session: Int, attempt: Int = 1) {
        guard let helper else { return }
        helper.setFanMode(fanIndex: fanIndex, isAuto: true) { [weak self] success, error in
            guard !success, let self else { return }
            #if arch(arm64)
            self.smcQueue.async { [weak self] in
                guard let self else { return }
                if let mode = try? self.smc?.readFanModeByte(index: fanIndex), mode != 1 {
                    NSLog("FanMonitor: fan \(fanIndex) refused auto but reads mode \(mode), so macOS already has it")
                    return
                }
                self.handleRefusedRelease(fanIndex, session: session, attempt: attempt, error: error)
            }
            #else
            self.handleRefusedRelease(fanIndex, session: session, attempt: attempt, error: error)
            #endif
        }
    }

    /// A fan really would not go back to automatic: retry while the session lasts, then warn.
    private func handleRefusedRelease(_ fanIndex: Int, session: Int, attempt: Int, error: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, session == self.fanSession else { return }
            NSLog("FanMonitor: fan \(fanIndex) refused auto (attempt \(attempt)) — \(error ?? "unknown")")
            guard attempt < Self.releaseRetries else {
                self.setFanControlNotice(.releaseFailed(error))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, session == self.fanSession else { return }
                self.sendFanToAuto(fanIndex, session: session, attempt: attempt + 1)
            }
        }
    }

    /// Reset all fans back to auto mode.
    /// Uses the SMC fan count so this works even if the `fans` array is empty or stale.
    /// Main thread only.
    func resetAllFansToAuto() {
        guard helper != nil else { return }

        // Synchronously, before anything else: a slider send or Manual takeover reply that
        // lands after this point must not take a fan back.
        beginNewFanSession()
        let session = fanSession
        manualOverrides.removeAll()
        targetOverrides.removeAll()

        wasPerformanceModeActive = false
        smoothedZoneTemps.removeAll()
        lastSentRPM.removeAll()
        let knownCount = fans.count
        let connection = smc

        // Determining the fan count means talking to IOKit, and this is called straight from
        // sleep/lock notifications on the main thread. smcQueue owns both the connection and
        // the cached count, so the whole lookup belongs there.
        smcQueue.async { [weak self] in
            guard let self else { return }
            // The fans just changed hands — anything we measured before is no longer their
            // state. Cleared here because this queue is where the poll writes them.
            self.lastFullFanRead = nil
            self.lastMeasuredTarget.removeAll()
            self.lastMeasuredMode.removeAll()

            var fanCount = self.cachedFanCount ?? 0
            if fanCount == 0, let connection, let read = try? connection.readFanCount() {
                self.cachedFanCount = read
                fanCount = read
            }
            for i in 0..<max(fanCount, knownCount) {
                self.sendFanToAuto(i, session: session)
            }
        }

        if performanceCurvePercent != 0 { performanceCurvePercent = 0 }
        // The mode is left alone. Smart's curve picks the fans back up on resume, and
        // Manual retakes them at the saved speeds (`resumeManualControl`). Switching to
        // Automatic goes through `setCoolingMode`, which stores the mode itself.
    }

    // MARK: - Cooling Mode

    /// Hands the fans to `mode`. The one entry point for the popover's Cooling control and
    /// onboarding, so `coolingMode` and `performanceMode` cannot drift apart.
    ///
    /// Leaving Smart for Manual has to disarm the curve here rather than on the next poll:
    /// the poll would see Smart just switched off, put every fan back on auto and wipe the
    /// overrides Manual had just set up. Main thread only.
    func setCoolingMode(_ mode: CoolingMode) {
        let settings = AppSettings.shared
        // Automatic picked again is not a no-op: it re-sends the hand-back, which is how the
        // user retries after a fan would not go back to macOS.
        guard settings.coolingMode != mode || settings.performanceMode != (mode == .smart)
              || mode == .auto else { return }

        settings.coolingMode = mode
        settings.performanceMode = (mode == .smart)
        fanControlNotice = nil
        fanControlBackoffUntil.removeAll()
        smartFailingFans.removeAll()
        beginNewFanSession()
        updatePollInterval()

        switch mode {
        case .auto:
            resetAllFansToAuto()
        case .smart:
            // The curve takes over on the next poll. Fans already in manual stay there and
            // are moved to the curve's target rather than bouncing through auto.
            resumePerformanceImmediately()
        case .manual:
            wasPerformanceModeActive = false
            smoothedZoneTemps.removeAll()
            lastSentRPM.removeAll()
            if performanceCurvePercent != 0 { performanceCurvePercent = 0 }
            if batterySaverActive { batterySaverActive = false }
            for fan in fans {
                takeManualControl(of: fan)
            }
        }
    }

    /// Switches Smart cooling's level. The ramp limits are there so the fans don't audibly
    /// hunt as temperatures drift, but under them a step down to Quiet took around half a
    /// minute to be heard. A level the user just picked is applied in one step, right away.
    func setPerformanceLevel(_ level: PerformanceLevel) {
        let settings = AppSettings.shared
        guard settings.performanceLevel != level else { return }
        settings.performanceLevel = level
        lastSentRPM.removeAll()
        resumePerformanceImmediately()
    }

    /// Puts one fan in manual mode at a speed it can already be heard at: the target Smart
    /// was holding, else its current speed, else its minimum.
    private func takeManualControl(of fan: FanInfo) {
        guard let helper else { return }
        let initialRPM = targetOverrides[fan.id] ?? (fan.currentRPM > fan.minRPM ? fan.currentRPM : fan.minRPM)
        manualOverrides[fan.id] = true
        targetOverrides[fan.id] = initialRPM
        let session = fanSession

        helper.setFanMode(fanIndex: fan.id, isAuto: false) { [weak self] success, error in
            DispatchQueue.main.async {
                // A reply from before the user switched mode (or the screen locked) is stale:
                // acting on it would send a speed, and a speed command forces the fan.
                guard let self, session == self.fanSession else { return }
                if error == kFanHandoverPendingMessage {
                    // macOS has not let go yet. Keep the fan shown as manual and ask again;
                    // the retry picks up any target the slider set in the meantime.
                    self.setFanControlNotice(.handingOver)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                        guard let self, session == self.fanSession,
                              AppSettings.shared.coolingMode == .manual,
                              self.manualOverrides[fan.id] == true else { return }
                        self.takeManualControl(of: self.fans.first { $0.id == fan.id } ?? fan)
                    }
                    return
                }
                guard success else {
                    NSLog("FanMonitor: manual mode failed for fan \(fan.id) — \(error ?? "unknown")")
                    self.manualOverrides[fan.id] = false
                    self.targetOverrides[fan.id] = nil
                    self.setFanControlNotice(.refused(error))
                    return
                }
                self.setFanControlNotice(nil)
                // The slider may have moved during the handover; send what it shows now.
                let rpm = self.targetOverrides[fan.id] ?? initialRPM
                self.requestManualFanSpeed(fanIndex: fan.id, rpm: Int(rpm)) { [weak self] message in
                    self?.setFanControlNotice(.refused(message))
                }
            }
        }
    }

    /// Puts Manual back in charge of the fans at their saved speeds, if Manual is the mode.
    /// The fans may not be known yet (first poll after launch, or the popover is hidden), so
    /// this only arms the restore and asks for a poll; `completeManualRestore` does the work.
    /// Wake, screen wake and unlock can arrive together, so it is safe to call repeatedly.
    /// Main thread only.
    private func resumeManualControl() {
        guard AppSettings.shared.coolingMode == .manual, helperReady,
              !systemAsleep, !performanceSuspended else { return }
        manualRestorePending = true
        guard smc != nil else { return }
        // Let any auto reset from sleep or lock reach the helper first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.poll()
        }
    }

    /// Called from the poll with fresh fan data while a restore is armed. Fans already under
    /// manual control are left as they are. Main thread only.
    private func completeManualRestore() {
        guard !fans.isEmpty else { return }
        manualRestorePending = false
        guard AppSettings.shared.coolingMode == .manual, helperReady,
              !systemAsleep, !performanceSuspended else { return }

        // No saved speed (Manual was picked before speeds were saved) means there is nothing
        // to go back to. Pinning the fan at whatever macOS has it on now would look like
        // Manual while being an arbitrary speed, so hand the fans to macOS instead.
        let pending = fans.filter { manualOverrides[$0.id] != true }
        guard pending.allSatisfy({ AppSettings.shared.manualFanTarget(for: $0.id) != nil }) else {
            NSLog("FanMonitor: no saved manual speeds — switching to Automatic")
            setCoolingMode(.auto)
            return
        }

        NSLog("FanMonitor: restoring manual fan speeds")
        // Taking the fans starts a new session, so an Auto retry still pending from the sleep
        // or lock reset cannot land after the restore and undo it.
        beginNewFanSession()
        for fan in pending {
            if let saved = AppSettings.shared.manualFanTarget(for: fan.id), fan.maxRPM > fan.minRPM {
                targetOverrides[fan.id] = min(max(saved, fan.minRPM), fan.maxRPM)
            }
            takeManualControl(of: fan)
        }
    }

    /// Hands the fans back to macOS, then unregisters the helper. Behind Settings › Manage.
    func removeHelper() {
        guard !helperInstallInFlight else { return }
        helperInstallInFlight = true
        setCoolingMode(.auto)
        let fanCount = fans.count
        let connection = helper

        helperQueue.async { [weak self] in
            // Waits for the replies: unregistering stops the daemon, and a reset still in
            // flight at that point would leave the fans pinned at their last speed.
            connection?.setFansToAutoAndWait(fanCount: fanCount)
            HelperInstaller.unregister()
            let state = HelperInstaller.currentState()
            DispatchQueue.main.async {
                guard let self else { return }
                self.helperInstallInFlight = false
                self.applyHelperState(state)
            }
        }
    }

    /// After screen wake/unlock, trigger an immediate poll so fans don't wait up to 2s.
    /// Runs on main thread to avoid "Publishing changes from within view updates" warnings.
    private func resumePerformanceImmediately() {
        guard AppSettings.shared.performanceMode, helperReady, smc != nil else { return }
        // Small delay to let the auto-reset XPC calls complete first
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.poll()
        }
    }

    // MARK: - Battery State (lightweight check for battery saver)

    private struct BatterySaverPolicy {
        let enabled: Bool
        let forcePerformanceOnBattery: Bool
        let threshold: Int
    }

    private func checkBatterySaver(policy: BatterySaverPolicy) -> Bool {
        guard policy.enabled, !policy.forcePerformanceOnBattery else { return false }

        guard let power = PowerSource.current() else { return false }
        if power.isOnAC { return false }
        return power.charge <= policy.threshold
    }

    func startMonitoring() {
        do {
            smc = try SMCConnection()
            smcError = nil
        } catch {
            smcError = error.localizedDescription
            return
        }

        poll()
        schedulePollTimer()
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        scheduledPollInterval = nil
        // Hand the connection to smcQueue to close. A poll already dispatched there holds
        // this same object and would otherwise issue IOKit calls on a closed port.
        // The cached hardware constants are read on that queue too, so they go with it.
        let closing = smc
        smc = nil
        smcQueue.async { [weak self] in
            closing?.close()
            self?.cachedFanCount = nil
            self?.cachedMinRPM.removeAll()
            self?.cachedMaxRPM.removeAll()
        }
        removeSystemObservers()
    }

    /// Current poll interval: 2s when popover visible or performance mode active, 10s idle
    private var currentPollInterval: TimeInterval {
        if isPopoverVisible || AppSettings.shared.performanceMode { return 2.0 }
        return 10.0
    }

    /// Interval the live timer was created with, so `updatePollInterval` can no-op.
    private var scheduledPollInterval: TimeInterval?

    private func schedulePollTimer() {
        timer?.invalidate()
        scheduledPollInterval = currentPollInterval
        let newTimer = Timer(timeInterval: currentPollInterval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        // .common, not the default mode: dragging the speed slider or resizing the popover
        // puts the run loop in event-tracking mode, where a default-mode timer stops firing.
        // Performance mode must keep driving the fan curve through those interactions.
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    /// Re-evaluate poll interval when conditions change. Rescheduling restarts the countdown,
    /// so it only happens when the interval genuinely changed — `applyPerformanceCurve` asks
    /// on every cycle, and battery saver can leave it asking indefinitely.
    func updatePollInterval() {
        guard timer != nil, currentPollInterval != scheduledPollInterval else { return }
        schedulePollTimer()
    }

    private func removeSystemObservers() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    private func poll() {
        guard let smc = smc, !pollInFlight else { return }
        pollInFlight = true
        let popoverVisible = isPopoverVisible
        let performanceMode = AppSettings.shared.performanceMode
        let helperReadySnapshot = helperReady
        let manualOverridesSnapshot = manualOverrides
        let targetOverridesSnapshot = targetOverrides
        let batterySaverPolicy = BatterySaverPolicy(
            enabled: AppSettings.shared.batterySaverEnabled,
            forcePerformanceOnBattery: AppSettings.shared.forcePerformanceOnBattery,
            threshold: AppSettings.shared.batterySaverThreshold
        )

        smcQueue.async { [weak self] in
            guard let self else { return }
            var updatedFans: [FanInfo]?
            var pollError: String?

            // Read fans
            do {
                let fanCount = try self.cachedFanCount ?? smc.readFanCount()
                if self.cachedFanCount == nil { self.cachedFanCount = fanCount }

                var fanSnapshot: [FanInfo] = []

                // Full read every cycle when visible. When hidden, refresh target/mode on a
                // time basis rather than a poll count — the poll interval varies (2s vs 10s),
                // and the diagnostic logger samples once a minute, so a count-based cadence
                // left it with nothing recently measured to record.
                let now = Date()
                let needsFullRead = popoverVisible
                    || self.lastFullFanRead.map { now.timeIntervalSince($0) >= 25 } ?? true
                if needsFullRead { self.lastFullFanRead = now }

                for i in 0..<fanCount {
                    // Keep the raw optional: a failed read is "unknown", not "0 RPM".
                    let rawCurrent = try? smc.readFanSpeed(index: i)
                    let current = self.clampRPM(rawCurrent ?? 0)

                    // Use cached min/max — they're hardware constants
                    let minRPM: Double
                    if let cached = self.cachedMinRPM[i] {
                        minRPM = cached
                    } else {
                        let read = try? smc.readFanMinSpeed(index: i)
                        var raw = self.clampRPM(read ?? 0)
                        // Cache only a plausible reading. A fallback cached after one failed
                        // or zero read would stick for the life of the app; uncached, the
                        // next poll reads the limit again.
                        let plausible = read != nil && raw >= 100
                        if !plausible { raw = 1000 }
                        if plausible { self.cachedMinRPM[i] = raw }
                        minRPM = raw
                    }

                    let maxRPM: Double
                    if let cached = self.cachedMaxRPM[i] {
                        maxRPM = cached
                    } else {
                        let read = try? smc.readFanMaxSpeed(index: i)
                        var raw = self.clampRPM(read ?? 0)
                        let plausible = read != nil && raw >= 1000 && raw > minRPM
                        if !plausible { raw = 15000 }
                        if plausible { self.cachedMaxRPM[i] = raw }
                        maxRPM = raw
                    }

                    // Skip target/mode reads on in-between cycles — saves 2 IOKit calls per fan.
                    // On those cycles reuse the last real SMC reading (at most ~25s old) so
                    // diagnostics still get a measurement. Only when the hardware has never
                    // answered do we fall back to the app's own override cache, and that
                    // value is flagged unmeasured so it can be logged as null instead of
                    // being passed off as a reading.
                    let target: Double
                    let isManual: Bool
                    let targetValid: Bool
                    let modeValid: Bool
                    if needsFullRead {
                        let rawTarget = try? smc.readFanTargetSpeed(index: i)
                        let rawMode = try? smc.readFanMode(index: i)
                        if let rawTarget { self.lastMeasuredTarget[i] = self.clampRPM(rawTarget) }
                        if let rawMode { self.lastMeasuredMode[i] = rawMode }
                        target = self.clampRPM(rawTarget ?? 0)
                        isManual = rawMode ?? false
                        targetValid = rawTarget != nil
                        modeValid = rawMode != nil
                    } else {
                        let measuredTarget = self.lastMeasuredTarget[i]
                        let measuredMode = self.lastMeasuredMode[i]
                        target = measuredTarget ?? targetOverridesSnapshot[i] ?? 0
                        isManual = measuredMode ?? manualOverridesSnapshot[i] ?? false
                        targetValid = measuredTarget != nil
                        modeValid = measuredMode != nil
                    }

                    let name: String
                    if fanCount == 1 {
                        name = "Fan"
                    } else if i == 0 {
                        name = "Left Fan"
                    } else if i == 1 {
                        name = "Right Fan"
                    } else {
                        name = "Fan \(i + 1)"
                    }

                    fanSnapshot.append(FanInfo(
                        id: i,
                        name: name,
                        currentRPM: current,
                        minRPM: minRPM,
                        maxRPM: maxRPM,
                        targetRPM: target,
                        isManualMode: isManual,
                        currentRPMValid: rawCurrent != nil,
                        targetRPMValid: targetValid,
                        isManualModeValid: modeValid
                    ))
                }

                updatedFans = fanSnapshot
            } catch {
                pollError = error.localizedDescription
            }

            // Read temperature sensors — after 5 full discovery passes, only poll active keys
            self.discoveryPollCount += 1
            let keysToProbe: [(key: String, label: String)]
            let rediscovering = self.activeSensorKeys != nil
                && self.discoveryPollCount % Self.rediscoveryInterval == 0
            if let activeKeys = self.activeSensorKeys, !rediscovering {
                keysToProbe = SMCKey.temperatureKeys.filter { activeKeys.contains($0.key) }
            } else {
                keysToProbe = SMCKey.temperatureKeys
            }

            for (key, label) in keysToProbe {
                if let temp = try? smc.readTemperature(key: key), temp > 0, temp < 150 {
                    self.discoveredSensors[key] = TemperatureSensor(id: key, label: label, temperature: temp)
                    self.sensorMisses[key] = 0
                    if rediscovering { self.activeSensorKeys?.insert(key) }
                } else if self.discoveredSensors[key] != nil {
                    self.sensorMisses[key, default: 0] += 1
                }
            }

            // After 5 discovery passes, lock to only discovered keys
            if self.activeSensorKeys == nil && self.discoveryPollCount >= 5 && !self.discoveredSensors.isEmpty {
                self.activeSensorKeys = Set(self.discoveredSensors.keys)
            }

            // Readings that have stopped coming in are dropped rather than left frozen at
            // their last value: Smart would otherwise keep steering by a temperature that
            // is no longer true.
            let freshSensors = self.discoveredSensors.filter {
                (self.sensorMisses[$0.key] ?? 0) < Self.sensorMissLimit
            }
            let knownSensorKeys = Set(self.discoveredSensors.keys)
            let stableSensors = SMCKey.temperatureKeys.compactMap { key, _ in
                freshSensors[key]
            }
            let hottest = stableSensors.max { $0.temperature < $1.temperature }
            let peak = hottest?.temperature ?? 0
            let peakLabel = hottest?.label ?? ""

            // Categorical peaks by thermal zone (used by DiagnosticLogger)
            func zonePeak(_ zone: ThermalZone) -> Double {
                guard let keys = Self.zoneSensorKeys[zone] else { return 0 }
                return keys.compactMap { freshSensors[$0]?.temperature }.max() ?? 0
            }
            let cpuPeak = zonePeak(.cpu)
            let gpuPeak = zonePeak(.gpu)
            let ssdPeak = zonePeak(.ssd)
            let sensorsByKey = freshSensors
            let batterySaverShouldSuppress = performanceMode && helperReadySnapshot
                ? self.checkBatterySaver(policy: batterySaverPolicy)
                : false

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { self.pollInFlight = false }

                if let pollError {
                    self.smcError = pollError
                } else if self.smcError != nil {
                    self.smcError = nil
                }

                // Only publish when popover is visible or performance mode needs fan data,
                // to avoid unnecessary SwiftUI view diffs while the popover is hidden.
                if let updatedFans {
                    self.latestFans = updatedFans
                    self.hasPolledFans = true
                }
                self.latestSensors = stableSensors
                if let updatedFans, self.isPopoverVisible || performanceMode || self.manualRestorePending {
                    if self.fans != updatedFans {
                        self.fans = updatedFans
                    }
                    // Flagged on publish, not on poll completion: while the popover is hidden
                    // and performance mode is off, polls run but `fans` is never filled in, so
                    // "a poll finished" wouldn't mean the array is trustworthy yet.
                    if !self.hasCompletedFirstPoll {
                        self.hasCompletedFirstPoll = true
                    }
                }
                if self.manualRestorePending {
                    self.completeManualRestore()
                }

                // Threshold @Published updates — EMA produces hundredths-of-a-degree noise that
                // would otherwise fire SwiftUI invalidations every 2s for the entire 24/7 lifetime
                // of the app, even with the popover closed (NSHostingController retains the view tree).
                let tempEpsilon = 0.1
                if abs(self.peakTemperature - peak) >= tempEpsilon {
                    self.peakTemperature = peak
                }
                if self.peakTemperatureLabel != peakLabel {
                    self.peakTemperatureLabel = peakLabel
                }
                if abs(self.peakCpuTemperature - cpuPeak) >= tempEpsilon {
                    self.peakCpuTemperature = cpuPeak
                }
                if abs(self.peakGpuTemperature - gpuPeak) >= tempEpsilon {
                    self.peakGpuTemperature = gpuPeak
                }
                if abs(self.peakSsdTemperature - ssdPeak) >= tempEpsilon {
                    self.peakSsdTemperature = ssdPeak
                }
                // Only publish sensor array UI data when the popover is visible
                if self.isPopoverVisible {
                    if self.sensors != stableSensors {
                        self.sensors = stableSensors
                    }
                }
                // Performance mode: zone-aware fan curve based on per-zone temperatures
                self.applyPerformanceCurve(sensors: sensorsByKey, knownSensorKeys: knownSensorKeys,
                                           batterySaverShouldSuppress: batterySaverShouldSuppress)
            }
        }
    }

    // MARK: - Performance Mode Fan Curve

    /// Minimum fan speed % (above minRPM) while performance mode is engaged.
    /// Keeping a non-zero floor — and staying in manual mode — eliminates the audible
    /// "on / off / on / off" cycling that happens when fans bounce between manual and auto.
    private func minFanSpeedFloor() -> Double {
        switch AppSettings.shared.performanceLevel {
        case .low: return 0.0      // sits at exactly minRPM — inaudible, but never auto
        case .medium: return 0.10
        case .high: return 0.25
        case .max: return 0.50     // proactive baseline; never need to spin up from cold
        }
    }

    /// Max RPM increase per 2s poll cycle. Lower = gentler audible ramp-up.
    private func rampUpRate() -> Double {
        switch AppSettings.shared.performanceLevel {
        case .low: return 400
        case .medium: return 700
        case .high: return 1200
        case .max: return 2000
        }
    }

    /// Max RPM decrease per 2s poll cycle. Always slower than ramp-up.
    private func rampDownRate() -> Double {
        switch AppSettings.shared.performanceLevel {
        case .low: return 150
        case .medium: return 250
        case .high: return 400
        case .max: return 500
        }
    }

    /// EMA factor for temperature smoothing — lower = heavier smoothing, slower reactivity.
    /// Low mode is heavily damped so brief temp spikes don't audibly spin the fans up.
    private func smoothingFactor() -> Double {
        switch AppSettings.shared.performanceLevel {
        case .low: return 0.15
        case .medium: return 0.25
        case .high: return 0.35
        case .max: return 0.50
        }
    }

    /// Maps a (smoothed) peak zone temperature to a fan speed % between the level's
    /// floor and 100%. Curves are continuous so there are no audible cliffs.
    private func fanSpeedPercent(forTemperature temp: Double) -> Double {
        switch AppSettings.shared.performanceLevel {
        case .low:
            // Floor = minRPM (inaudible). Only intervenes once the chassis is genuinely hot.
            switch temp {
            case ...70: return 0.0
            case 70..<85:  return        (temp - 70) / 15.0 * 0.30  // 0 → 30%
            case 85..<95:  return 0.30 + (temp - 85) / 10.0 * 0.30  // 30 → 60%
            case 95..<105: return 0.60 + (temp - 95) / 10.0 * 0.20  // 60 → 80%
            default: return 0.80
            }
        case .medium:
            // Floor = 10%. Quiet idle, responsive once load shows up.
            switch temp {
            case ...55: return 0.10
            case 55..<70: return 0.10 + (temp - 55) / 15.0 * 0.25   // 10 → 35%
            case 70..<82: return 0.35 + (temp - 70) / 12.0 * 0.30   // 35 → 65%
            case 82..<92: return 0.65 + (temp - 82) / 10.0 * 0.25   // 65 → 90%
            default: return min(0.90 + (temp - 92) / 8.0 * 0.10, 1.0)
            }
        case .high:
            // Floor = 25%. Aggressive — keeps the chassis cool well before thermal pressure.
            switch temp {
            case ...45: return 0.25
            case 45..<58: return 0.25 + (temp - 45) / 13.0 * 0.25   // 25 → 50%
            case 58..<70: return 0.50 + (temp - 58) / 12.0 * 0.25   // 50 → 75%
            case 70..<82: return 0.75 + (temp - 70) / 12.0 * 0.20   // 75 → 95%
            default: return 1.0
            }
        case .max:
            // Smart max: high baseline (50%) so cooling is preemptive, ramps to 100% well
            // before throttle territory. NOT constant-100% — that's pointless noise & wear
            // when there's thermal headroom.
            switch temp {
            case ...40: return 0.50
            case 40..<55: return 0.50 + (temp - 40) / 15.0 * 0.20   // 50 → 70%
            case 55..<68: return 0.70 + (temp - 55) / 13.0 * 0.30   // 70 → 100%
            default: return 1.0
            }
        }
    }

    /// CPU and GPU keys: the readings Smart must have to steer. Without them it hands the
    /// fans back to macOS rather than guess.
    private static let essentialSensorKeys: Set<String> =
        (zoneSensorKeys[.cpu] ?? []).union(zoneSensorKeys[.gpu] ?? [])

    /// `sensors` holds only readings that are still coming in; `knownSensorKeys` every key
    /// that has ever answered.
    private func applyPerformanceCurve(sensors: [String: TemperatureSensor], knownSensorKeys: Set<String>,
                                       batterySaverShouldSuppress: Bool) {
        // Skip fan commands while system is asleep or performance is suspended (screen lock/sleep)
        guard !systemAsleep, !performanceSuspended else { return }

        let performanceEnabled = AppSettings.shared.performanceMode && helperReady

        // Re-evaluate poll interval when performance mode changes
        if performanceEnabled != wasPerformanceModeActive || (performanceEnabled && !wasPerformanceModeActive) {
            updatePollInterval()
        }

        // Battery saver: suppress performance mode when on battery below threshold
        let batterySaving = performanceEnabled && batterySaverShouldSuppress
        if batterySaverActive != batterySaving { batterySaverActive = batterySaving }

        // Temperatures gone: CPU/GPU readings stopped (or, on a Mac that never had them,
        // every reading stopped). Steering by the last known value could hold the fans low
        // while the chip heats up, so macOS gets them until readings return.
        let hasEssential = !knownSensorKeys.isDisjoint(with: Self.essentialSensorKeys)
        let sensorsLost = hasEssential
            ? Set(sensors.keys).isDisjoint(with: Self.essentialSensorKeys)
            : sensors.isEmpty
        let sensorsUnavailable = performanceEnabled && !batterySaving && sensorsLost
        if sensorsUnavailable {
            // A fan that would not go back is the more important thing to show: saying macOS
            // runs the fans would be wrong while one is still held.
            if fanControlNotice?.isReleaseFailure != true {
                setFanControlNotice(.sensorsUnavailable)
            }
        } else if fanControlNotice == .sensorsUnavailable {
            setFanControlNotice(nil)
        }

        let isActive = performanceEnabled && !batterySaving && !sensorsLost

        guard helper != nil else { return }

        // If performance mode was just turned off (or suppressed by battery saver, or lost its
        // temperatures), hand fans back to macOS auto. This is the ONLY path that returns
        // fans to auto — while perf mode is engaged, fans stay in manual mode (at the level's
        // floor at minimum). Also covers arriving from Manual with the curve already
        // suppressed: the curve never ran, but Manual's fans are still held.
        let holdingFans = performanceEnabled && !manualOverrides.isEmpty
        if !isActive && (wasPerformanceModeActive || holdingFans) {
            wasPerformanceModeActive = false
            beginNewFanSession()
            let session = fanSession
            for fan in fans {
                sendFanToAuto(fan.id, session: session)
            }
            fanControlBackoffUntil.removeAll()
            smartFailingFans.removeAll()
            manualOverrides.removeAll()
            targetOverrides.removeAll()
            if performanceCurvePercent != 0 { performanceCurvePercent = 0 }
            smoothedZoneTemps.removeAll()
            lastSentRPM.removeAll()
            // Force a fresh read now that macOS owns the fans again.
            invalidateMeasuredFanState()
            return
        }

        guard isActive else { return }
        if !wasPerformanceModeActive {
            // Smart is taking the fans (first poll in Smart, after a resume, or once
            // temperatures return). A new session, so an Auto retry still pending from the
            // last hand-back cannot land after Smart's first command and undo it.
            beginNewFanSession()
        }
        wasPerformanceModeActive = true

        let floor = minFanSpeedFloor()
        let smoothFactor = smoothingFactor()
        let upRate = rampUpRate()
        let downRate = rampDownRate()

        // Per-zone smoothed temp → curve % contribution
        var zonePcts: [ThermalZone: Double] = [:]
        for zone in ThermalZone.allCases {
            guard let zoneKeys = Self.zoneSensorKeys[zone] else { continue }
            let zonePeak = zoneKeys.compactMap { sensors[$0]?.temperature }.max()
            guard let peak = zonePeak, peak > 0 else { continue }

            if let prev = smoothedZoneTemps[zone] {
                smoothedZoneTemps[zone] = prev + smoothFactor * (peak - prev)
            } else {
                smoothedZoneTemps[zone] = peak
            }
            zonePcts[zone] = fanSpeedPercent(forTemperature: smoothedZoneTemps[zone]!)
        }

        // Each fan = max contribution across zones (weighted by zone-fan affinity)
        var fanPcts: [Int: Double] = [:]
        let isSingleFan = fans.count <= 1
        for (zone, pct) in zonePcts {
            guard let affinity = Self.zoneFanAffinity[zone] else { continue }
            if isSingleFan {
                let contribution = pct * max(affinity.left, affinity.right)
                fanPcts[0] = max(fanPcts[0] ?? 0, contribution)
            } else {
                fanPcts[0] = max(fanPcts[0] ?? 0, pct * affinity.left)
                fanPcts[1] = max(fanPcts[1] ?? 0, pct * affinity.right)
                for fan in fans where fan.id > 1 {
                    let contribution = pct * max(affinity.left, affinity.right)
                    fanPcts[fan.id] = max(fanPcts[fan.id] ?? 0, contribution)
                }
            }
        }

        // Floor: every fan sits at >= floor while perf mode is on. This is what kills
        // the audible on/off/on/off cycling — fans never drop to "auto" mid-session.
        for fan in fans {
            fanPcts[fan.id] = max(fanPcts[fan.id] ?? 0, floor)
        }

        // UI shows the highest fan percentage. Thresholded for the same reason the peak
        // temperatures are: the EMA feeding it jitters in hundredths of a percent, and every
        // write invalidates the popover's view tree even while it is closed.
        let maxPct = fanPcts.values.max() ?? floor
        let curvePercent = maxPct * 100
        if abs(performanceCurvePercent - curvePercent) >= 0.1 {
            performanceCurvePercent = curvePercent
        }

        // Send each fan to its target with per-level rate limiting
        let now = Date()
        let session = fanSession
        for fan in fans {
            // After a refusal, give that fan a rest before asking again: each fresh attempt
            // can hold the helper for its whole handover window.
            if let backoff = fanControlBackoffUntil[fan.id], backoff > now { continue }

            let pct = fanPcts[fan.id] ?? floor
            let desiredRPM = fan.minRPM + pct * (fan.maxRPM - fan.minRPM)

            var rampedRPM = desiredRPM
            if let lastRPM = lastSentRPM[fan.id] {
                let delta = desiredRPM - lastRPM
                if delta > 0 {
                    rampedRPM = min(desiredRPM, lastRPM + upRate)
                } else {
                    rampedRPM = max(desiredRPM, lastRPM - downRate)
                }
            }

            // Clamped after rounding: rounding to the nearest 100 can step past the fan's
            // limits (a 9,072 RPM maximum rounds to 9,100).
            let rounded = min(max((rampedRPM / 100).rounded() * 100, fan.minRPM), fan.maxRPM)

            // Suppress XPC spam unless the target moved or we don't yet own the fan
            let currentTarget = targetOverrides[fan.id] ?? -1
            let alreadyManual = manualOverrides[fan.id] == true
            guard abs(rounded - currentTarget) >= 100 || !alreadyManual else { continue }

            lastSentRPM[fan.id] = rounded
            targetOverrides[fan.id] = rounded
            manualOverrides[fan.id] = true
            helper?.setFanSpeed(fanIndex: fan.id, rpm: Int(rounded)) { [weak self] success, error in
                DispatchQueue.main.async {
                    guard let self, session == self.fanSession else { return }
                    guard success else {
                        // Not ours after all, so the next poll tries again instead of
                        // assuming the fan is already at this target.
                        self.manualOverrides[fan.id] = false
                        if error == kFanHandoverPendingMessage {
                            self.setFanControlNotice(.handingOver)
                        } else {
                            self.fanControlBackoffUntil[fan.id] = Date().addingTimeInterval(30)
                            self.smartFailingFans.insert(fan.id)
                            self.setFanControlNotice(.refused(error))
                            // The helper may have forced the fan before the speed write was
                            // refused. Left like that it would hold its old speed through
                            // the 30 s wait, so macOS gets it back until the retry.
                            self.sendFanToAuto(fan.id, session: session)
                        }
                        return
                    }
                    self.fanControlBackoffUntil[fan.id] = nil
                    self.smartFailingFans.remove(fan.id)
                    if self.smartFailingFans.isEmpty, self.fanControlNotice != .sensorsUnavailable {
                        self.setFanControlNotice(nil)
                    }
                }
            }
        }
    }

    private func setFanControlNotice(_ notice: FanControlNotice?) {
        if fanControlNotice != notice { fanControlNotice = notice }
    }

    // MARK: - Manual Speed Coalescing

    /// Pending manual target per fan, and when that fan was last sent one.
    private var pendingManualRPM: [Int: Int] = [:]
    private var lastManualSendAt: [Int: Date] = [:]
    private var manualSendScheduled: Set<Int> = []
    /// Minimum spacing between manual speed commands for one fan.
    private static let manualSendInterval: TimeInterval = 0.15

    /// Sends a manual fan speed, coalescing bursts. Dragging the slider emits a value per
    /// 100 RPM step — dozens of privileged XPC round-trips, each one an SMC write — which
    /// made the drag stutter and hammered the daemon. Leading edge goes out immediately so
    /// the fan responds at once; the rest collapse into one trailing send of the final value.
    /// Main thread only.
    func requestManualFanSpeed(fanIndex: Int, rpm: Int, onFailure: @escaping (String) -> Void) {
        // Only Manual sends speeds through here, and only for a fan it holds. A late slider
        // event after a mode switch would otherwise force the fan straight back.
        guard AppSettings.shared.coolingMode == .manual, manualOverrides[fanIndex] == true else { return }
        pendingManualRPM[fanIndex] = rpm
        // Saved on request rather than on success: a send refused during the handover is
        // still the speed the user chose, and the retry delivers it.
        AppSettings.shared.setManualFanTarget(Double(rpm), for: fanIndex)

        let now = Date()
        let elapsed = lastManualSendAt[fanIndex].map { now.timeIntervalSince($0) } ?? .greatestFiniteMagnitude
        if elapsed >= Self.manualSendInterval {
            flushManualFanSpeed(fanIndex: fanIndex, onFailure: onFailure)
            return
        }

        guard !manualSendScheduled.contains(fanIndex) else { return }
        manualSendScheduled.insert(fanIndex)
        let delay = Self.manualSendInterval - elapsed
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.manualSendScheduled.remove(fanIndex)
            self.flushManualFanSpeed(fanIndex: fanIndex, onFailure: onFailure)
        }
    }

    private func flushManualFanSpeed(fanIndex: Int, onFailure: @escaping (String) -> Void) {
        // `beginNewFanSession` empties the pending table, so a send queued before a mode
        // switch or lock finds nothing here and is dropped.
        guard let rpm = pendingManualRPM.removeValue(forKey: fanIndex), let helper,
              AppSettings.shared.coolingMode == .manual, manualOverrides[fanIndex] == true else { return }
        lastManualSendAt[fanIndex] = Date()
        let session = fanSession
        helper.setFanSpeed(fanIndex: fanIndex, rpm: rpm) { [weak self] success, error in
            // During the handover `takeManualControl` is already retrying, and it sends the
            // latest target once the fan is released.
            guard !success, error != kFanHandoverPendingMessage else { return }
            DispatchQueue.main.async {
                guard let self, session == self.fanSession else { return }
                onFailure(error ?? "Failed to set fan speed")
            }
        }
    }

    /// Drops the cached SMC readings for target/mode and forces the next poll to re-read them.
    /// Hops to `smcQueue` because that is the only place those values are written.
    private func invalidateMeasuredFanState() {
        smcQueue.async {
            self.lastFullFanRead = nil
            self.lastMeasuredTarget.removeAll()
            self.lastMeasuredMode.removeAll()
        }
    }

    /// Clamp RPM to a sane range — guards against bad float/fpe2 decoding
    private func clampRPM(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(max(value, 0), 20000)
    }
}

/// Why fan control is not in effect yet, for the Cooling card.
enum FanControlNotice: Equatable {
    /// macOS is still releasing the fans after ChillMac asked for them. Expected for up to
    /// half a minute after launch on some Macs; commands are being retried.
    case handingOver
    /// The fans could not be taken over. Carries the helper's reason, when it gave one.
    case refused(String?)
    /// A fan would not go back to automatic after several tries.
    case releaseFailed(String?)
    /// Smart lost its CPU/GPU temperatures and handed the fans to macOS until they return.
    case sensorsUnavailable

    var isReleaseFailure: Bool {
        if case .releaseFailed = self { return true }
        return false
    }
}
