# ChillMac

macOS menu bar app for system monitoring and fan control. Stay cool, stay fast.

## Architecture

Two-process architecture with privilege separation:

- **Main App** (unprivileged) — Menu bar UI, read-only SMC monitoring, SwiftUI popover with detail panels
- **Privileged Helper** (root) — Write operations to SMC (fan speed, fan mode) via XPC

The app reads SMC data directly via IOKit. Write operations go through XPC to the helper daemon which runs as root.

```
Main App (UI + read-only SMC) --XPC--> Helper Daemon (root, write SMC)
                                            |
                                      IOKit / AppleSMC
```

## Features

- **Fan Control** — Live RPM in menu bar, per-fan manual speed sliders, auto/manual toggle
- **CPU Monitor** — Real-time usage %, historical graph, top consuming apps, temperature
- **Memory Monitor** — Active/wired/compressed breakdown donut chart, pressure %, swap, top consumers
- **Battery Monitor** — Charge gauge, health %, cycle count, temperature, charging status
- **Disk Monitor** — Category breakdown (Apps/Downloads/Documents/Desktop/Other), SSD temperature
- **Temperature Sensors** — Color-coded display of all detected SMC sensors (CPU, GPU, DRAM, SSD, etc.)
- **System Info** — Machine model, chip name, RAM, macOS version

## Build System

Uses **XcodeGen** (`project.yml`) to generate `ChillMac.xcodeproj`.

```bash
# Regenerate Xcode project after changing project.yml
xcodegen generate

# Build from command line
xcodebuild -project ChillMac.xcodeproj -scheme ChillMac build

# Build signed DMG for distribution (requires .env with Apple credentials)
./scripts/build-dmg.sh
```

### Distribution (`scripts/build-dmg.sh`)

Full release pipeline that builds, signs, creates DMG, notarizes, and staples in one step.

Requires a `.env` file with `APPLE_ID`, `APPLE_APP_SPECIFIC_PASSWORD`, and `APPLE_TEAM_ID` (see `.env.example`). Also requires `create-dmg` (`brew install create-dmg`) and a Developer ID Application certificate.

Steps performed:
1. Clean build via `xcodebuild` (Release config)
2. Deep code sign inside-out (helper → frameworks → app) with hardened runtime
3. Create DMG with `create-dmg` (app icon, drag-to-Applications layout)
4. Sign the DMG
5. Notarize via `notarytool` and staple the ticket
6. Gatekeeper verification

Output: `build/ChillMac.dmg`

### Targets

| Target | Type | Bundle ID |
|--------|------|-----------|
| ChillMac | macOS app | com.idevtim.ChillMac |
| com.idevtim.ChillMac.Helper | command-line tool (daemon) | com.idevtim.ChillMac.Helper |

- Deployment target: macOS 13.0+
- Swift 5.9
- Hardened runtime enabled, sandbox disabled (required for IOKit access)
- Post-compile script copies helper into `Library/LaunchServices/`

## Project Structure

```
ChillMac/
  App/              - Entry point (main.swift), StatusBarController, DetailPanelController, AppSettings
  Views/            - SwiftUI views
    PopoverView       Main dashboard with system info cards, fans, temperatures
    FanRowView        Per-fan controls (RPM display, manual toggle, speed slider)
    TemperatureRowView  Individual temperature sensor display
    CpuDetailView     CPU detail panel (usage graph, uptime, temperature, top consumers)
    MemoryDetailView  Memory detail panel (donut chart, pressure, swap, top consumers)
    BatteryDetailView Battery detail panel (charge gauge, health, cycles, temperature)
    DiskDetailView    Disk detail panel (category donut chart, usage, SSD temperature)
  Fan/              - Data models and monitoring engines
    FanMonitor        ObservableObject polling SMC every 2s for fan + temperature data
    FanInfo           Fan data model (RPM, min/max, mode)
    TemperatureSensor Temperature sensor model
    SystemInfo        Hardware info, disk usage, uptime (polls every 30s)
    CpuInfo           CPU usage tracking with history (polls every 2s)
    MemoryInfo        Memory stats via host_statistics64 (polls every 3s)
    BatteryInfo       Battery info via IOKit/IOPowerSources (polls every 5s)
  SMC/              - IOKit bridge (SMCConnection, SMCTypes, SMCKeys)
  XPC/              - HelperConnection (client), HelperInstaller
FanControlHelper/
  main.swift        - Helper daemon entry point; installs the client signing requirement
  HelperDelegate.swift - XPC listener delegate
  HelperService.swift  - Privileged fan control operations
Shared/
  HelperProtocol.swift - XPC protocol shared between app and helper
  XPCSecurity.swift    - Code signing requirements both ends pin each other to
scripts/
  build-dmg.sh      - Release pipeline: build, sign, DMG, notarize, staple
```

