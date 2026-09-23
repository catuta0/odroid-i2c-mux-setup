#!/bin/bash
# ---------------------------------------------------------------------------
# PCA9547 (8-channel I2C multiplexer) — GENERIC setup for any Linux system
#
# Does not rebuild the kernel and does not touch the device tree. The
# i2c-mux-pca954x driver ships with most distribution kernels (as a module or
# built in), whatever the SoC. The chip is bound to the driver at runtime via
# sysfs:
#
#   echo pca9547 0x70 > /sys/bus/i2c/devices/i2c-N/new_device
#
# WHY THIS PROBES FIRST:
#   When instantiated through sysfs the driver does NOT check that the chip is
#   actually there — it registers all 8 channels regardless, and they stay
#   even with the mux unplugged. This script PROBES the address before
#   instantiating, and the systemd unit created by --persist does the same at
#   boot. Result:
#
#     mux plugged in at boot  -> probe succeeds -> channels appear
#     mux unplugged at boot   -> probe fails    -> channels do NOT appear
#
#   Known limitation: unplugging the mux while the board is running leaves the
#   channels in place until the next boot or until you run --unbind. Neither
#   this method nor a device tree overlay detects hot removal.
#
# BUS NUMBERS ARE NOT STABLE:
#   On x86 the i2c-N numbers are handed out in driver registration order and
#   can differ from one boot to the next. What does NOT change is the PCI
#   address of the controller the bus belongs to. Use --pci to name the
#   controller instead of the bus; the number is resolved from sysfs at every
#   run (no I2C traffic involved):
#
#     /sys/bus/pci/devices/<pci-addr>/.../i2c-N
#
#   Find yours with:
#     for b in /sys/bus/i2c/devices/i2c-*; do \
#         echo "$(basename $b) -> $(readlink -f $b)"; done
#
#   Prefer --pci over --bus with --persist: the unit stores whatever you gave
#   it, and a stored bus number can point somewhere else after a reboot.
#
# Usage:
#   sudo ./setup_multiplexer.sh                    # auto-detect the bus
#   sudo ./setup_multiplexer.sh --bus 0            # force /dev/i2c-0
#   sudo ./setup_multiplexer.sh --pci 0000:00:15.1 # bus of that controller
#   sudo ./setup_multiplexer.sh --addr 0x71        # different chip address
#   sudo ./setup_multiplexer.sh --pci 0000:00:15.1 --persist   # + at boot
#   sudo ./setup_multiplexer.sh --bus 0 --persist  # + start at boot
#   sudo ./setup_multiplexer.sh --unbind --bus 0   # remove the instance
#   sudo ./setup_multiplexer.sh --unpersist        # remove the boot unit
# ---------------------------------------------------------------------------
set -euo pipefail

CHIP="pca9547"
ADDR="0x70"
BUS=""
PCI=""
PERSIST=0
UNPERSIST=0
UNBIND=0
BOOT=0

UNIT_NAME="i2c-mux-${CHIP}.service"
UNIT="/etc/systemd/system/$UNIT_NAME"
SELF="$(readlink -f "$0")"

ok()   { printf '  \033[32m[OK]\033[0m %s\n' "$*"; }
info() { printf '  \033[36m[..]\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m[WARN]\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }
step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --bus)       BUS="$2"; shift 2 ;;
        --pci)       PCI="$2"; shift 2 ;;
        --addr)      ADDR="$2"; shift 2 ;;
        --chip)      CHIP="$2"; shift 2 ;;
        --persist)   PERSIST=1; shift ;;
        --unpersist) UNPERSIST=1; shift ;;
        --unbind)    UNBIND=1; shift ;;
        --boot)      BOOT=1; shift ;;
        -h|--help)
            sed -n '2,/^# ----/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "Unknown argument: $1 (see --help)" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Run as root (sudo)."

ADDR_DEC="$((ADDR))"
ADDR_2HEX="$(printf '%02x' "$ADDR_DEC")"

