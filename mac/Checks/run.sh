#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/checks
src=Sources/AmbiCapture
check() {
    local name=$1
    shift
    swiftc -O -module-cache-path .build/checks/modules "$@" -o ".build/checks/$name"
    ".build/checks/$name"
}
check policy Checks/CapturePolicyChecks.swift "$src/CapturePolicy.swift"
check sample Checks/Sampling.swift "$src"/{Capture,ZonePlacement,ColorSettings}.swift
check udp Tests/AmbiCaptureTests/ESPOutputTests.swift "$src"/{Capture,ZonePlacement,ColorSettings,ESPClient,Layout,ESPOutput}.swift
swiftc -module-cache-path .build/checks/modules Checks/LayoutRefresh.swift "$src"/{ESPClient,Layout}.swift -o .build/checks/layout
python3 Checks/layout.py