## Key Patterns

- **FanMonitor** is an `ObservableObject` that polls SMC every 2 seconds
- **StatusBarController** shows fan RPM in menu bar, manages NSPopover + detail panels
- **DetailPanelController** manages floating NSPanels adjacent to the main popover
- **SMCConnection** wraps IOKit calls; uses fixed-point encoding (fpe2 for RPM, sp78 for temperature)
- **XPCSecurity** builds the code signing requirement both ends pin each other to (team derived from the running binary, with the shipped team as a floor)
- The helper's listener enforces that requirement, so XPC rejects unauthorized callers before **HelperDelegate** is consulted
- Apple Silicon uses `Ftst` (test mode) key to bypass thermalmonitord; signal handlers ensure cleanup on exit
- On M3/M4, thermalmonitord holds the fans (mode 3) and refuses mode writes (SMC result 130)
  until several seconds after `Ftst` goes 0→1 (~15 s measured on an M3 Max). Once `Ftst` is on,
  mode writes take effect at once. So the helper writes the mode directly first, unlocks only
  on refusal, reports `kFanHandoverPendingMessage` during the handover so the app retries, and
  keeps `Ftst` on for 60 s after the last fan goes auto so a quick relaunch skips the wait.
  M5 has no `Ftst` and spells the mode key `F{i}md`; `SMCConnection.fanModeKey` resolves it.
  Always check the SMC's `result` byte on writes: a refused write still returns kIOReturnSuccess.
  The reverse also bites: with `Ftst` off, writing auto to a fan thermalmonitord holds (mode 3)
  is refused with 130, though macOS already has it. So the app reads the mode back and only
  treats a refused release as a failure if the fan still reads forced (mode 1)
- `#if DEBUG` allows unsigned helper connections during development
- **Only one copy of ChillMac.app may exist on disk while testing fan control.** macOS
  launch constraints SIGKILL the bundled daemon when duplicate bundle IDs with mismatched
  signatures are present (`CODESIGNING 4, Launch Constraint Violation`), so the helper is
  registered and approved but never runs. Stale Xcode DerivedData builds are enough to
  cause it, and it looks exactly like broken fan control. Copies sharing one Developer ID
  signature have been observed to coexist safely; ad-hoc Debug builds beside a signed one
  are the dangerous case. `build-dmg.sh` warns about it;
  if the helper will not start, check `/Library/Logs/DiagnosticReports` before anything else
- Fans reset to auto on quit. The cooling mode persists: on launch Automatic and Smart reset
  the fans to auto first (Smart's curve then takes over), while Manual skips that reset and
  retakes the fans at the per-fan speeds saved in `AppSettings.manualFanTarget(for:)` once the
  helper answers (also after wake and unlock). Manual with no saved speeds falls back to Automatic
- **FanMonitor.fanSession** is bumped whenever the fans change hands: mode switch, sleep/lock
  reset, helper loss, and when Smart or a Manual restore takes the fans back. Every delayed send
  and XPC reply checks it, so nothing from an old session can force a fan after the user picked
  Automatic, or undo a takeover. Check it in any new fan callback
- Smart steers only by sensor readings still coming in (a key that misses 3 reads in a row is
  dropped) and hands the fans to macOS if CPU/GPU readings stop
- The helper releases any fans a client still held when its XPC connection drops (app crash),
  and on SIGTERM on every chip; a normal quit has already released them.
  Known gap, deferred to the next helper version bump: `setFanSpeed` records a fan as held only
  after the RPM write succeeds, so a fan forced and then refused its RPM is not released on
  disconnect. The app hands such a fan back itself when Smart's command is refused
- Detail panels (CPU, Memory, Battery, Disk) open as floating NSPanels to the left of the main popover

## UI Design

- Dark blue-green gradient background
- Card-based layout with semi-transparent rounded rectangles
- Clickable info cards with hover effects and chevron indicators
- 420x640 main popover, 370x560 detail panels
- Footer with quit button, app name, and °F/°C toggle

## No Tests

There is no test suite. Testing is done manually via the UI.
