#!/bin/bash

# Serialize all access to /dev/ttyS0 across boot, stop, and watchdog runs
exec 9>/var/lock/sc200_fan.lock
flock -w 30 9 || { echo "Error: Timed out waiting for serial lock." >&2; exit 1; }

DEV="/dev/ttyS0"
TARGET_SPEED=20
MAX_TEMP_THRESHOLD=45
MAX_RPM_THRESHOLD=4000

DRY_RUN=0
ACTION="watchdog"
STATUS_OVERRIDE=""

show_help() {
    cat << USAGE
Usage: $(basename "$0") [OPTIONS]

Manage and monitor Dell Compellent SC200/SC220 fan speeds over serial (${DEV}).

Options:
  (no option)              Check enclosure/drive temperatures and fan RPM; apply set_speed ${TARGET_SPEED}
                           if max temp < ${MAX_TEMP_THRESHOLD}°C and max fan speed > ${MAX_RPM_THRESHOLD} RPM.
  --status                 Print current fan RPMs, enclosure sensors, and installed drive SES temps.
  --force                  Send set_speed ${TARGET_SPEED} immediately regardless of current RPM or temp.
  --speed <0-100>          Override the target fan speed percentage (default: ${TARGET_SPEED}).
  -n, --dry-run            Simulate serial writes without sending set_speed commands to ${DEV}.
  --status-override STR    Use a custom status string instead of querying ${DEV} (for testing).
  -h, --help               Display this help message and exit.

Status Override Format:
  STR must contain fan RPMs and temperatures separated by a pipe ('|'):
    "Fans: <rpm0> / <rpm1> / <rpm2> / <rpm3> RPM | Temps: <t0>°C / <t1>°C / <t2>°C / <t3>°C [| Drives: <d0>°C ...]"
USAGE
}

validate_speed() {
    if ! [[ "$1" =~ ^[0-9]+$ ]] || [ "$1" -lt 0 ] || [ "$1" -gt 100 ]; then
        echo "Error: --speed requires an integer between 0 and 100 (got: '$1')." >&2
        exit 1
    fi
}

check_device() {
    if [ ! -c "$DEV" ]; then
        echo "Error: ${DEV} is not a valid serial character device." >&2
        exit 1
    fi
}

get_status() {
    if [ -n "$STATUS_OVERRIDE" ]; then
        echo "$STATUS_OVERRIDE"
        return 0
    fi

    check_device
    stty -F "$DEV" 38400 raw clocal -crtscts -echo

    local out
    out=$({ (sleep 0.2; echo -e -n 'ses_page 1 512\r' > "$DEV"; sleep 0.8; echo -e -n 'ses_page 2 512\r' > "$DEV") & timeout 2.5 cat "$DEV"; } 2>/dev/null)

    echo "$out" | tr -d '\r' | awk '
    function hex2dec(s,    i, n, c) {
        s = tolower(s)
        n = 0
        for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            n = n * 16 + index("0123456789abcdef", c) - 1
        }
        return n
    }
    /ses_page 1 / { page = 1; next }
    /ses_page 2 / { page = 2; next }
    /^[0-9A-Fa-f]{8}:/ {
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^[0-9A-Fa-f]{2}$/) {
                if (page == 1) p1[c1++] = hex2dec($i)
                if (page == 2) p2[c2++] = hex2dec($i)
            }
        }
    }
    END {
        if (c1 < 12 || c2 < 12) {
            print "Error: Incomplete SES Page 1/2 response from enclosure" > "/dev/stderr"
            exit 1
        }
        num_types = p1[8]
        encl_len  = p1[11]
        td_start  = 12 + encl_len
        if (c1 < td_start + num_types * 4) {
            print "Error: Truncated SES Page 1 Type Descriptor table" > "/dev/stderr"
            exit 1
        }
        p2_cursor = 8
        fan_str = ""; temp_str = ""; drive_str = ""; installed = 0
        for (t = 0; t < num_types; t++) {
            etype  = p1[td_start + t * 4]
            ecount = p1[td_start + t * 4 + 1]
            elem_base = p2_cursor + 4
            if (p2_cursor + (1 + ecount) * 4 > c2) {
                print "Error: SES Page 2 shorter than declared in Page 1" > "/dev/stderr"
                exit 1
            }
            if (etype == 3) {
                for (k = 0; k < ecount; k++) {
                    off = elem_base + k * 4
                    rpm = (p2[off + 1] * 256 + p2[off + 2]) * 10
                    fan_str = fan_str (fan_str == "" ? "" : " / ") rpm
                }
            }
            if (etype == 4) {
                for (k = 0; k < ecount; k++) {
                    off = elem_base + k * 4
                    if (p2[off] != 5) {
                        temp = p2[off + 2] - 20
                        temp_str = temp_str (temp_str == "" ? "" : " / ") temp "°C"
                    }
                }
            }
            if (etype == 23) {
                for (k = 0; k < ecount; k++) {
                    off = elem_base + k * 4
                    raw_t = p2[off + 2]
                    if (p2[off] != 5) {
                        installed++
                        if (raw_t > 20) {
                            dtemp = raw_t - 20
                            drive_str = drive_str (drive_str == "" ? "" : " / ") "Bay" k ":" dtemp "°C"
                        }
                    }
                }
            }
            p2_cursor += (1 + ecount) * 4
        }
        if (fan_str == "" || temp_str == "") {
            print "Error: Could not locate Cooling or Temperature elements in SES layout" > "/dev/stderr"
            exit 1
        }
        if (drive_str != "") {
            printf "Fans: %s RPM | Temps: %s | Drives (%d): %s\n", fan_str, temp_str, installed, drive_str
        } else {
            printf "Fans: %s RPM | Temps: %s | Drives (%d): no SES temp\n", fan_str, temp_str, installed
        }
    }'
}

