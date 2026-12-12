#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

plutil -extract NSAudioCaptureUsageDescription raw Airwave3/Info.plist | grep -q '[^[:space:]]'
if grep -En 'NSMicrophoneUsageDescription|TCC\.framework|TCCAccessPreflight|TCCAccessRequest|kTCCServiceAudioCapture' \
    Airwave3/Info.plist {Airwave3,AirwaveSpatialAU,AirwaveEqualizerAU,AudioUnitSupport}/*.swift; then
    echo "Unexpected microphone metadata or private capture API" >&2
    exit 1
fi

callbacks=$(awk '/BEGIN REALTIME CALLBACK/ { active=1; next } /END REALTIME CALLBACK/ { active=0 } active' AudioUnitSupport/*.swift)
test -n "$callbacks"
if grep -Ev '^[[:space:]]*//' <<< "$callbacks" | grep -En 'Array|append|reserveCapacity|DispatchQueue|Task[[:space:]]*\{|withLock\(|print\(|Logger|FileManager|UserDefaults|AudioObject|AudioDevice|AudioHardware'; then
    echo "Check realtime callbacks for blocking work or allocations" >&2
    exit 1
fi
