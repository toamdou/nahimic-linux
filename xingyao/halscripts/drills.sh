#!/bin/bash
# drills.sh — T4 fault drills from HAL-AudioServer-Design.md §11, runnable form.
#
# SAFETY: default is --dry-run (informational; only read-only ./xy-audiocontrol
# status calls run). Privileged steps (sudo killall coreaudiod, marker
# create/remove) run ONLY with explicit --execute. The marker step restores
# the marker's absence and restarts coreaudiod on exit (trap), even on error.
#
# Drill sequence (§11 T4):
#   1. killall coreaudiod recovery        (expected: device re-enumerates /
#      graceful absent, original speaker present; plugin rebuilds its tap)
#   2. marker disable check                (create /Users/Shared/gpu/audio-hal-off
#      -> restart -> expect route=disabled-by-marker in xySts -> remove marker
#      -> restart -> route no longer disabled-by-marker)
#   3. sample-rate bypass                  (MANUAL GUI step: Audio MIDI Setup;
#      cannot be automated — instructions printed, current status printed)
#   4. sleep/wake ×5 note                  (manual: pmset sleep / wake 5 times,
#      run baseline status after each wake; this script cannot wake the machine)
#   5. also noted: switch default output away (HDMI/USB) and back — manual;
#      and speaker-removal simulation = drill 1 (design allows coreaudiod
#      restart as the substitute, since VoodooHDA cannot be unloaded).
#
# Output format per step: "Expected: ..." / "Observed: ..." / "Result: PASS|FAIL|MANUAL"
# plus the full ./xy-audiocontrol status output. Exit: 0 if no FAIL, 1 otherwise
# (in dry-run, PASS/FAIL reflect readability only and exit is 0 unless --execute).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLI="$SCRIPT_DIR/xy-audiocontrol"
MARKER="/Users/Shared/gpu/audio-hal-off"
ORIGINAL_NAME="Speaker (Analog)"

MODE="dry-run"
for a in "$@"; do
    case "$a" in
        --dry-run) MODE="dry-run" ;;
        --execute) MODE="execute" ;;
        -h|--help)
            echo "Usage: $0 [--dry-run|--execute]" >&2
            echo "  default --dry-run: read-only status calls + printed plan" >&2
            echo "  --execute: run privileged steps (sudo killall, marker create/remove)" >&2
            exit 0 ;;
        *) echo "error: unknown argument: $a" >&2; exit 2 ;;
    esac
done

PRIV=()
if [ "$(id -u)" -ne 0 ]; then PRIV=(sudo); fi

FAIL_COUNT=0
MARKER_CREATED=0

cleanup_marker() {
    # Only in --execute mode, only if THIS run created the marker and it is
    # still there (normal completion path clears MARKER_CREATED first).
    if [ "$MODE" = "execute" ] && [ "$MARKER_CREATED" -eq 1 ] && [ -e "$MARKER" ]; then
        echo "--- cleanup: removing marker $MARKER and restarting coreaudiod"
        if [ "${#PRIV[@]}" -gt 0 ]; then "${PRIV[@]}" rm -f "$MARKER" || true; else rm -f "$MARKER" || true; fi
        if [ "${#PRIV[@]}" -gt 0 ]; then "${PRIV[@]}" killall coreaudiod || true; else killall coreaudiod || true; fi
        sleep 3
    fi
}
trap cleanup_marker EXIT INT TERM

run_cli_status() {
    # Prints status output; echoes exit code on stdout's last line via RC global.
    if [ ! -x "$CLI" ]; then
        echo "(xy-audiocontrol not built: $CLI — run ./build.sh)"
        STATUS_RC=127
        return
    fi
    local out
    out="$("$CLI" status 2>&1)"
    STATUS_RC=$?
    printf '%s\n' "$out"
}

status_route() {
    if [ ! -x "$CLI" ]; then echo "(no cli)"; return; fi
    local out route
    out="$("$CLI" status 2>/dev/null)" || { echo "(plugin absent / status failed)"; return; }
    route="$(printf '%s\n' "$out" | sed -n 's/^route:[[:space:]]*//p' | head -n 1)"
    if [ -n "$route" ]; then echo "$route"; else echo "(no route key in xySts)"; fi
}

