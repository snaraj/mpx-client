#!/bin/sh
# Fixture-only. Both host runs consume the pinned transcript locally.
set -eu
cd "$(dirname "$0")/.."
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
dir=apple/Tests/Observer
out=target/apple/observer
mkdir -p "$out"
for name in ListenerProbeTests ProbeFramesTests; do
    set -- "$dir/ListenerProbe.swift" "$dir/ProbeFrames.swift" "$dir/$name.swift"
    swiftc -O -swift-version 6 -warnings-as-errors -module-cache-path "$out/host" "$@" -o "$out/$name"
    "$out/$name"
    swiftc -typecheck -swift-version 6 -warnings-as-errors -module-cache-path "$out/device" \
        -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -target arm64-apple-ios17.0 "$@"
done
# Check for collisions with names from the native playback target too.
swiftc -typecheck -swift-version 6 -warnings-as-errors -module-cache-path "$out/device" \
    -sdk "$(xcrun --sdk iphoneos --show-sdk-path)" -target arm64-apple-ios17.0 \
    -import-objc-header include/mpx_client.h apple/Sources/*.swift \
    "$dir/ListenerProbe.swift" "$dir/ProbeFrames.swift"
