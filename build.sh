#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
app='Fitbit Glance.app'
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build
swiftc -target "$(uname -m)-apple-macosx14.0" -module-cache-path .build/ModuleCache -O \
    Sources/*.swift -o .build/FitbitGlance
cp Info.plist "$app/Contents/Info.plist"
cp .build/FitbitGlance "$app/Contents/MacOS/FitbitGlance"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