speaker_present() {
    system_profiler SPAudioDataType 2>/dev/null | grep -qF "$ORIGINAL_NAME"
}

step_header() { printf '\n===== %s =====\n' "$1"; }
expected() { echo "Expected: $1"; }
observed() { echo "Observed: $1"; }
verdict() { echo "Result: $1"; case "$1" in FAIL*) FAIL_COUNT=$((FAIL_COUNT + 1)) ;; esac; }

priv_step() { # priv_step "<description>" <cmd...>
    local desc="$1"; shift
    if [ "$MODE" = "execute" ]; then
        echo "+ (${PRIV[*]:-}) $*"
        if [ "${#PRIV[@]}" -gt 0 ]; then "${PRIV[@]}" "$@" || echo "WARN: privileged command failed: $*" >&2; else "$@" || echo "WARN: privileged command failed: $*" >&2; fi
    else
        echo "[dry-run] would run (${PRIV[*]:-sudo}) $*   # $desc"
    fi
}

restart_coreaudiod() {
    priv_step "restart coreaudiod so the plugin re-initialises" killall coreaudiod
    if [ "$MODE" = "execute" ]; then sleep 3; else echo "[dry-run] sleep 3"; fi
}

echo "=== Xingyao HAL T4 drills (mode: $MODE) ==="
echo "host: $(hostname)  date: $(date)"
echo "marker: $MARKER"

# --------------------------------------------------------------- baseline
step_header "Step 0: baseline (all modes, read-only)"
expected "plugin control device present with xySts (route/frames/sampleRate/version), OR graceful exit 2 if plugin not installed yet"
STATUS_RC=0
run_cli_status
if [ "$STATUS_RC" -eq 2 ]; then
    observed "plugin absent (exit 2) — pre-install state; drills below will report MANUAL until the plugin is installed"
    verdict "MANUAL (plugin absent)"
elif [ "$STATUS_RC" -eq 0 ]; then
    observed "status OK, route=$(status_route)"
    verdict "PASS"
else
    observed "status failed with exit $STATUS_RC"
    verdict "FAIL"
fi

# ------------------------------------------------------ 1. killall recovery
step_header "Step 1: killall coreaudiod recovery"
expected "after restart: coreaudiod alive again, control device re-enumerates (route returns), original \"$ORIGINAL_NAME\" never disappears"
priv_step "this is the drill action itself" killall coreaudiod
if [ "$MODE" = "execute" ]; then sleep 3; else echo "[dry-run] sleep 3"; fi
STATUS_RC=0
run_cli_status
if [ "$MODE" = "dry-run" ]; then
    observed "(dry-run: no restart performed; status above is current state)"
    verdict "MANUAL (dry-run)"
elif [ "$STATUS_RC" -eq 0 ]; then
    if speaker_present; then
        observed "recovered after restart, route=$(status_route), original speaker present"
        verdict "PASS"
    else
        observed "control device back but original \"$ORIGINAL_NAME\" missing — investigate"
        verdict "FAIL"
    fi
elif [ "$STATUS_RC" -eq 2 ] && speaker_present; then
    observed "plugin control device absent after restart (exit 2) but original speaker intact — fallback path OK, plugin failed to re-enumerate"
    verdict "FAIL"
else
    observed "status exit $STATUS_RC after restart"
    verdict "FAIL"
fi

# ------------------------------------------------------- 2. marker disable
step_header "Step 2: marker disable check ($MARKER)"
expected "with marker present + coreaudiod restart: xySts route=disabled-by-marker (passthrough only, no tap); after marker removal + restart: route != disabled-by-marker"
if [ "$MODE" = "dry-run" ]; then
    echo "[dry-run] would: sudo touch $MARKER ; sudo killall coreaudiod ; sleep 3 ; ./xy-audiocontrol status   (expect route: disabled-by-marker)"
    echo "[dry-run] would: sudo rm -f $MARKER ; sudo killall coreaudiod ; sleep 3 ; ./xy-audiocontrol status   (expect route != disabled-by-marker)"
    observed "route currently: $(status_route)"
    verdict "MANUAL (dry-run)"
