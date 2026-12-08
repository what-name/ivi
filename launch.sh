#!/bin/bash
# (Re)start ivi. Always restarts the whole app: the sidecar is a child of the
# app and exits with it, so killing only the sidecar doesn't recover.
ROOT="$(cd "$(dirname "$0")" && pwd)"

APP="$ROOT/build/Build/Products/Release/ivi.app"
if [ ! -d "$APP" ]; then
    # Fallback: a Release build made from Xcode itself
    APP=$(find ~/Library/Developer/Xcode/DerivedData/ivi-*/Build/Products/Release/ivi.app -maxdepth 0 2>/dev/null | head -1)
fi
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
    echo "ivi isn't built yet. Run: scripts/setup.sh"
    exit 1
fi

pkill -x ivi 2>/dev/null && sleep 1
open "$APP"
echo "Started $APP"
