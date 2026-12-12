#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
unset SYSTEM_AUDIO_HOST_LIVE SYSTEM_AUDIO_HOST_DUAL_OUTPUT
export TEST_RUNNER_SYSTEM_AUDIO_HOST_LIVE=0 TEST_RUNNER_SYSTEM_AUDIO_HOST_DUAL_OUTPUT=0

if (( $# == 0 )); then set -- Airwave Airwave3 Airwave3UI; fi
for scheme in "$@"; do
    case "$scheme" in
        Airwave) settings=(CODE_SIGNING_ALLOWED=NO) ;;
        Airwave3|Airwave3UI) settings=(MARKETING_VERSION=3.0.0 CURRENT_PROJECT_VERSION=3000000) ;;
        *) echo "Unknown test scheme $scheme" >&2; exit 2 ;;
    esac
    args=(-project Airwave.xcodeproj -scheme "$scheme" -configuration Debug
          -destination 'platform=macOS' -parallel-testing-enabled NO
          -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/Airwave-Offline-$scheme")
    xcodebuild "${args[@]}" "${settings[@]}" test || {
        xcodebuild "${args[@]}" "${settings[@]}" clean
        exit 1
    }
done
