"""Run with python3 tests/schedule.py on macOS. All OS integrations are stubbed."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
LABEL = "com.local.sun-darkmode"


def build_fixture(home):
    # Compile the production entry point with a fixed clock and no system side effects.
    code = (ROOT / "sun-darkmode.swift").read_text()
    start = code.index("private func runProcess(")
    end = code.index("// MARK: - Formatting", start)
    doubles = """
private func runProcess(executable: String, arguments: [String])
    -> (status: Int32, stdout: String, stderr: String) {
    precondition(executable == "/bin/launchctl")
    print(arguments.joined(separator: " "))
    return (0, "", "")
}
private func readDarkMode() -> Bool? { false }
private func isAutoAppearanceEnabled() -> Bool? { false }
private func setDarkMode(_ dark: Bool) -> Bool {
    print(dark ? "APPLY DARK" : "APPLY LIGHT")
    return getenv("FAIL_SWITCH") == nil
}
private func testNow() -> Date {
    ISO8601DateFormatter().date(from: ProcessInfo.processInfo.environment["TEST_NOW"]!)!
}
"""
    code = code[:start] + doubles + code[end:]
    start = code.index("private func fetchIPLocationRaw(")
    end = code.index("private func fetchCoordinatesViaIP(", start)
    ip_stub = """
