#!/bin/sh
# Builds build/DoubleTapDrag.app (universal, ad-hoc signed), and the release files:
#   build/DoubleTapDrag.dmg  drag-to-Applications installer (needs dmgbuild, see below)
#   build/DoubleTapDrag.zip  the plain app
#
# dmgbuild lives in a private virtual environment in .venv:
#   python3 -m venv .venv && .venv/bin/pip install dmgbuild==2.0.0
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

if [ -x .venv/bin/dmgbuild ]; then
    .venv/bin/dmgbuild -s dmg/settings.py -D app="$APP" -D background=dmg/background.tiff -D icon=AppIcon.icns \
        DoubleTapDrag build/DoubleTapDrag.dmg >/dev/null
    echo "Release file: $PWD/build/DoubleTapDrag.dmg"
else
    echo "Skipped the .dmg: dmgbuild is not installed in .venv (see the top of build.sh)"
fi
