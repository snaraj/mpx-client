#!/bin/sh
# Run manually on a Mac. Add --raw for all paired batch timings.
set -eu
cd "$(dirname "$0")/.."
if [ "$(uname -s)" != Darwin ]; then
    echo 'The PCM conversion benchmark requires macOS.' >&2
    exit 1
fi
mkdir -p target/apple
cargo build --locked --offline --release --lib --features apple
swiftc -O -parse-as-library -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -warnings-as-errors \
    -module-cache-path target/apple/cache -import-objc-header include/mpx_client.h \
    apple/Tests/PCMThroughput.swift target/release/libmpx_client.a \
    -framework AudioToolbox -framework CoreFoundation -framework Security -o target/apple/pcm-throughput
target/apple/pcm-throughput "$@"
