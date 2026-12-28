#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p target/apple
[ "${MPX_HOST_LIBRARY:-}" = built ] || cargo build --locked --offline --release --lib --features apple
swiftc -O -target "$(uname -m)-apple-macosx14.0" -swift-version 6 -warnings-as-errors \
    -module-cache-path target/apple/cache -import-objc-header include/mpx_client.h \
    apple/Sources/Library.swift apple/Tests/Filter.swift target/release/libmpx_client.a \
    -o target/apple/filter
target/apple/filter "$@"