# Resolve the i2c-N number of the adapter that belongs to a PCI device.
# Pure sysfs lookup: the kernel records the adapter as a child of the
# controller that created it, so this needs no I2C traffic at all.
resolve_pci_bus() {
    local pci="$1" dev real rest
    for dev in /sys/bus/i2c/devices/i2c-*; do
        [ -e "$dev/new_device" ] || continue
        real="$(readlink -f "$dev")"
        case "$real/" in
            */"$pci"/*) rest="${real#*/$pci/}" ;;
            *) continue ;;
        esac
        # The channels of an instantiated mux are adapters too, and they live
        # UNDER the parent bus, so they match the same PCI device:
        #   .../0000:00:15.1/i2c_designware.1/i2c-2              <- the bus
        #   .../0000:00:15.1/i2c_designware.1/i2c-2/2-0070/i2c-9 <- a channel
        # Keep only the root adapter: the one whose remaining path holds a
        # single i2c-N component. (Without this the shell's alphabetical
        # order can hand back i2c-10 instead of i2c-2.)
        case "${rest#*i2c-}" in
            *i2c-*) continue ;;
        esac
        basename "$dev" | sed 's/^i2c-//'
        return 0
    done
    return 1
}

# Probe a single address on one bus. Returns 0 if something answers,
# including 'UU' (already claimed by a driver).
probe_addr() {
    local bus="$1" out
    out="$(i2cdetect -y -r "$bus" "$ADDR_DEC" "$ADDR_DEC" 2>/dev/null)" || return 1
    printf '%s\n' "$out" | tail -n +2 | sed 's/^[0-9a-fA-F]*://' \
        | grep -qiE "($ADDR_2HEX|UU)"
}

# --------------------------------------------------------------------------
# --unpersist: remove only the boot unit
# --------------------------------------------------------------------------
if [ "$UNPERSIST" -eq 1 ]; then
    if [ -f "$UNIT" ]; then
        systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
        rm -f "$UNIT"
        systemctl daemon-reload
        ok "boot unit removed ($UNIT)"
    else
        info "no unit at $UNIT to remove"
    fi
    exit 0
fi

# --------------------------------------------------------------------------
step "1/5  Tools and driver"
command -v i2cdetect >/dev/null || die "i2c-tools not installed. e.g. apt install i2c-tools"

if lsmod 2>/dev/null | grep -q '^i2c_mux_pca954x'; then
    ok "i2c-mux-pca954x module already loaded"
elif [ -d /sys/module/i2c_mux_pca954x ]; then
    ok "driver built into the kernel (builtin)"
elif modprobe i2c-mux-pca954x 2>/dev/null; then
    ok "i2c-mux-pca954x module loaded now"
else
    die "i2c-mux-pca954x driver not available in this kernel.
         Check with: modinfo i2c-mux-pca954x"
fi

# --------------------------------------------------------------------------
step "2/5  I2C bus"

if [ -n "$PCI" ]; then
    [ -z "$BUS" ] || die "--pci and --bus are mutually exclusive."
    [ -d "/sys/bus/pci/devices/$PCI" ] \
        || die "No PCI device $PCI. List them with: lspci -D"
    # In --boot mode the driver may not have registered the adapter yet.
    TRIES=1
    [ "$BOOT" -eq 1 ] && TRIES=20
    for _ in $(seq 1 "$TRIES"); do
        BUS="$(resolve_pci_bus "$PCI")" && break
        sleep 0.5
    done
    [ -n "$BUS" ] || die "PCI device $PCI has no I2C adapter under it.
         Is the right driver bound? Check with: lspci -k -s $PCI"
    ok "$PCI is i2c-$BUS on this boot"
fi

# In --boot mode the bus may not exist yet; give it a moment.
if [ "$BOOT" -eq 1 ] && [ -n "$BUS" ]; then
    for _ in $(seq 1 20); do
        [ -d "/sys/bus/i2c/devices/i2c-$BUS" ] && break
        sleep 0.5
    done
fi

