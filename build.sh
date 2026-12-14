#!/bin/sh
# Builds build/DoubleTapDrag.app (universal, ad-hoc signed) and build/DoubleTapDrag.zip,
# the file to attach to a GitHub release.
#
# Each build has a new signature, so macOS treats it as a new app:
# remove DoubleTapDrag from Privacy & Security > Accessibility and allow it again.
set -e
cd "$(dirname "$0")"

APP=build/DoubleTapDrag.app
ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Info.plist)

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
    -arch arm64 -arch x86_64 -mmacosx-version-min=13.0 \
    -framework Cocoa -framework ApplicationServices -framework IOKit -framework ServiceManagement \
    -o "$APP/Contents/MacOS/DoubleTapDrag" doubletapdrag.m

codesign --force --sign - --identifier "$ID" "$APP"
codesign --verify --strict "$APP"

ditto -c -k --keepParent "$APP" build/DoubleTapDrag.zip
echo "Built $PWD/$APP"
echo "Release file: $PWD/build/DoubleTapDrag.zip"
