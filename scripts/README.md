# Scripts Directory

All business logic scripts for the SimGolf facility management system.

## Directory Structure

```
scripts/
├── monitoring/          # System status and health monitoring
├── course-sync/         # Golf course synchronization from network share
├── gspro-settings/      # GSPro configuration backup/restore
├── gspro-automation/    # AutoHotkey automation for GSPro startup and management
├── popup/               # Booking information popup dialogs
└── assets/              # Executables and binary assets
```

## Script Categories

### Monitoring (`monitoring/`)

**check-status.ps1**
- Monitors disk space on C: and D: drives
- Sends status updates to central API endpoint
- Runs continuously (60-second intervals)
- Configuration: `statusMonitorUrl`, `statusMonitorIntervalSeconds` in config
- Should be started by the supervisor as a background process

### Course Synchronization (`course-sync/`)

**sync-courses2.ps1**

Syncs courses to the bay, driven by the course policy web app (`gspro-courses`, where courses are tagged
skip / download worthy / favorite).

- Fetches the policy from `coursePolicyUrl` with the bearer token in `coursePolicyTokenFile`
- **Removes** every local course folder the policy lists as `skip`
- **Copies** every folder the policy lists as `download`: all manifest courses that are not skip, plus folders
  outside the manifest that were set to *Distribute* in the web app
- Leaves every other folder alone, on the server and on the bay: not copied, not removed
- Reports the download server's folder list to the web app on each run (also in a dry run), so folders outside the
  manifest show up in its **Server folders** tab. `-NoReport` turns that off
- Fails closed: no policy, an invalid policy or an unreachable download server aborts before the disk is touched
- Copies through a staging directory and moves files into place, as before
- Removes skip courses **before** copying, so the freed space is available
- Copies one course at a time in priority order: favorites, then other wanted courses, then courses not yet tagged
- Keeps `courseSyncMinFreeGB` (default 5) free on the courses drive. A course that does not fit is left out and
  listed; once a wanted course is left out, untagged courses are not copied either. The run then exits with code 2

```powershell
.\sync-courses2.ps1 -DryRun             # show what would be removed and copied
.\sync-courses2.ps1                     # sync
.\sync-courses2.ps1 -AllowMassDelete    # first sync of a bay: allow more than courseSyncMaxDelete removals
.\sync-courses2.ps1 -NoDelete           # copy only
```

Exit codes: `0` ok, `1` aborted before any change, `2` finished with errors or with courses left out for lack of space. Each run is appended to
`<logPath>\course-sync-<yyyy-MM>.log`.

Configuration (`config/shared.json`, per-bay overrides in `config/bays.json`):
`courseSyncSource`, `courseSyncDestination`, `courseSyncStagingPath`, `coursePolicyUrl`,
`coursePolicyTokenFile`, `courseSyncMaxDelete`, `courseSyncMinFreeGB`.

**report-course-inventory.ps1**

Posts the names of the course folders on the download server to the web app. Sends names only and changes nothing
on disk. Schedule it on the download server (SIG-DOWNLOAD); it needs no other file from this repo:

```powershell
.\report-course-inventory.ps1 -Path D:\path\to\sgt `
    -Url https://app.swedenindoorgolf.se/gspro-courses/api/v1/inventory `
    -TokenFile C:\SimGolf\course-policy-token.txt
