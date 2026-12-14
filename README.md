# md1200-sc200-fan

Automated fan speed management and thermal monitoring for **Dell Compellent SC200 / SC220** and **Dell PowerVault MD1200 / MD1220** SAS disk enclosures over RS-232 serial.

## Features

- **Zero External Dependencies:** Written in pure Bash and `awk` (`stty`, `timeout`, `flock`)—no Python or third-party packages required.
- **Dynamic SES Layout Discovery:** Automatically queries SES Page `0x01` (Configuration) and SES Page `0x02` (Enclosure Status) to calculate element byte offsets at runtime across 12-bay (`SC200` / `MD1200`) and 24-bay (`SC220` / `MD1220`) enclosures.
- **Thermal Safeguard:** Checks all enclosure temperature sensors and reported drive SES temperatures before lowering fan speed. If any sensor reaches `45°C` (`MAX_TEMP_THRESHOLD`), the script leaves the fans at high speed.
- **Dual-EMM Multipath Protection:** Includes a systemd watchdog timer (`sc200-watchdog.timer`) that polls every 2 minutes and re-applies the target fan speed whenever a secondary EMM overrides the quiet profile.
- **Race-Free Serial Locking:** Uses `flock` (`/var/lock/sc200_fan.lock`) so boot, stop, manual, and watchdog invocations never collide on `/dev/ttyS0`.

## Hardware & Serial Requirements

- **Serial Cable:** Dell 3.5mm TRS to DB9 serial service cable (often sold as a Dell Compellent / PowerVault password-reset cable) connected to the Enclosure Management Module (EMM).
- **Serial Settings:** `38400` baud, `8N1`, no hardware/software flow control.
- **BIOS Tip (Onboard DB9):** If using an onboard motherboard DB9 port (`/dev/ttyS0`), ensure BIOS Serial Console Redirection is disabled (or set to **OnNoConRedir** / **COM1**) so Linux `getty` or BIOS redirection does not interfere with serial commands.

## Installation

1. **Copy the script and systemd units into place:**

   ```bash
   cp sc200_fan.sh /root/sc200_fan.sh
   chmod +x /root/sc200_fan.sh

   cp sc200.service sc200-watchdog.service sc200-watchdog.timer /etc/systemd/system/
   ```

2. **Configure your serial port and thresholds (optional):**

   Edit the top of `/root/sc200_fan.sh` if your serial adapter uses a different device node (such as `/dev/ttyUSB0`) or if you prefer different thresholds:

   ```bash
   DEV="/dev/ttyS0"
   TARGET_SPEED=20
   MAX_TEMP_THRESHOLD=45
   MAX_RPM_THRESHOLD=4000
   ```

3. **Enable and start the systemd units:**

   ```bash
   systemctl daemon-reload
   systemctl enable --now sc200.service sc200-watchdog.timer
   ```

## Usage

```text
Usage: sc200_fan.sh [OPTIONS]

Options:
  (no option)              Check enclosure/drive temperatures and fan RPM; apply set_speed 20
                           if max temp < 45°C and max fan speed > 4000 RPM.
  --status                 Print current fan RPMs, enclosure sensors, and installed drive SES temps.
  --force                  Send set_speed 20 immediately regardless of current RPM or temp.
  --speed <0-100>          Override the target fan speed percentage (default: 20).
  -n, --dry-run            Simulate serial writes without sending set_speed commands to /dev/ttyS0.
  --status-override STR    Use a custom status string instead of querying /dev/ttyS0 (for testing).
  -h, --help               Display this help message and exit.
```

### Examples

- **Check live fan speeds, enclosure temperatures, and drive telemetry:**

  ```bash
  /root/sc200_fan.sh --status
  # Example output:
  # Fans: 3530 / 3480 / 3480 / 3550 RPM | Temps: 31°C / 32°C / 28°C / 27°C | Drives (6): no SES temp
  ```

- **Immediately force fans to 25%:**

  ```bash
  /root/sc200_fan.sh --force --speed 25
  ```

- **Test watchdog thermal override logic without touching hardware:**

  ```bash
  /root/sc200_fan.sh --dry-run --status-override "Fans: 8500 / 8400 / 8450 / 8500 RPM | Temps: 31°C / 46°C / 28°C / 26°C"
  ```

## Systemd Lifecycle Behavior

- **`sc200.service`:** Runs `/root/sc200_fan.sh` once on startup (`multi-user.target`) and remains `active (exited)` (`RemainAfterExit=true`).
- **`sc200-watchdog.timer`:** Bound to `sc200.service` via `BindsTo=sc200.service` and `WantedBy=sc200.service`.
  - Starting `sc200.service` automatically starts the 2-minute watchdog timer.
  - Stopping `sc200.service` automatically stops the watchdog timer.
- **Optional Shutdown Fan Restore:** Uncomment `ExecStop=/root/sc200_fan.sh --force --speed 50` in `/etc/systemd/system/sc200.service` if you want the enclosure fans restored to 50% whenever `sc200.service` stops or the host shuts down.

## License

Licensed under the [Apache License, Version 2.0](https://apache.org).