else
    priv_step "create disable marker" touch "$MARKER"
    MARKER_CREATED=1
    restart_coreaudiod
    STATUS_RC=0; run_cli_status
    R1="$(status_route)"
    if [ "$R1" = "disabled-by-marker" ]; then
        observed "route=$R1 as expected"
        verdict "PASS"
    else
        observed "route=$R1 (expected disabled-by-marker; exit $STATUS_RC)"
        verdict "FAIL"
    fi
    priv_step "remove disable marker" rm -f "$MARKER"
    MARKER_CREATED=0
    restart_coreaudiod
    STATUS_RC=0; run_cli_status
    R2="$(status_route)"
    if [ "$STATUS_RC" -eq 0 ] && [ "$R2" != "disabled-by-marker" ]; then
        observed "route=$R2 after marker removal (processing/bypass restored)"
        verdict "PASS"
    else
        observed "route=$R2, status exit $STATUS_RC (expected: recovered, not disabled-by-marker)"
        verdict "FAIL"
    fi
fi

# ---------------------------------------------------- 3. sample-rate bypass
step_header "Step 3: sample-rate bypass (MANUAL — GUI step, cannot be automated)"
cat <<'EOF'
Expected: at 44.1/96 kHz the plugin bypasses processing (48 kHz FIR is
48 kHz-only, design §6) and xySts reports the bypass reason; back at 48 kHz
processing resumes automatically.
Manual steps:
  1. Open Audio MIDI Setup (/Applications/Utilities/Audio MIDI Setup.app).
  2. Select "Speaker (Analog)" -> Format: change 48000 Hz to 44100 Hz (then 96000 Hz).
  3. Run: ./xy-audiocontrol status     (expect route=...bypass*, reason mentions sample rate)
  4. Run: ./xy-audiocontrol frames     (note whether frames keep counting under bypass)
  5. Restore Format to 48000 Hz, run ./xy-audiocontrol status again (expect processing route).
This script only prints the current status (read-only) and records expectations.
EOF
observed "current route=$(status_route) at whatever rate the device is currently in"
run_cli_status
verdict "MANUAL"

# ---------------------------------------------------------- 4. sleep/wake
step_header "Step 4: sleep/wake x5 (MANUAL note — this script cannot wake the machine)"
cat <<EOF
Expected: after each wake, coreaudiod restarts the plugin, tap/aggregate are
rebuilt, FIR history/envelope cleared, and xySts route returns to the
pre-sleep processing/bypass state (no stuck 'disabled' state).
Manual steps (repeat 5 times, design §11 T4):
  1. sudo pmset sleepnow        (or close the lid / Apple menu > Sleep)
  2. Wake the machine.
  3. Run: ./xy-audiocontrol status    (record route + frames each cycle)
  4. Optional VM/host watch: ./xy-audiocontrol frames twice, 2s apart
     (frames must advance while audio plays after wake).
Note: do NOT run this script across a sleep boundary; re-run from Step 0 after wake.
EOF
observed "current route=$(status_route)"
verdict "MANUAL"

# ------------------------------------------------------- 5. output switch note
step_header "Step 5: default-output switch away and back (MANUAL note)"
cat <<'EOF'
Expected (§6): switching default output to HDMI/USB does not move the tap or
change the default output; the plugin idles on the speaker. Switching back
resumes processing. Manual: System Settings > Sound > Output, pick another
device, status, pick "Speaker (Analog)" again, status.
EOF
observed "current route=$(status_route)"
verdict "MANUAL"

# ---------------------------------------------------------------- summary
printf '\n===== Summary =====\n'
echo "mode: $MODE"
echo "FAIL count: $FAIL_COUNT"
echo "Results format: paste this whole block into drill records (see README.md)."
if [ "$FAIL_COUNT" -gt 0 ]; then
    echo "Overall: FAIL"
    [ "$MODE" = "execute" ] && exit 1
    exit 1
fi
echo "Overall: PASS/MANUAL (no FAIL recorded)"
exit 0
