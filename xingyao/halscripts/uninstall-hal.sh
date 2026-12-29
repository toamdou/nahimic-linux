#!/bin/bash
# uninstall-hal.sh — remove XingyaoAudio.driver HAL plugin, restart coreaudiod,
# verify the original "Speaker (Analog)" device is back. No EFI/kext changes.
#
# Usage: sudo ./uninstall-hal.sh [--dry-run] [--purge-marker]
#   --dry-run        print planned commands, execute nothing mutating
#   --purge-marker   also remove /Users/Shared/gpu/audio-hal-off
#                    (the design-doc §7 disable marker)
#
# Rollback alternative: restore a timestamped backup produced by install-hal.sh
# (see README.md). This script removes the plugin entirely (original audio).
set -euo pipefail

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DEST="$HAL_DIR/XingyaoAudio.driver"
MARKER="/Users/Shared/gpu/audio-hal-off"
ORIGINAL_NAME="Speaker (Analog)"

DRY_RUN=0
PURGE_MARKER=0

usage() {
    echo "Usage: sudo $0 [--dry-run] [--purge-marker]" >&2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --purge-marker) PURGE_MARKER=1 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "error: unknown argument: $1" >&2; usage; exit 2 ;;
    esac
    shift
done

PRIV=()
if [ "$(id -u)" -ne 0 ]; then
    PRIV=(sudo)
fi

run_priv() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[dry-run] '
        if [ "${#PRIV[@]}" -gt 0 ]; then printf '%q ' "${PRIV[@]}"; fi
        printf '%q ' "$@"
        printf '\n'
    else
        printf '+ '
        if [ "${#PRIV[@]}" -gt 0 ]; then printf '%q ' "${PRIV[@]}"; fi
        printf '%q ' "$@"
        printf '\n'
        if [ "${#PRIV[@]}" -gt 0 ]; then "${PRIV[@]}" "$@"; else "$@"; fi
    fi
}

echo "=== Xingyao HAL uninstall ==="
echo "dest:         $DEST"
echo "dry-run:      $DRY_RUN"
echo "purge-marker: $PURGE_MARKER ($MARKER)"

if [ -e "$DEST" ]; then
    run_priv rm -rf "$DEST"
else
    echo "(bundle not present at $DEST — nothing to remove)"
fi

if [ "$PURGE_MARKER" -eq 1 ]; then
    run_priv rm -f "$MARKER"
else
    echo "(marker left in place; pass --purge-marker to remove $MARKER)"
fi

run_priv killall coreaudiod
if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] sleep 3"
    echo "[dry-run] would check: pgrep -x coreaudiod and system_profiler contains \"$ORIGINAL_NAME\""
    echo "PASS (dry-run): no changes made"
    exit 0
fi
sleep 3

FAIL=0
if pgrep -x coreaudiod >/dev/null 2>&1; then
    echo "coreaudiod: alive (pid $(pgrep -x coreaudiod | head -n 1))"
else
    echo "FAIL: coreaudiod not running" >&2
    FAIL=1
fi

PROF="$(system_profiler SPAudioDataType 2>/dev/null || true)"
if printf '%s' "$PROF" | grep -qF "$ORIGINAL_NAME"; then
    echo "original device intact: \"$ORIGINAL_NAME\" present"
else
    echo "FAIL: original device \"$ORIGINAL_NAME\" NOT found in system_profiler output" >&2
    FAIL=1
fi

if [ -e "$DEST" ]; then
    echo "FAIL: bundle still present at $DEST" >&2
    FAIL=1
fi

if [ "$FAIL" -eq 1 ]; then
    echo "FAIL: uninstall verification failed" >&2
    echo "Recovery: re-run install-hal.sh, or restore a backup from ../backups/hal-<timestamp>/" >&2
    exit 1
fi

echo "PASS: XingyaoAudio.driver removed, coreaudiod restarted, original speaker present"
