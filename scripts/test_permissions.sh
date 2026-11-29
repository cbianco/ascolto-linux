#!/usr/bin/env bash
# Check that the permission actions ask macOS for access.
#
# The two UI actions must trigger a TCC request so the app appears in Privacy &
# Security and macOS can show the consent prompt. Deep-linking to System
# Settings alone creates no TCC record.
#
# The app runs for a few seconds and quits. Pending prompts are dismissed with it.
# Requires a GUI login session and the ability to read tccd logs.

set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
bundle="$root/bin/Ascolto.app"
app="$bundle/Contents/MacOS/Ascolto"
bundle_path=$(cd "$bundle" && pwd -P)

if [[ ! -x "$app" ]]; then
    echo "Missing $app; run make bundle first." >&2
    exit 2
fi

directory=$(mktemp -d /tmp/ascolto-permissions-XXXXXX)
cleanup() {
    pkill -f "$directory/config.json" 2>/dev/null || true
    rm -rf "$directory"
}
trap cleanup EXIT

cat > "$directory/config.json" <<EOF
{"auto_trigger_mic": false, "save_audio": false, "output_dir": "$directory", "language": "it"}
EOF

started=$(date '+%Y-%m-%d %H:%M:%S')
echo "[permissions] launching $bundle"
open -n -W \
    "$bundle" \
    --env ASCOLTO_PERMISSION_SMOKE_TEST=1 \
    -o "$directory/stdout.log" \
    --stderr "$directory/stderr.log" \
    --args --config "$directory/config.json" --socket "$directory/control.sock" || true

cat "$directory/stdout.log"
cat "$directory/stderr.log" >&2

if ! grep -q "\\[permission-smoke\\] bundle=$bundle_path" "$directory/stdout.log"; then
    echo "[permissions] FAIL: launched a different bundle than $bundle_path" >&2
    exit 1
fi

# Give tccd a moment to flush the access log.
sleep 1
log show --start "$started" --predicate 'subsystem == "com.apple.TCC"' --style compact \
    > "$directory/tcc.log" 2>/dev/null || true

check_request() {
    local service=$1
    local flag=$2
    local label=$3
    if grep -A3 "service=$service, preflight=$flag" "$directory/tcc.log" |
        grep -q 'identifier=com.cristianbianco.ascolto'; then
        echo "[permissions] $label: PASS"
        return 0
    fi
    echo "[permissions] $label: FAIL (no $service request from Ascolto)" >&2
    grep "service=$service" "$directory/tcc.log" | tail -5 >&2 || true
    return 1
}

# A pre-existing grant needs no prompt and produces no request. The app prints
# the current state after the request, so granted permissions pass without
# depending on TCC database access.
microphone_state=$(sed -n 's/.*microphone-state=\([0-9]*\).*/\1/p' "$directory/stdout.log" | tail -1)
audio_state=$(sed -n 's/.*audio-state=\([0-9]*\).*/\1/p' "$directory/stdout.log" | tail -1)

# ASCOLTO_PERMISSION_GRANTED is 2; 3 is restricted and must never pass.
granted() {
    case "${1:-}" in
        2) return 0 ;;
        0) echo "[permissions] state 0: not determined, the system did not decide" >&2 ; return 1 ;;
        1) echo "[permissions] state 1: denied" >&2 ; return 1 ;;
        3) echo "[permissions] state 3: restricted" >&2 ; return 1 ;;
        *) echo "[permissions] unknown state '${1:-}'" >&2 ; return 1 ;;
    esac
}

check_permission() {
    local service=$1
    local flag=$2
    local label=$3
    local state=$4
    if granted "$state"; then
        echo "[permissions] $label: PASS (already allowed)"
        return 0
    fi
    check_request "$service" "$flag" "$label"
}

status=0
check_permission kTCCServiceMicrophone no "microphone request" "$microphone_state" || status=1
check_permission kTCCServiceScreenCapture no "call audio request" "$audio_state" || status=1
exit "$status"