if [ -z "$BUS" ]; then
    info "no --bus given, probing every bus for $ADDR"
    for dev in /sys/bus/i2c/devices/i2c-*; do
        [ -e "$dev/new_device" ] || continue
        n="$(basename "$dev" | sed 's/^i2c-//')"
        if probe_addr "$n"; then
            BUS="$n"
            break
        fi
    done
    [ -n "$BUS" ] || die "Nothing answered at $ADDR on any bus.
         Is the mux plugged in and powered? Check with: i2cdetect -y <N>
         The PCA9547 A0/A1/A2 pins can place it anywhere from 0x70 to 0x77."
fi

DEV="/sys/bus/i2c/devices/i2c-$BUS"
[ -d "$DEV" ] || die "$DEV does not exist. Run 'i2cdetect -l' to list valid buses."
ok "using /dev/i2c-$BUS"

INSTANCE_PATH="$DEV/$BUS-00$ADDR_2HEX"

# --------------------------------------------------------------------------
if [ "$UNBIND" -eq 1 ]; then
    step "3/5  Remove device"
    [ -e "$DEV/delete_device" ] || die "delete_device not present in $DEV."
    if [ ! -e "$INSTANCE_PATH" ]; then
        info "no instance at $INSTANCE_PATH — nothing to remove"
        exit 0
    fi
    echo "$ADDR" > "$DEV/delete_device" \
        || die "Failed to remove $CHIP from i2c-$BUS/$ADDR."
    ok "instance removed; the i2c-mux channels should be gone"
    exit 0
fi

# --------------------------------------------------------------------------
step "3/5  Probe and instantiate"

if [ -e "$INSTANCE_PATH" ]; then
    ok "already instantiated at $INSTANCE_PATH — nothing to do"
elif ! probe_addr "$BUS"; then
    MSG="nothing answers at $ADDR on i2c-$BUS — the mux is not connected."
    if [ "$BOOT" -eq 1 ]; then
        # At boot this is a legitimate outcome, not an error:
        # with no mux present, no phantom channels get created.
        info "$MSG Nothing instantiated."
        exit 0
    fi
    die "$MSG
         Connect it and try again."
else
    echo "$CHIP $ADDR" > "$DEV/new_device" \
        || die "Failed to write to $DEV/new_device."
    ok "$CHIP instantiated at i2c-$BUS/$ADDR"
fi

# --------------------------------------------------------------------------
step "4/5  Verification"
sleep 0.3

info "i2c-mux adapters now visible:"
i2cdetect -l 2>/dev/null | grep -i mux || warn "no mux adapter listed"

# --------------------------------------------------------------------------
step "5/5  Start at boot"
if [ "$PERSIST" -eq 1 ]; then
    # Store the PCI address when we have one: bus numbers can move
    # between boots, the controller's PCI address cannot.
    if [ -n "$PCI" ]; then
        TARGET="--pci $PCI"
        TARGET_DESC="the mux on PCI $PCI"
    else
        TARGET="--bus $BUS"
        TARGET_DESC="i2c-$BUS"
        warn "storing a fixed bus number (i2c-$BUS) in the unit.
         That number can change across reboots. Prefer --pci; see --help."
    fi

    cat > "$UNIT" <<EOF
[Unit]
Description=Instantiate $CHIP at $TARGET_DESC/$ADDR if present
After=systemd-udev-settle.service
Wants=systemd-udev-settle.service

[Service]
Type=oneshot
ExecStart=$SELF --boot $TARGET --addr $ADDR --chip $CHIP
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$UNIT_NAME" >/dev/null
    ok "unit created and enabled: $UNIT
         It PROBES first at boot. With no mux connected it creates nothing.
         To remove:  sudo $SELF --unpersist"
elif [ "$BOOT" -eq 0 ]; then
    info "no --persist: this is lost on the next reboot."
fi

if [ "$BOOT" -eq 0 ]; then
cat <<FIM

  Behaviour from now on:

    mux connected    + reboot  ->  channels appear
    mux disconnected + reboot  ->  channels do NOT appear
    mux disconnected, no reboot->  channels stay until --unbind or reboot

  To verify real switching (connect a sensor to one channel):

    i2cdetect -l              # channel numbers (chan_id 0..7)
    sudo i2cdetect -y -r <N>  # sensor should show up on that channel only

  Undo:  sudo $SELF --unbind --bus $BUS
         sudo $SELF --unpersist

FIM
fi