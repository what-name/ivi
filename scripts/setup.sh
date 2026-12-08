#!/bin/bash
# Build ivi from a fresh clone.
#
#   scripts/setup.sh            check requirements, install, build
#   scripts/setup.sh --launch   same, then start ivi
#
# Safe to re-run. The app lands in build/Build/Products/Release/ivi.app.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

step() { printf '\n==> %s\n' "$*"; }
warn() { printf '    ! %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# --- 1. Requirements -------------------------------------------------------
step "Checking requirements"

[ "$(uname -m)" = "arm64" ] || fail "ivi needs an Apple Silicon Mac."

macos_major=$(sw_vers -productVersion | cut -d. -f1)
[ "$macos_major" -ge 15 ] || fail "ivi needs macOS 15 or newer (found $(sw_vers -productVersion))."

if ! xcodebuild -version >/dev/null 2>&1; then
    fail "Xcode not found. Install Xcode 26+ from the App Store, then run: sudo xcode-select -s /Applications/Xcode.app"
fi
xcode_major=$(xcodebuild -version | head -1 | awk '{print $2}' | cut -d. -f1)
[ "$xcode_major" -ge 26 ] || fail "Xcode 26 or newer is required (found $(xcodebuild -version | head -1))."
echo "    $(xcodebuild -version | head -1), macOS $(sw_vers -productVersion)"

# MLX (local text-to-speech) compiles Metal shaders; Xcode 26+ ships the
# Metal toolchain as a separate download.
if ! xcodebuild -showComponent MetalToolchain 2>/dev/null | grep -q "Status: installed"; then
    step "Downloading the Metal toolchain (one time)"
    xcodebuild -downloadComponent MetalToolchain
fi

# Bun runs the sidecar. Use the one on PATH, or fetch the pinned version
# into .bun-cache (the same binary the app bundles).
BUN_VERSION=$(grep '^BUN_VERSION=' scripts/bundle-bun.sh | cut -d'"' -f2)
if command -v bun >/dev/null 2>&1; then
    BUN=$(command -v bun)
else
    BUN="$ROOT/.bun-cache/bun-$BUN_VERSION"
    if [ ! -x "$BUN" ]; then
        step "Downloading Bun $BUN_VERSION"
        mkdir -p .bun-cache
        curl -fSL "https://github.com/oven-sh/bun/releases/download/bun-v$BUN_VERSION/bun-darwin-aarch64.zip" -o .bun-cache/bun.zip
        unzip -oq .bun-cache/bun.zip -d .bun-cache
        mv .bun-cache/bun-darwin-aarch64/bun "$BUN"
        rm -rf .bun-cache/bun-darwin-aarch64 .bun-cache/bun.zip
        chmod +x "$BUN"
    fi
fi
echo "    bun $("$BUN" --version)"

# ivi talks to Claude through your local Claude Code login.
if grep -q '"oauthAccount"' "$HOME/.claude.json" 2>/dev/null; then
    echo "    Claude Code login found"
elif [ -n "${ANTHROPIC_API_KEY:-}" ] || grep -q '^ANTHROPIC_API_KEY=.' sidecar/.env 2>/dev/null; then
    echo "    ANTHROPIC_API_KEY found"
else
    warn "No Claude Code login found. Install Claude Code (https://claude.com/claude-code),"
    warn "run 'claude' once and log in. ivi builds anyway but can't answer until then."
fi

# --- 2. Sidecar -------------------------------------------------------------
step "Installing sidecar dependencies"
(cd sidecar && "$BUN" install --frozen-lockfile)

# --- 3. Native Mac control helper ------------------------------------------
step "Building ivi-system (Mac control CLI)"
swift build -c release --package-path ivi-system

# --- 4. App -------------------------------------------------------------------
step "Building ivi.app (Release; the first build takes a few minutes)"
xcodebuild -project ivi.xcodeproj -scheme ivi -configuration Release \
    -derivedDataPath build -quiet build

APP="$ROOT/build/Build/Products/Release/ivi.app"
[ -d "$APP" ] || fail "Build finished but $APP is missing."
echo "    $APP"
codesign -dv "$APP" 2>&1 | grep -E "^Authority=|^Signature=" | head -1 | sed 's/^/    signed: /' || true

step "Done"
echo "    Open ivi:   open build/Build/Products/Release/ivi.app"
echo "    Restart:    ./launch.sh"
echo "    Logs:       ~/Library/Logs/ivi/"

if [ "${1:-}" = "--launch" ]; then
    "$ROOT/launch.sh"
fi
