#!/bin/bash
# Entrypoint for the UberSDR radiod container.
#
# Responsibilities, in order:
#   0. Refuse a CPU without AVX2 on amd64
#   1. Seed the persistent config volume from the packaged template on first run
#   2. Migrate any legacy config in that volume to current ka9q-radio syntax
#   3. Load FX3 firmware into an unprogrammed RX888
#   4. Enable multicast on the container's interfaces
#   5. Signal UberSDR that radiod has (re)started
#   6. Start the background helpers UberSDR's admin panel reads
#   7. exec radiod as PID 1
set -e

CONFIG_DIR=/etc/ka9q-radio
DEFAULT_CONFIG="$CONFIG_DIR/radiod@ubersdr.conf"
TEMPLATE_DIR=/usr/local/share/ka9q-radio/ubersdr
TRIGGER_DIR=/var/run/restart-trigger
RX888_BOOT=/usr/local/sbin/rx888_boot
RX888_BOOTFILE_CONF=/etc/radio/rx888_bootfile.conf
RX888_SETTLE_SECONDS=10

# ---------------------------------------------------------------------------
# 0. The amd64 image is built for x86-64-v3 (AVX2, FMA): on a CPU without AVX2
#    radiod would die at once with an illegal instruction. Say so instead, and
#    stay up without radiod (the health check reports it) rather than restarting
#    in a loop.
# ---------------------------------------------------------------------------
if [ "$(uname -m)" = x86_64 ] && ! grep -qw avx2 /proc/cpuinfo; then
    echo "ERROR: this ka9q-radio image needs a CPU with AVX2 (x86-64-v3)." >&2
    echo "       This CPU ($(sed -n 's/^model name[^:]*: //p' /proc/cpuinfo | head -1)) has no AVX2: radiod cannot run on it." >&2
    exec sleep infinity
fi

