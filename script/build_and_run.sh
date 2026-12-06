#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-run}"
case "$mode" in
    run|--debug|--logs|--telemetry|--verify) ;;
    *) echo "Usage: $0 [--debug|--logs|--telemetry|--verify]" >&2; exit 2 ;;
esac
if [[ -z "${DEVELOPER_DIR:-}" ]] && [[ -d /Applications/Xcode.app/Contents/Developer ]] &&
        [[ "$(xcode-select -p)" == */CommandLineTools ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

derived="$root/build/macos"
app="$derived/Build/Products/Debug/AudioRepair.app"
xcodebuild -project "$root/AudioRepair.xcodeproj" -scheme AudioRepair -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" build

if [[ "$mode" == "--debug" ]]; then
    exec xcrun lldb -- "$app/Contents/MacOS/AudioRepair"
fi
# Let Launch Services activate a running instance without interrupting its queue.
open "$app"
case "$mode" in
    --logs|--telemetry) exec /usr/bin/log stream --info --style compact --predicate 'process == "AudioRepair"' ;;
    --verify) sleep 1; pgrep -x AudioRepair >/dev/null ;;
esac