```

In the web app, each folder the manifest lacks is then set to *Distribute* (own courses, GSPro's own courses),
*Block* (takedowns: removed from bays) or left undecided (not copied, not removed).

Per-bay setup: put the policy token (`GSPRO_POLICY_TOKEN` of the web app) in
`C:\SimGolf\course-policy-token.txt`. It is a secret and stays out of the repo.

### GSPro Settings Management (`gspro-settings/`)

**preserve-settings.bat**
- Backs up GSPro configuration files before they get overwritten
- Creates .orig copies of:
  - `dpsV2x3.gss` (display settings)
  - `Settings.vgs` (game settings)
- Run this manually before making risky changes

**copy_gspro_settings.bat**
- Restores GSPro settings from backed-up .orig files
- Called automatically during GSPro startup (see automation scripts)
- Ensures consistent settings across restarts
- Location: `%USERPROFILE%\AppData\LocalLow\GSPro\GSPro`

### GSPro Automation (`gspro-automation/`)

AutoHotkey scripts for automated GSPro startup and window management:

**GS Pro startup-gamechanger_lampor.ahk** (Primary startup script)
- Main startup sequence for GSPro
- Dependencies:
  - `copy_gspro_settings.bat` (from gspro-settings/)
  - `gs-checker.exe` (from assets/)
  - `start-overlay.bat` (same directory)
- Startup sequence:
  1. Restore GSPro settings (calls `C:\start\copy_gspro_settings.bat`)
  2. Launch GSPro via `C:\GSProV1\GSPLauncher.exe`
  3. Wait for GSPro windows to appear
  4. Click "Open Visual Data" in Foresight window (x1080, y190)
  5. Delete old log files (`application_log.txt`, `error_log.txt`)
  6. Start `gs-checker.exe --mode Prod` (bay status checker)
  7. Start overlay via `start-overlay.bat`
  8. Manage window z-order (GSPro on top, Foresight behind)
  9. Monitor for GSPro closure, then clean up overlays and kill gs-checker
- Note: `repair-connector.ahk` is commented out but available if needed

**start-overlay.bat**
- Launches two OnTopReplica windows for displaying game info
- Window 1: Advanced stats (430x? at position 1500,850)
- Window 2: Foresight data region (255x60 cropped to 150x? at position 483,0)
- Required by: lampor startup script, repair-connector
- Dependency: OnTopReplica must be installed at `C:\Program Files (x86)\OnTopReplica\OnTopReplica`

**start-overlay.ahk**
- Closes any existing OnTopReplica windows (cleanup)
- Then calls `start-overlay.bat`
- Used for restarting overlays if they get messed up

**repair-connector.ahk** (Auto-restart connector - currently not used)
- Monitors GSPro connector window continuously
- If "GSPro x Foresight" window disappears (connection lost):
  - Wait to confirm it's really gone
  - Restart `C:\GSProV1\Core\GSPC\GSPconnect.exe`
  - Wait for reconnection
  - Click "Open Visual Data" (x1059, y182)
  - Restart overlay via `start-overlay.bat`
- Continues monitoring until GSPro closes
- Currently commented out in lampor script but available for unattended operation
- Essential if you have connection stability issues

**gspro-user.ahk**
- AutoHotkey v1 script that reads Player Name, looks up the player's SGT UID, and fills it into GSPro
- Uses fullscreen screen coordinates for GSPro v4: Player Name `(1513, 354)`, SGT UID `(1508, 464)`
- Activates GSPro and waits for focus before clicking
- If the SGT shortcut runs a compiled `sgt.exe`, that executable must also be rebuilt/replaced for source changes to take effect

**open-data.ahk**
- Opens data folder for quick access/debugging
- Utility script for future robustness work
- Details: TBD

### Popup System (`popup/`)

Booking information display system:

**Booking overlay (WebView2)**
- Driven by `scripts/gspro-automation/gspro-start-v2.ahk` via `OverlayManager`
- Polls `GET /bookings/matchi-courts/{matchiCourtId}/show-message?debug=1` every 60s
- Renders HTML from `scripts/overlay/pages/booking.html`
- Suppressed during startup, help overlay, and recovery to avoid conflicts

**show-popup-alt.ahk**
- Alternative popup display method

**popup.png, sim-golf2-popup.png**
- Default placeholder images if download fails

### Assets (`assets/`)

Binary executables and resources - icons and other small assets only.

**sgt.ico**
- Icon for SGT application

### Executables (NOT in Repository)

The following executables are deployed separately (too large for GitHub):

**gs-checker.exe** (C# application)
- **Location:** `C:\start\gs-checker.exe` on each bay
- **Purpose:** Bay status checker application written in C#
- **Usage:** Started by lampor startup script with `--mode Prod` flag
- **Logs:** `C:\start\application_log.txt` and `error_log.txt`
- **Lifecycle:** Runs in background, killed automatically when GSPro closes
- **Deployment:**
  - Copy from existing bay or rebuild from source
  - Requires .NET runtime (use `install/install-dotnet-runtime.ps1`)
  - NOT in git (too large when self-contained)

**sgt.exe** (AutoHotkey application)
- **Location:** `C:\start\sgt.exe` on each bay
- **Purpose:** TBD (SimGolf Tool?)
- **Note:** Compiled AHK .exe files are portable across Windows machines

## Configuration Usage

All scripts should use the centralized config system:

```powershell
# In your PowerShell scripts:
. "$PSScriptRoot\..\lib\Config.ps1"
$config = Get-SimGolfConfig

