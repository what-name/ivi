#!/bin/bash
# Launch ivi with Groq API key from .env
export GROQ_API_KEY=$(grep '^GROQ_API_KEY=' ~/Desktop/Files/AI/Cortex/.env | cut -d= -f2)
APP_PATH=$(find ~/Library/Developer/Xcode/DerivedData/ivi-*/Build/Products/Debug/ivi.app -maxdepth 0 2>/dev/null | head -1)
if [ -z "$APP_PATH" ]; then
    echo "ivi not built. Run: xcodegen generate && xcodebuild -project ivi.xcodeproj -scheme ivi build"
    exit 1
fi
open "$APP_PATH" --env GROQ_API_KEY="$GROQ_API_KEY"