# ---------------------------------------------------------------------------
# 1. Initialise the config volume from templates if it is empty
#
# The template follows the front end, which the installer chooses once:
#   RADIOD_FRONTEND  rx888 (the default), hl2 or web888
#   HL2_ADDRESS      with hl2: the radio's address, written into [hl2]
#   WEB888_ADDRESS   with web888: its address, written into [web888] (without it,
#                    169.254.88.88, which it gives itself with no DHCP server)
# They are read only here, when the volume is empty: an existing config is
# never replaced, so changing them later has no effect.
# ---------------------------------------------------------------------------
if [ ! -f "$DEFAULT_CONFIG" ]; then
    FRONTEND=$(echo "${RADIOD_FRONTEND:-rx888}" | tr '[:upper:]' '[:lower:]')
    case "$FRONTEND" in
        rx888) TEMPLATE="$TEMPLATE_DIR/radiod@ubersdr.conf" ;;
        hl2)   TEMPLATE="$TEMPLATE_DIR/radiod@ubersdr-hl2.conf" ;;
        web888) TEMPLATE="$TEMPLATE_DIR/radiod@ubersdr-web888.conf" ;;
        *)     echo "ERROR: RADIOD_FRONTEND=$RADIOD_FRONTEND: expected rx888, hl2 or web888. Nothing was written." >&2
               exit 1 ;;
    esac
    if [ -n "${HL2_ADDRESS:-}" ] && [ "$FRONTEND" = hl2 ] && \
       ! echo "$HL2_ADDRESS" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9.:-]*$'; then
        echo "ERROR: HL2_ADDRESS=$HL2_ADDRESS is not an address or host name. Nothing was written." >&2
        exit 1
    fi
    if [ -n "${WEB888_ADDRESS:-}" ] && [ "$FRONTEND" = web888 ] && \
       ! echo "$WEB888_ADDRESS" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9.-]*$'; then
        echo "ERROR: WEB888_ADDRESS=$WEB888_ADDRESS is not an address or host name. Nothing was written." >&2
        exit 1
    fi
    echo "Initializing config directory from templates ($FRONTEND)..."
    mkdir -p "$CONFIG_DIR/examples"
    cp -r /usr/local/share/ka9q-radio/examples/* "$CONFIG_DIR/examples/" 2>/dev/null || true
    cp "$TEMPLATE" "$DEFAULT_CONFIG.new"
    if [ "$FRONTEND" = hl2 ] && [ -n "${HL2_ADDRESS:-}" ]; then
        sed -i "s|^#address = [^ ]*|address = $HL2_ADDRESS|" "$DEFAULT_CONFIG.new"
        echo "HL2 address $HL2_ADDRESS"
    fi
    if [ "$FRONTEND" = web888 ] && [ -n "${WEB888_ADDRESS:-}" ]; then
        sed -i "s|^address = .*|address = $WEB888_ADDRESS|" "$DEFAULT_CONFIG.new"
        echo "Web-888 address $WEB888_ADDRESS"
    fi
    mv "$DEFAULT_CONFIG.new" "$DEFAULT_CONFIG"
    echo "Config directory initialized with the $FRONTEND ubersdr configuration"
else
    echo "Using existing configuration from persistent volume"
fi

# ---------------------------------------------------------------------------
# 2. Config migration for current ka9q-radio.
#
# Rewrites values inside the .conf file only -- radiod itself is stock upstream.
# This runs on every start because /etc/ka9q-radio is a persistent volume: it is
# seeded from the template once and then never updated, so a deployment created
# before these changes still holds the old syntax and no user can be expected to
# know it moved.
#
#   blocktime  Changed from milliseconds to seconds.  A legacy "blocktime = 20"
#              reads as 20 SECONDS and asks for a ~1.3-billion-sample FFT block
#              at 64.8 Msps.  Any value >= 1 is therefore milliseconds and is
#              divided by 1000.  Idempotent: legal second-values (0.0025-0.12)
#              are < 1 and left alone, so re-running never re-scales.
#
#   calibrate  Removed from the rx888 driver, which now takes the corrected
#              reference frequency directly.  Converted, not deleted: a receiver
#              that has been calibrated holds a real value here.
#                  reference = 27e6 * (1 + calibrate)
#              Skipped with a warning if the config already sets 'reference',
#              since then the 27 MHz nominal assumption does not hold.
# ---------------------------------------------------------------------------
migrate_conf() {
    conf="$1"
    [ -f "$conf" ] || return 0
    tmp="${conf}.migrate.$$"

    has_ref=$(grep -cE '^[ \t]*reference[ \t]*=' "$conf" || true)

    awk -v has_ref="$has_ref" '
    /^[ \t]*blocktime[ \t]*=/ {
        line = $0; cmt = ""
        if (match(line, /[#;].*$/)) {
            cmt  = substr(line, RSTART)
            line = substr(line, 1, RSTART - 1)
        }
        val = substr(line, index(line, "=") + 1)
        gsub(/[ \t]/, "", val)
        if (val + 0 >= 1) {
            new = (val + 0) / 1000
            printf "blocktime = %g%s\n", new, (cmt == "" ? "" : "  " cmt)
            printf "  blocktime: %s ms -> %g s\n", val, new > "/dev/stderr"
            next
        }
    }
    /^[ \t]*calibrate[ \t]*=/ {
        line = $0
        if (match(line, /[#;].*$/)) line = substr(line, 1, RSTART - 1)
        val = substr(line, index(line, "=") + 1)
        gsub(/[ \t]/, "", val)
        if (has_ref + 0 > 0) {
            print $0
            print "  calibrate: NOT converted - config already sets reference; fix by hand" > "/dev/stderr"
            next
        }
        newref = 27000000 * (1 + (val + 0))
        printf "# migrated to reference for current ka9q-radio: %s\n", $0
        printf "reference = %.3f\n", newref
        printf "  calibrate %s -> reference %.3f Hz\n", val, newref > "/dev/stderr"
        next
    }
    { print }
    ' "$conf" > "$tmp" || { rm -f "$tmp"; return 0; }

    if cmp -s "$conf" "$tmp"; then
        rm -f "$tmp"
        return 0
    fi

    echo "MIGRATION: updating $conf for current ka9q-radio"
    [ -f "${conf}.pre-upstream" ] || cp "$conf" "${conf}.pre-upstream"
    # Copy contents rather than mv, to keep the inode intact for bind mounts
    cat "$tmp" > "$conf"
    rm -f "$tmp"
    echo "MIGRATION: original saved as ${conf}.pre-upstream"
}

# radiod's config path arrives as an argument (see CMD); migrate any that exist
for arg in "$@"; do
    case "$arg" in
        -*) continue ;;
        *)  migrate_conf "$arg" ;;
    esac
done

# ---------------------------------------------------------------------------
# 3. RX888 FX3 firmware
#
# Upstream moved firmware loading out of radiod and into the separate
# rx888_boot daemon, started by a udev rule (rules/70-rx888-boot.rules) and a
# systemd unit (service/rx888_boot.service).  radiod's "firmware" key now
# defaults to empty and its device scan matches only the *programmed* product
# id 0x00f1, so an unprogrammed RX888 at 0x04b4:0x00f3 is ignored outright:
#
#     Error or device could not be found
#     rx888_usb_init() failed
#
# This image has neither udev nor systemd -- the Dockerfile deliberately skips
# both -- so nothing would ever program the device.  Run the loader ourselves,
# with the same firmware the unit would use, then wait for the device to come
# back at 0x00f1 before starting radiod: rx888_boot's own sleep(1) is not
# always enough, notably on a Pi 5 whose RP1 controller re-enumerates slower
# than a Pi 4's.
#
# A no-op with any other front end, or on a restart where the RX888 is already
# programmed: rx888_boot finds no 0x00f3 device, prints nothing, and the wait
# below is skipped.
# ---------------------------------------------------------------------------

# Is a 04b4:<pid> device currently on the bus?  Returns 2, distinctly from a
# plain "no", when sysfs is not readable and the question cannot be answered.
usb_present() {
    pid="$1"
    [ -d /sys/bus/usb/devices ] || return 2
    for idproduct in /sys/bus/usb/devices/*/idProduct; do
        [ -e "$idproduct" ] || return 2   # glob did not expand: nothing enumerated
        [ "$(cat "$idproduct" 2>/dev/null)" = "$pid" ] || continue
        [ "$(cat "${idproduct%/*}/idVendor" 2>/dev/null)" = "04b4" ] && return 0
    done
    return 1
}

if [ -x "$RX888_BOOT" ]; then
    # Upstream's own unit reads the image name from this file, so the choice
    # stays in one place and an operator can change it without editing here.
    FIRMWARE=""
    # shellcheck source=/dev/null
    [ -f "$RX888_BOOTFILE_CONF" ] && . "$RX888_BOOTFILE_CONF"

    echo "Checking for an unprogrammed RX888..."
    # rx888_boot exits 0 whether or not it found anything, so read what it says.
    boot_output=$("$RX888_BOOT" ${FIRMWARE:+"$FIRMWARE"} 2>&1) || true
    [ -n "$boot_output" ] && echo "$boot_output"

    case "$boot_output" in
    *"rx888 loaded"*)
        # Programmed just now: the device drops off the bus and comes back as
        # 0x00f1 with a new address.  Poll for it rather than guessing a delay.
        echo "Waiting up to ${RX888_SETTLE_SECONDS}s for the RX888 to re-enumerate..."
        waited=0
        settled=no
        while [ "$waited" -lt "$RX888_SETTLE_SECONDS" ]; do
            present=0
            usb_present 00f1 || present=$?
            case "$present" in
                0) settled=yes; break ;;
                2) sleep 2; settled=unknown; break ;;  # sysfs unreadable: settle blind
                *) sleep 1; waited=$((waited + 1)) ;;
            esac
        done
        case "$settled" in
            yes)     echo "RX888 programmed and enumerated as 04b4:00f1" ;;
            unknown) echo "Cannot read /sys/bus/usb/devices; proceeding after a fixed settle" ;;
            *)       echo "WARNING: RX888 did not reappear as 04b4:00f1 within ${RX888_SETTLE_SECONDS}s; radiod may not find it" ;;
        esac
        ;;
    esac
fi

# ---------------------------------------------------------------------------
# 4. Multicast setup
# ---------------------------------------------------------------------------
if ip link show eth0 >/dev/null 2>&1; then
    echo "Enabling multicast on eth0..."
    ip link set eth0 multicast on || true
    ip link set eth0 allmulticast on || true
fi
ip link set lo multicast on || true

# ---------------------------------------------------------------------------
# 5. Record startup time and signal UberSDR
# ---------------------------------------------------------------------------
mkdir -p "$TRIGGER_DIR"
RADIOD_START_TIME=$(date +%s)
echo "$RADIOD_START_TIME" > "$TRIGGER_DIR/radiod-startup-time"
touch "$TRIGGER_DIR/restart-ubersdr"
echo "Radiod started at $RADIOD_START_TIME, signaling ubersdr"

# ---------------------------------------------------------------------------
# 6. Background helpers
#    - restart-watcher: UberSDR drops a trigger file to request a restart
#    - thread-stats:    per-thread CPU CSV that the admin panel reads
# ---------------------------------------------------------------------------
python3 /usr/local/lib/ubersdr-radiod/restart-watcher.py &
python3 /usr/local/lib/ubersdr-radiod/thread-stats.py &

# ---------------------------------------------------------------------------
# 7. Start radiod as PID 1
# ---------------------------------------------------------------------------
exec /usr/local/sbin/radiod "$@"