# Access settings:
$gsproPath = $config.gsproLauncherPath
$courseSyncSource = $config.courseSyncSource
$statusUrl = $config.statusMonitorUrl
$logicalBay = $config.logicalBay
```

For batch files and AutoHotkey scripts:
- Currently use hardcoded paths like `C:\GSProV1\`, `C:\start\`
- Future enhancement: Add PowerShell wrapper to read JSON config and pass to scripts
- Or generate bay-specific scripts from templates during deployment

## Deployment Notes

### License Files
GSPro license file (`gsp.lic`) should be deployed separately:
- Not in version control (excluded in .gitignore)
- Deploy manually to each bay
- Location: TBD (check GSPro documentation)

### Per-Bay Customization
Scripts can be customized per-bay using `config/bays.json`:
- Matchi court IDs for booking overlay
- Different network drive letters
- Different sync intervals
- Bay-specific settings and hardware flags

### Startup Integration
The supervisor (`install/supervisor.ps1`) should start background processes:
- **monitoring/check-status.ps1** - Continuous disk space monitoring
- **Course sync** - Run on-demand or scheduled (not continuous)
- **GSPro automation** - Started manually or via Windows startup (AutoHotkey)
  - Set `GS Pro startup-gamechanger_lampor.ahk` to run at Windows login
  - Or create shortcut in Startup folder

### Required Manual Setup
These items must be deployed/configured manually on each bay:

1. **GSPro License** (`gsp.lic`) - Not in version control
2. **OnTopReplica** - Install to `C:\Program Files (x86)\OnTopReplica\`
3. **AutoHotkey** - Required to run .ahk scripts (or compile to .exe)
4. **Network Share Access** - Ensure bay can reach `\\SIGBAY1\sig\gspro-prefetcher\sgt`
5. **Windows Startup** - Configure lampor script to run at login

## Script Dependencies Summary

**lampor startup script depends on:**
- `copy_gspro_settings.bat` → needs `.orig` backup files
- `gs-checker.exe` → standalone executable
- `start-overlay.bat` → needs OnTopReplica installed
- GSPro installed at `C:\GSProV1\`

**Course sync depends on:**
- Network share accessible at `\\SIGBAY1\sig\gspro-prefetcher\sgt`
- Local directories: `C:\Courses`, `C:\course_staging`

**Status monitoring depends on:**
- API endpoint: `https://app.swedenindoorgolf.se/sig-status/status`
- Writable log directory: `C:\start\logs\`

## TODO

- [ ] Document exact purpose of sgt.exe
- [ ] Document gspro-user.ahk functionality in detail
- [ ] Document open-data.ahk functionality when implemented
- [ ] Test course sync with new config system (refactor hardcoded paths)
- [ ] Create PowerShell wrapper to bridge AHK with JSON config (optional)
- [ ] Document GSPro license file deployment location and process
- [ ] Consider uncommenting repair-connector.ahk if connection stability is an issue
