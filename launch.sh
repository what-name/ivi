#!/bin/bash
# Launch ivi with API keys from sidecar/.env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
export GROQ_API_KEY=$(grep '^GROQ_API_KEY=' "$SCRIPT_DIR/sidecar/.env" | cut -d= -f2)
export PERPLEXITY_API_KEY=$(grep '^PERPLEXITY_API_KEY=' "$SCRIPT_DIR/sidecar/.env" | cut -d= -f2)
# Prefer Release build (HollerKit MLX needs optimization), fall back to Debug
APP_PATH=$(find ~/Library/Developer/Xcode/DerivedData/ivi-*/Build/Products/Release/ivi.app -maxdepth 0 2>/dev/null | head -1)
if [ -z "$APP_PATH" ]; then
    APP_PATH=$(find ~/Library/Developer/Xcode/DerivedData/ivi-*/Build/Products/Debug/ivi.app -maxdepth 0 2>/dev/null | head -1)
fi
if [ -z "$APP_PATH" ]; then
    echo "ivi not built. Run: xcodegen generate && xcodebuild -project ivi.xcodeproj -scheme ivi -configuration Release build"
    exit 1
fi
open "$APP_PATH" --env GROQ_API_KEY="$GROQ_API_KEY" --env PERPLEXITY_API_KEY="$PERPLEXITY_API_KEY"
