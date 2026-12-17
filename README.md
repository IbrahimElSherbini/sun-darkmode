# sun-darkmode

Switches macOS Dark Mode on at local sunset and off at local sunrise, independently of Night Shift.

On macOS, setting a custom Night Shift schedule (like 9:00 PM for bedtime) forces built-in Auto appearance to follow Night Shift instead of the sun, and requires Location Services. `sun-darkmode` handles Dark Mode on its own using offline NOAA solar math and a lightweight `launchd` schedule, leaving your Night Shift schedule untouched.

Single Swift file, zero dependencies, zero idle RAM, no menu bar or Dock icon, and no log files. Works on Apple Silicon and Intel Macs (macOS 12+).

## Install

Requires Apple's Command Line Tools (`xcode-select --install`). No `sudo` or admin password is needed.

Open **Terminal** (`⌘ + Space`, type `Terminal`, press Enter), clone the repo, and run the installer:

```bash
git clone https://github.com/IbrahimElSherbini/sun-darkmode.git
cd sun-darkmode
./install.sh
```

Or use the quick 1-line install (no `git` needed):

```bash
curl -fsSL https://raw.githubusercontent.com/IbrahimElSherbini/sun-darkmode/main/install.sh | bash
```

The installer compiles `sun-darkmode.swift` locally (~2 seconds, avoiding Gatekeeper unsigned-binary prompts), asks on a fresh install whether you want daily HTTPS city auto-detection (or to stay 100% offline with manual coordinates / timezone estimate), sets up the background schedule, and offers to add `~/.local/bin` to your shell `PATH` so you can run `sun-darkmode` directly.

One normal macOS prompt to expect: macOS will show a one-time **"Background Items Added"** notification. Leave it enabled in **System Settings → General → Login Items & Extensions**.

To upgrade later, just re-run the install command. Your existing `config.json` is kept intact.

## Usage

Run `sun-darkmode` in Terminal (or `~/.local/bin/sun-darkmode` if you skipped adding it to `PATH`) to open the interactive control panel:

```text
  sun-darkmode v1.0.0
  --------------------------------------------------------
  Location   New York, United States (40.71, -74.01)
  Sunrise    7:14 AM  (no offset)
  Sunset     4:30 PM  ->  4:15 PM  (-15 min)
  Next       Light Mode in 6h 55m (at 7:14 AM)
  Mac now    Dark Mode (solar period: night)
  Schedule   Active (every 5 min + on wake)

    Sunrise offset    [ - ]     0m     [ + ]
  > Sunset offset     [ - ]   -15m     [ + ]  [ 0 ]
    Auto-locate (IP)  [ ON  ]
    Refresh location  Update city via IP right now
    Sync Mac now      Apply Dark Mode right now
    Uninstall         Remove sun-darkmode completely
    Done              Exit menu (changes auto-save)

  Click buttons or use arrows + Enter (0 resets offset, q quits)
```

Click `[ - ]` / `[ + ]` or use arrow keys to shift sunrise/sunset in 5-minute steps with live preview, press `0` (or click `[ 0 ]`) to reset an offset, refresh your city after traveling, or toggle IP auto-locate off. Changes save automatically.

### CLI flags

| Command | Action |
| :--- | :--- |
| `sun-darkmode` | Open the interactive menu in Terminal (runs silent check in background) |
| `sun-darkmode --run` | Run one solar check without opening the menu (for scripts) |
| `sun-darkmode --status` | Print location, sunrise/sunset, next switch countdown, and current state |
| `sun-darkmode --dry-run` | Print what would happen without changing appearance or state |
| `sun-darkmode --force` | Force macOS appearance to match the current solar period now |
| `sun-darkmode --uninstall` | Unload the schedule and delete all installed files |
| `sun-darkmode --version` | Print version |
| `sun-darkmode --help` | Print usage |

## Configuration

Most people won't need to edit config files directly, since offsets and auto-location are editable in the menu. If you want to pin fixed coordinates and run 100% offline with zero network requests, edit `~/.config/sun-darkmode/config.json`:

```json
{
  "latitude": 40.7128,
  "longitude": -74.0060,
  "auto_locate_via_ip": false,
  "sunrise_offset_minutes": 0,
  "sunset_offset_minutes": -15
}
```

## How it works

- **Scheduling:** Runs via a `launchd` LaunchAgent using wall-clock `StartCalendarInterval` (`:00, :05, :10, ... :55`) plus `RunAtLoad`. Transitions happen within 0-5 minutes while awake, and immediately on wake if your MacBook slept across sunrise or sunset. Each run takes ~10ms and exits, using 0 MB RAM between checks.
- **Manual overrides:** Stores the last applied solar cycle (`date` + `day`/`night`) in `state.json`. If you manually toggle Light or Dark Mode, `sun-darkmode` leaves it alone until the next real sunrise or sunset (resetting cleanly the next morning if your Mac slept all night, without falsely resetting at midnight).
- **Location & privacy:** Opt-in during install (and toggleable anytime in the menu). When `auto_locate_via_ip` is enabled, approximate coordinates and city name are fetched over HTTPS at most once every 24 hours from `https://ipapi.co/json/` (falling back to `https://ipwho.is/`) with a 3-second timeout, and cached in `state.json` without touching `config.json`. Results whose time zone differs from your Mac's clock by more than 1 hour (such as a cross-region VPN) are ignored. Failed checks retry after 15 minutes, time-zone changes refresh automatically, and offline runs without saved coordinates fall back to an approximate time-zone estimate.
- **Appearance switching:** Dynamically loads `SkyLight.framework` (`SLSSetAppearanceThemeLegacy` / `SLSSetAppearanceThemeSwitchesAutomatically`) to toggle Dark Mode in-process and turn off macOS Auto appearance without AppleScript *System Events* permission popups. Falls back automatically to `/usr/bin/osascript` if those symbols are ever unavailable.

### Files on disk

- `~/.local/bin/sun-darkmode` (compiled binary)
- `~/Library/LaunchAgents/com.local.sun-darkmode.plist` (background schedule)
- `~/.config/sun-darkmode/config.json` (your settings)
- `~/Library/Application Support/sun-darkmode/state.json` (cached state & IP location)

## Uninstall

Pick **Uninstall** inside `sun-darkmode`, run `./uninstall.sh`, or run:

```bash
~/.local/bin/sun-darkmode --uninstall
```

This unloads the LaunchAgent and removes all four files above cleanly. Night Shift settings are never touched.

To return to Apple's automatic appearance schedule, go to **System Settings → Appearance** and select **Auto**.

## License

MIT - see [LICENSE](LICENSE).
