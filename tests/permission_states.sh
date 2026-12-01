#!/usr/bin/env bash
set -euo pipefail

directory=$(mktemp -d)
trap 'rm -rf "$directory"' EXIT
runner="$(dirname "$0")/../scripts/test_permissions.sh"
check() {
    local expected=$1 mic=$2 audio=$3 result=fail
    printf '[permission-smoke] microphone-state=%s audio-state=%s\n' "$mic" "$audio" > "$directory/stdout.log"
    if "$runner" --check-logs "$directory" > "$directory/result" 2>&1; then result=pass; fi
    if [[ $result != "$expected" ]]; then
        cat "$directory/result" >&2
        echo "Unexpected permission result for microphone=$mic audio=$audio" >&2
        exit 1
    fi
}

: > "$directory/tcc.log"
check pass granted granted
check fail denied granted
check fail granted restricted
check fail undetermined granted
check fail granted undetermined
app=identifier=com.cristianbianco.ascolto
printf '%s\n' 'service=kTCCServiceScreenCapture, preflight=no' "$app" > "$directory/tcc.log"
check fail granted undetermined
printf '%s\n' 'service=kTCCServiceAudioCapture, preflight=yes' "$app" > "$directory/tcc.log"
check fail granted undetermined
printf '%s\n' 'service=kTCCServiceMicrophone, preflight=no' "$app" \
    'service=kTCCServiceSystemAudioCapture, preflight=no' "$app" > "$directory/tcc.log"
check pass undetermined undetermined
check fail denied denied
printf '%s\n' 'service=kTCCServiceAudioCapture, preflight=no' 'identifier=other.app' \
    'service=kTCCServiceScreenCapture, preflight=no' "$app" > "$directory/tcc.log"
check fail granted undetermined
echo "Permission smoke states and audio-only requests passed"