apply_quiet_speed() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[DRY RUN] Would send set_speed ${TARGET_SPEED} to ${DEV}"
        return 0
    fi
    check_device
    stty -F "$DEV" 38400 raw clocal -crtscts -echoe -echok -echoctl -echoke
    for i in 1 2 3; do
        echo -e -n "set_speed ${TARGET_SPEED}\r" > "$DEV"
        sleep 1.5
    done
}

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) show_help; exit 0 ;;
        --status) ACTION="status" ;;
        --force) ACTION="force" ;;
        -n|--dry-run) DRY_RUN=1 ;;
        --speed)
            [ -z "$2" ] && { echo "Error: --speed requires a value between 0 and 100." >&2; exit 1; }
            validate_speed "$2"; TARGET_SPEED="$2"; shift ;;
        --speed=*)
            val="${1#*=}"; validate_speed "$val"; TARGET_SPEED="$val" ;;
        --status-override)
            [ -z "$2" ] && { echo "Error: --status-override requires a string argument." >&2; exit 1; }
            STATUS_OVERRIDE="$2"; shift ;;
        --status-override=*)
            STATUS_OVERRIDE="${1#*=}" ;;
        *)
            echo "Unknown option: $1" >&2; show_help >&2; exit 1 ;;
    esac
    shift
done

case "$ACTION" in
    status) get_status; exit $? ;;
    force) echo "Forcing set_speed ${TARGET_SPEED} on ${DEV}..."; apply_quiet_speed; exit 0 ;;
esac

STATUS=$(get_status) || exit 1

MAX_RPM=$(echo "$STATUS" | awk -F'|' '{print $1}' | grep -oE '[0-9]+' | sort -nr | head -n1)
MAX_TEMP=$(echo "$STATUS" | awk -F'|' '{for (i=2; i<=NF; i++) print $i}' | grep -oE '[0-9]+°C' | grep -oE '[0-9]+' | sort -nr | head -n1)

if [ -z "$MAX_RPM" ] || [ -z "$MAX_TEMP" ]; then
    echo "Could not parse RPM/Temp from: ${STATUS}" >&2
    exit 1
fi

if [ "$MAX_TEMP" -ge "$MAX_TEMP_THRESHOLD" ]; then
    echo "Temp ${MAX_TEMP}°C >= ${MAX_TEMP_THRESHOLD}°C threshold; allowing high fan speed (${MAX_RPM} RPM)."
    exit 0
fi

if [ "$MAX_RPM" -gt "$MAX_RPM_THRESHOLD" ]; then
    echo "Fans at ${MAX_RPM} RPM (safe temp ${MAX_TEMP}°C); applying set_speed ${TARGET_SPEED}..."
    apply_quiet_speed
else
    echo "OK: Fans at ${MAX_RPM} RPM, max temp ${MAX_TEMP}°C."
fi
