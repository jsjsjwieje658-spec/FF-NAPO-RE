#!/bin/bash
# update_offsets.sh — Tự cập nhật offsets từ dump.cs mới
# Usage: ./Scripts/update_offsets.sh /path/to/dump.cs [version]

set -e

DUMP="${1:?Usage: $0 /path/to/dump.cs [version]}"
VERSION="${2:-unknown}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
OUTPUT="$PROJECT_DIR/Sources/FFOffsets.h"

echo "[*] Updating offsets from: $DUMP"
echo "[*] Version: $VERSION"
echo "[*] Output: $OUTPUT"

python3 "$PROJECT_DIR/auto_offset.py" "$DUMP" -o "$OUTPUT" --version "$VERSION"

echo "[*] Done! Rebuild with: make package"