private func fetchIPLocationRaw(now: Date) -> IPLocation? {
    guard let raw = getenv("TEST_IP_JSON") else { return nil }
    return parseIPWhoIsResponse(Data(String(cString: raw).utf8), now: now)
}
"""
    code = code[:start] + ip_stub + code[end:]
    fixture = home / "sun-darkmode.swift"
    fixture.write_text(code.replace("Date()", "testNow()"))
    (home / "install.sh").write_bytes((ROOT / "install.sh").read_bytes())
    stub = home / "launchctl"
    stub.write_text('#!/bin/sh\necho "$@" >> "$HOME/launchctl.log"\n')
    stub.chmod(0o755)


def test(home):
    build_fixture(home)
    env = dict(
        os.environ,
        HOME=str(home),
        TZ="UTC",
        PATH=f"{home}:/usr/bin:/bin",
        TEST_NOW="2026-12-17T12:00:00Z",
        SWIFT_MODULECACHE_PATH=str(home / "modules"),
    )
    binary = home / ".local/bin/sun-darkmode"
    config = home / ".config/sun-darkmode/config.json"
    state_dir = home / "Library/Application Support/sun-darkmode"
    state_file = state_dir / "state.json"
    plist_file = home / f"Library/LaunchAgents/{LABEL}.plist"
    target = f"gui/{os.getuid()}/{LABEL}"

    def run(*args, expect_ok=True, **overrides):
        res = subprocess.run(
            args,
            env={**env, **overrides},
            capture_output=True,
            text=True,
            timeout=90,
        )
        if expect_ok and res.returncode != 0:
            raise AssertionError(
                f"Command failed ({res.returncode}): {args}\nstdout={res.stdout}\nstderr={res.stderr}"
            )
        return res

    def check(time, expected=None, expect_ok=True, **overrides):
        res = run(binary, "--run", expect_ok=expect_ok, TEST_NOW=time, **overrides)
        applied = [line for line in res.stdout.splitlines() if line.startswith("APPLY")]
        assert applied == ([] if expected is None else ["APPLY " + expected]), res.stdout
        return res

    # 1. Fresh non-interactive install: opt-in IP defaults to false, 12 wall-clock calendar triggers.
    run("/bin/bash", home / "install.sh")
    assert json.loads(config.read_text())["auto_locate_via_ip"] is False
    job = plistlib.loads(plist_file.read_bytes())
    assert job["RunAtLoad"] is True
    assert job["ProgramArguments"] == [str(binary)]
    assert job["StartCalendarInterval"] == [{"Minute": m} for m in range(0, 60, 5)]

    # 2. London winter (2026-12-17 UTC: sunrise ~08:01, sunset ~15:52).
    settings = dict(latitude=51.5074, longitude=-0.1278, auto_locate_via_ip=False)
    config.write_text(json.dumps(settings))
    state_file.unlink(missing_ok=True)
    check("2026-12-17T12:00:00Z", "LIGHT")
    check("2026-12-17T15:50:00Z")  # still day, respects manual override
    check("2026-12-17T15:55:00Z", "DARK")  # crossed sunset
    # Manual switch at night must not be overridden across midnight.
    check("2026-12-17T23:55:00Z")
    check("2026-12-18T00:05:00Z")
    check("2026-12-18T08:05:00Z", "LIGHT")  # crossed sunrise
    check("2026-12-18T19:00:00Z", "DARK")  # missed sunset (wake catch-up)
    check("2026-12-21T19:00:00Z", "DARK")  # slept across multiple days

    # 3. --force always applies; --dry-run and --status are strictly read-only.
    assert "APPLY DARK" in run(binary, "--force", TEST_NOW="2026-12-21T19:05:00Z").stdout
    before_state = state_file.read_bytes()
    for flag in ("--dry-run", "--status"):
        out = run(binary, flag, TEST_NOW="2026-12-22T12:00:00Z").stdout
        assert "APPLY" not in out
        assert state_file.read_bytes() == before_state

    # 4. Sunset offset (-15m -> ~15:37) and failed switch does not advance state.
    settings["sunset_offset_minutes"] = -15
    config.write_text(json.dumps(settings))
    check("2026-12-17T12:00:00Z", "LIGHT")
    res = check("2026-12-17T15:40:00Z", "DARK", expect_ok=False, FAIL_SWITCH="1")
    assert res.returncode == 1
    check("2026-12-17T15:45:00Z", "DARK")  # retries and succeeds on next run

    # 5. Midnight-crossing offset: Helsinki summer +120m pushes sunset past midnight to 00:50 next day.
    settings.update(latitude=60.1699, longitude=24.9384, sunset_offset_minutes=120)
    config.write_text(json.dumps(settings))
    check("2026-06-21T21:05:00Z", "LIGHT", TZ="Europe/Helsinki")  # 00:05 local, still day
    check("2026-06-21T21:55:00Z", "DARK", TZ="Europe/Helsinki")  # 00:55 local, crossed shifted sunset

    # 6. NYC New Year & US Spring Forward DST (2026-03-08).
    settings.update(latitude=40.7128, longitude=-74.0060, sunset_offset_minutes=0)
    config.write_text(json.dumps(settings))
    ny = "America/New_York"
    check("2027-01-01T01:00:00Z", "DARK", TZ=ny)
    check("2026-03-08T03:00:00Z", "DARK", TZ=ny)
    check("2026-03-08T11:30:00Z", "LIGHT", TZ=ny)  # 07:30 EDT, past spring-forward sunrise

    # 7. Polar day keeps a single cycle key without re-triggering daily.
    settings.update(latitude=85.0, longitude=0.0, sunset_offset_minutes=0)
    config.write_text(json.dumps(settings))
    check("2026-06-22T12:00:00Z", "LIGHT")
    check("2026-06-23T12:00:00Z")

    # 8. Opt-in IP lookup: VPN mismatch skipped, valid HTTPS ipwho.is cached, travel TZ triggers refresh.
    settings.update(latitude=None, longitude=None, auto_locate_via_ip=True)
    config.write_text(json.dumps(settings))
    state_file.unlink(missing_ok=True)
    vpn_ny_json = json.dumps(
        {
            "success": True,
            "latitude": 40.7128,
            "longitude": -74.0060,
            "city": "New York",
            "country": "United States",
            "timezone": {"id": "America/New_York", "offset": -18000, "utc": "-05:00"},
        }
    )
    london_json = json.dumps(
        {
            "success": True,
            "latitude": 51.5074,
            "longitude": -0.1278,
            "city": "London",
            "country": "United Kingdom",
            "timezone": {"id": "Europe/London", "offset": 0, "utc": "+00:00"},
        }
    )
    # Mac in Europe/London, IP reports New York -> VPN skipped.
    check("2026-12-17T12:00:00Z", "LIGHT", TZ="Europe/London", TEST_IP_JSON=vpn_ny_json)
    st = json.loads(state_file.read_text())
    assert st["ip_last_status"] == "vpn_skipped" and "ip_latitude" not in st
    # After 1h cooldown, valid London IP succeeds and caches city name.
    check("2026-12-17T13:05:00Z", TZ="Europe/London", TEST_IP_JSON=london_json)
    st = json.loads(state_file.read_text())
    assert st["ip_last_status"] == "ok" and st["ip_location_name"] == "London, United Kingdom"
    # Travel to America/New_York -> triggers immediate IP refresh despite <24h elapsed.
    check("2026-12-17T14:00:00Z", TZ="America/New_York", TEST_IP_JSON=vpn_ny_json)
    st = json.loads(state_file.read_text())
    assert st["ip_location_name"] == "New York, United States" and st["time_zone"] == "America/New_York"

    # 9. Re-install preserves config.json; --uninstall and uninstall.sh wipe everything cleanly.
    run("/bin/bash", home / "install.sh")
    assert json.loads(config.read_text()) == settings
    out = run(binary, "--uninstall").stdout
    assert f"bootout {target}" in out
    assert "System Settings -> Appearance and select Auto" in out
    assert not any(p.exists() for p in (plist_file, binary, config, state_dir))

    run("/bin/bash", home / "install.sh")
    out = run("/bin/bash", ROOT / "uninstall.sh").stdout
    assert "System Settings -> Appearance and select Auto" in out
    assert not any(p.exists() for p in (plist_file, binary, config, state_dir))


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        test(Path(directory))
    print("All schedule tests passed")
