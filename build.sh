#!/bin/bash
# Script Reader build script.
#
#   ./build.sh            build "build/Script Reader.app"
#   ./build.sh run        build, then launch it
#   ./build.sh install    copy the built app to /Applications (builds first if needed)
#   ./build.sh test       run the tracker simulation tests (no app, no microphone)
#
# The app is ad-hoc signed. macOS ties the Camera / Microphone / Speech Recognition / Screen
# Recording grants to that signature, so after a rebuild it may ask for them again. To keep grants
# across rebuilds, sign with a real identity:  CODESIGN_IDENTITY="Apple Development: ..." ./build.sh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build

if [ "${1:-}" = "test" ]; then
    swiftc -O -o build/tracker-tests Sources/ScriptModel.swift Sources/Tracker.swift Sources/Actions.swift Tests/main.swift
    exec ./build/tracker-tests
fi

APP="build/Script Reader.app"

install_app() {
    local dest="/Applications"
    [ -w "$dest" ] || dest="$HOME/Applications"
    mkdir -p "$dest"
    pkill -x ScriptReader 2>/dev/null || true
    rm -rf "$dest/Script Reader.app"
    cp -R "$APP" "$dest/"
    echo "Installed to $dest/Script Reader.app"
}

# Installing an existing build keeps its signature, and with it the permissions already granted.
if [ "${1:-}" = "install" ] && [ -d "$APP" ]; then
    install_app
    exit 0
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] || swift Tools/make-icon.swift
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
swiftc -O -target "$(uname -m)-apple-macos15.0" -o "$APP/Contents/MacOS/ScriptReader" Sources/*.swift
codesign --force --sign "${CODESIGN_IDENTITY:--}" "$APP" 2>/dev/null
echo "Built $APP"

case "${1:-}" in
    run) open "$APP" ;;
    install) install_app ;;
esac
