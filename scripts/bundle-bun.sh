#!/bin/bash
# Download and cache the Bun binary for bundling inside ivi.app.
# Called as an Xcode Build Phase — runs before "Copy Bundle Resources".
#
# The binary lands in $BUILT_PRODUCTS_DIR/$CONTENTS_FOLDER_PATH/Resources/bun
# and is cached in $PROJECT_DIR/.bun-cache/ between builds.

set -euo pipefail

BUN_VERSION="1.3.4"
ARCH="aarch64"  # Apple Silicon only for now
CACHE_DIR="${PROJECT_DIR}/.bun-cache"
CACHED_BIN="${CACHE_DIR}/bun-${BUN_VERSION}"
DEST_DIR="${BUILT_PRODUCTS_DIR}/${CONTENTS_FOLDER_PATH}/Resources"
DEST_BIN="${DEST_DIR}/bun"

# Already in place from a previous build phase run?
if [ -f "$DEST_BIN" ]; then
    exit 0
fi

mkdir -p "$CACHE_DIR" "$DEST_DIR"

# Download if not cached
if [ ! -f "$CACHED_BIN" ]; then
    echo "Downloading Bun v${BUN_VERSION} for ${ARCH}..."
    URL="https://github.com/oven-sh/bun/releases/download/bun-v${BUN_VERSION}/bun-darwin-${ARCH}.zip"
    TMP_ZIP="${CACHE_DIR}/bun.zip"
    curl -fSL "$URL" -o "$TMP_ZIP"
    unzip -o "$TMP_ZIP" -d "$CACHE_DIR"
    mv "${CACHE_DIR}/bun-darwin-${ARCH}/bun" "$CACHED_BIN"
    rm -rf "${CACHE_DIR}/bun-darwin-${ARCH}" "$TMP_ZIP"
    chmod +x "$CACHED_BIN"
    echo "Cached Bun v${BUN_VERSION} at ${CACHED_BIN}"
fi

cp "$CACHED_BIN" "$DEST_BIN"
echo "Bundled Bun → ${DEST_BIN}"
