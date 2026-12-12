#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
unset SYSTEM_AUDIO_HOST_LIVE SYSTEM_AUDIO_HOST_DUAL_OUTPUT
export TEST_RUNNER_SYSTEM_AUDIO_HOST_LIVE=0 TEST_RUNNER_SYSTEM_AUDIO_HOST_DUAL_OUTPUT=0

if (( $# == 0 )); then set -- Airwave3 Airwave3UI; fi
for scheme in "$@"; do
    case "$scheme" in
        Airwave3|Airwave3UI) ;;
        *) echo "Unknown test scheme $scheme" >&2; exit 2 ;;
    esac
    args=(-project Airwave.xcodeproj -scheme "$scheme" -configuration Debug
          -destination 'platform=macOS' -parallel-testing-enabled NO
          -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/Airwave-Offline-$scheme")
    xcodebuild "${args[@]}" test || {
        xcodebuild "${args[@]}" clean
        exit 1
    }
done
