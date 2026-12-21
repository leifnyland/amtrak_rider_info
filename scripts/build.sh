#!/usr/bin/env bash
# Build build/TrainBar.app (ad-hoc signed) from Sources/*.swift with swiftc.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

APP="build/TrainBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

# Universal binary (Apple Silicon + Intel).
for arch in arm64 x86_64; do
    swiftc -O -parse-as-library -target "$arch-apple-macos14" Sources/*.swift -o "build/TrainBar-$arch"
done
lipo -create build/TrainBar-arm64 build/TrainBar-x86_64 -output "$APP/Contents/MacOS/TrainBar"
rm build/TrainBar-arm64 build/TrainBar-x86_64

cp Info.plist "$APP/Contents/Info.plist"
codesign -s - --force "$APP"

echo "Built $ROOT/$APP"
