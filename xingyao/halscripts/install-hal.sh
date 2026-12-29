#!/bin/bash
# install-hal.sh — install XingyaoAudio.driver HAL plugin (no EFI/kext changes).
#
# Intended integrator usage (serial, supervised):
#   sudo ./install-hal.sh [bundle-path] [--dry-run] [--keep]
# Default bundle: ../halplugin/build/XingyaoAudio.driver
#   ( ~/Desktop/780mmetal/XYAudio/halplugin/build/XingyaoAudio.driver )
#
# Behaviour (design doc §7/§8):
#   verify bundle -> timestamped backup in ../backups/hal-<ts>/ -> cp -R into
#   /Library/Audio/Plug-Ins/HAL (root:wheel, 755) -> killall coreaudiod ->
#   wait 3s -> verify coreaudiod alive AND (control device enumerated OR
#   original "Speaker (Analog)" intact) -> PASS/FAIL.
#   On FAIL: auto-rollback (restore backup / remove bundle, killall coreaudiod)
#   unless --keep was given.
# --dry-run prints every planned command and executes nothing privileged,
# nothing mutating. Read-only bundle checks (lipo/codesign/PlistBuddy) still run
# when the bundle exists.
set -euo pipefail

HAL_DIR="/Library/Audio/Plug-Ins/HAL"
DEST_NAME="XingyaoAudio.driver"
DEST="$HAL_DIR/$DEST_NAME"
CONTROL_NAME="Xingyao Audio Control"
ORIGINAL_NAME="Speaker (Analog)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_BUNDLE="$SCRIPT_DIR/../halplugin/build/XingyaoAudio.driver"
BACKUP_ROOT="$SCRIPT_DIR/../backups"

BUNDLE=""
DRY_RUN=0
KEEP=0

usage() {
    echo "Usage: sudo $0 [bundle-path] [--dry-run] [--keep]" >&2
    echo "  bundle-path   default: $DEFAULT_BUNDLE" >&2
    echo "  --dry-run     print planned commands, execute nothing mutating" >&2
    echo "  --keep        on verification FAIL, do not auto-rollback" >&2
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --keep) KEEP=1 ;;
        -h|--help) usage; exit 0 ;;
        --*) echo "error: unknown option: $1" >&2; usage; exit 2 ;;
        *)
            if [ -n "$BUNDLE" ]; then
                echo "error: unexpected extra argument: $1" >&2; usage; exit 2
            fi
            BUNDLE="$1"
            ;;
    esac
    shift
done
[ -n "$BUNDLE" ] || BUNDLE="$DEFAULT_BUNDLE"

# Privileged prefix: empty when already root (invoked via sudo), else sudo.
PRIV=()
if [ "$(id -u)" -ne 0 ]; then
    PRIV=(sudo)
fi

run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '[dry-run] '
        printf '%q ' "$@"
        printf '\n'
    else
        printf '+ '
        printf '%q ' "$@"
        printf '\n'
        "$@"
    fi
}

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

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

rollback() {
    echo "--- rollback ---"
    if [ -e "$BACKUP_DIR/$DEST_NAME" ]; then
        echo "Restoring backed-up $DEST_NAME"
        run_priv rm -rf "$DEST"
        run_priv cp -R "$BACKUP_DIR/$DEST_NAME" "$DEST"
        run_priv chown -R root:wheel "$DEST"
        run_priv chmod -R 755 "$DEST"
    else
        echo "No previous $DEST_NAME in backup; removing installed bundle"
        run_priv rm -rf "$DEST"
    fi
    run_priv killall coreaudiod
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[dry-run] sleep 3"
    else
        sleep 3
    fi
    echo "Rollback done (backup kept at: $BACKUP_DIR)"
}

verify_audio() {
    # Returns 0 on PASS, 1 on FAIL. Prints the evidence either way.
    # In dry-run: prints what would be checked, returns 0.
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "[dry-run] would check: pgrep -x coreaudiod"
        echo "[dry-run] would check: system_profiler SPAudioDataType contains \"$CONTROL_NAME\" OR \"$ORIGINAL_NAME\""
        return 0
    fi
    local ok=1
    if pgrep -x coreaudiod >/dev/null 2>&1; then
        echo "coreaudiod: alive (pid $(pgrep -x coreaudiod | head -n 1))"
    else
        echo "coreaudiod: NOT RUNNING"
        ok=0
    fi
    local prof
    prof="$(system_profiler SPAudioDataType 2>/dev/null || true)"
    if printf '%s' "$prof" | grep -qF "$CONTROL_NAME"; then
        echo "device check: \"$CONTROL_NAME\" enumerated"
    elif printf '%s' "$prof" | grep -qF "$ORIGINAL_NAME"; then
        echo "device check: \"$CONTROL_NAME\" NOT enumerated, but original \"$ORIGINAL_NAME\" intact (fallback path)"
        echo "WARNING: plugin may not have loaded; system audio is on the original device"
    else
        echo "device check: neither \"$CONTROL_NAME\" nor \"$ORIGINAL_NAME\" found"
        ok=0
    fi
    [ "$ok" -eq 1 ]
}

