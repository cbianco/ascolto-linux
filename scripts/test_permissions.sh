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

if [[ ${1:-} == --check-logs ]]; then
    directory=${2:?Pass the directory containing stdout.log and tcc.log}
else
    root=$(cd "$(dirname "$0")/.." && pwd)
    bundle="$root/bin/Ascolto.app"
    app="$bundle/Contents/MacOS/Ascolto"

    if [[ ! -x "$app" ]]; then
        echo "Missing $app; run make bundle first." >&2
        exit 2
    fi

    bundle_path=$(cd "$bundle" && pwd -P)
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

    if ! grep -Fxq "[permission-smoke] bundle=$bundle_path" "$directory/stdout.log"; then
        echo "[permissions] FAIL: launched a different bundle than $bundle_path" >&2
        exit 1
    fi

    # Give tccd a moment to flush the access log.
    sleep 1
    log show --start "$started" --predicate 'subsystem == "com.apple.TCC"' --style compact \
        > "$directory/tcc.log" 2>/dev/null || true
fi

check_request() {
    local service=$1
    local flag=$2
    local label=$3
    if awk -v request="service=($service), preflight=$flag" '
        /service=kTCCService/ { remaining = ($0 ~ request) ? 4 : 0 }
        remaining > 0 {
            if ($0 ~ /identifier=com[.]cristianbianco[.]ascolto([^[:alnum:]._-]|$)/) found=1
            remaining--
        }
        END { exit !found }
    ' "$directory/tcc.log"; then
        echo "[permissions] $label: PASS"
        return 0
    fi
    echo "[permissions] $label: FAIL (no $service request from Ascolto)" >&2
    grep -E "service=(${service})" "$directory/tcc.log" | tail -5 >&2 || true
    return 1
}

# A pre-existing grant needs no prompt and produces no request. The app prints
# the current state after the request, so granted permissions pass without
# depending on TCC database access.
microphone_state=$(sed -n 's/.*microphone-state=\([a-z]*\).*/\1/p' "$directory/stdout.log" | tail -1)
audio_state=$(sed -n 's/.*audio-state=\([a-z]*\).*/\1/p' "$directory/stdout.log" | tail -1)

check_permission() {
    local service=$1 label=$2 state=$3
    case "$state" in
        granted) echo "[permissions] $label: PASS (granted)" ;;
        undetermined) check_request "$service" no "$label" ;;
        *) echo "[permissions] $label: FAIL (state ${state:-missing})" >&2; return 1 ;;
    esac
}

status=0
check_permission kTCCServiceMicrophone "microphone request" "$microphone_state" || status=1
check_permission 'kTCCService(AudioCapture|SystemAudioCapture)' "call audio request" "$audio_state" || status=1
exit "$status"