echo "=== Xingyao HAL install ==="
echo "bundle:   $BUNDLE"
echo "dest:     $DEST"
echo "dry-run:  $DRY_RUN  keep-on-fail: $KEEP"
echo "user:     $(id -un) (uid $(id -u))"

# ---------------------------------------------------------------- bundle check
if [ ! -d "$BUNDLE" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "WARN: bundle not found (expected until halplugin is built): $BUNDLE"
        echo "WARN: skipping lipo/codesign checks in dry-run; continuing to print plan"
    else
        fail "bundle not found: $BUNDLE"
    fi
else
    case "$(basename "$BUNDLE")" in
        *.driver) : ;;
        *) [ "$DRY_RUN" -eq 1 ] || fail "bundle must be a .driver directory: $BUNDLE"
           echo "WARN: bundle name does not end in .driver: $BUNDLE" ;;
    esac
    [ -f "$BUNDLE/Contents/Info.plist" ] || fail "missing Contents/Info.plist in $BUNDLE"

    EXE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$BUNDLE/Contents/Info.plist" 2>/dev/null || true)"
    if [ -z "$EXE_NAME" ]; then
        EXE_NAME="$(ls "$BUNDLE/Contents/MacOS" 2>/dev/null | head -n 1)"
    fi
    [ -n "$EXE_NAME" ] || fail "no executable found under $BUNDLE/Contents/MacOS"
    EXE_PATH="$BUNDLE/Contents/MacOS/$EXE_NAME"
    [ -f "$EXE_PATH" ] || fail "executable not found: $EXE_PATH"

    echo "executable: $EXE_PATH"
    lipo -info "$EXE_PATH" || fail "lipo -info failed on $EXE_PATH"
    lipo -info "$EXE_PATH" | grep -q "x86_64" || fail "executable is not x86_64: $(lipo -info "$EXE_PATH")"
    echo "arch: x86_64 OK"

    SIG_OUT="$(codesign -dv "$BUNDLE" 2>&1 || true)"
    if printf '%s' "$SIG_OUT" | grep -q "x86_64"; then
        echo "codesign: x86_64 OK"
    else
        fail "codesign -dv does not show x86_64 (bundle unsigned or wrong arch). Output: $SIG_OUT"
    fi
fi

# -------------------------------------------------------------------- backup
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT/hal-$TS"
echo "--- backup -> $BACKUP_DIR"
run mkdir -p "$BACKUP_DIR"
if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] would write HAL listing to $BACKUP_DIR/HAL-listing.txt"
    echo "[dry-run] would write system_profiler SPAudioDataType to $BACKUP_DIR/system_profiler-audio.txt"
else
    ls -la "$HAL_DIR" > "$BACKUP_DIR/HAL-listing.txt" 2>&1 || true
    system_profiler SPAudioDataType > "$BACKUP_DIR/system_profiler-audio.txt" 2>&1 || true
    { echo "bundle: $BUNDLE"; echo "date: $(date)"; echo "host: $(hostname)"; } > "$BACKUP_DIR/bundle-info.txt"
fi
if [ -e "$DEST" ]; then
    run_priv cp -R "$DEST" "$BACKUP_DIR/$DEST_NAME"
else
    echo "(no existing $DEST_NAME to back up)"
fi

# -------------------------------------------------------------------- install
echo "--- install"
run_priv rm -rf "$DEST"
run_priv cp -R "$BUNDLE" "$DEST"
# FIR coefficient file the plugin loads at init (E005 device optimization filter).
FIR_SRC="$(dirname "$BUNDLE")/../xy-fir.bin"
if [ -f "$FIR_SRC" ]; then
    run_priv install -m 0644 -o root -g wheel "$FIR_SRC" /Users/Shared/gpu/ctl/xy-fir.bin
    echo "installed FIR: /Users/Shared/gpu/ctl/xy-fir.bin"
else
    echo "WARNING: $FIR_SRC not found; plugin will run with firOn bypassed" >&2
fi
run_priv chown -R root:wheel "$DEST"
run_priv chmod -R 755 "$DEST"
run_priv killall coreaudiod
if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] sleep 3"
else
    sleep 3
fi

# -------------------------------------------------------------------- verify
echo "--- verify"
if verify_audio; then
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "PASS (dry-run plan only — nothing installed; backup would be: $BACKUP_DIR)"
        echo "[dry-run] no rollback would be performed"
    else
        echo "PASS: HAL plugin installed; audio path intact (backup: $BACKUP_DIR)"
    fi
    exit 0
fi

echo "FAIL: post-install verification failed" >&2
if [ "$KEEP" -eq 1 ]; then
    echo "FAIL: --keep given; NOT rolling back. Bundle left at $DEST" >&2
    echo "FAIL: manual rollback: sudo ./uninstall-hal.sh  (or restore $BACKUP_DIR/$DEST_NAME)" >&2
else
    rollback
fi
exit 1
