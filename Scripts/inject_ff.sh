#!/bin/bash
# inject_ff.sh — Tiêm dylib vào Free Fire IPA
# Usage: ./Scripts/inject_ff.sh <ff.ipa> <dylib> <output.ipa>

set -e

FF_IPA="${1:?Usage: $0 <ff.ipa> <dylib> <output.ipa>}"
DYLIB="${2:?Usage: $0 <ff.ipa> <dylib> <output.ipa>}"
OUTPUT="${3:?Usage: $0 <ff.ipa> <dylib> <output.ipa>}"

echo "[*] FF IPA: $FF_IPA"
echo "[*] Dylib: $DYLIB"
echo "[*] Output: $OUTPUT"

# Check tools
command -v ldid >/dev/null 2>&1 || { echo "ERROR: ldid not found"; exit 1; }
command -v unzip >/dev/null 2>&1 || { echo "ERROR: unzip not found"; exit 1; }
command -v zip >/dev/null 2>&1 || { echo "ERROR: zip not found"; exit 1; }

# Work dir
WORK=$(mktemp -d)
trap "rm -rf $WORK" EXIT

echo "[*] Extracting FF IPA..."
unzip -q "$FF_IPA" -d "$WORK"

# Find .app
APP_DIR=$(find "$WORK/Payload" -name "*.app" -type d | head -1)
if [ -z "$APP_DIR" ]; then
    echo "ERROR: No .app found"
    exit 1
fi
echo "[*] App: $APP_DIR"

# Find main binary
APP_NAME=$(basename "$APP_DIR" .app)
BINARY="$APP_DIR/$APP_NAME"
if [ ! -f "$BINARY" ]; then
    BINARY=$(find "$APP_DIR" -maxdepth 1 -type f -perm +111 ! -name "*.plist" ! -name "*.png" | head -1)
fi
if [ ! -f "$BINARY" ]; then
    echo "ERROR: Main binary not found"
    exit 1
fi
echo "[*] Binary: $BINARY"

# Copy dylib
echo "[*] Copying dylib..."
cp "$DYLIB" "$APP_DIR/"

# Inject load command
echo "[*] Injecting load command..."
DYLIB_NAME=$(basename "$DYLIB")
LOAD_PATH="@executable_path/$DYLIB_NAME"

if command -v insert_dylib &>/dev/null; then
    insert_dylib --strip-codesig --inplace "$LOAD_PATH" "$BINARY"
    echo "[+] Used insert_dylib"
elif command -v optool &>/dev/null; then
    optool install -c load -p "$LOAD_PATH" -t "$BINARY"
    echo "[+] Used optool"
else
    echo "[!] No insert_dylib/optool found"
    echo "[!] Dylib placed in app bundle - may need manual load command"
    echo "[!] Or use: insert_dylib --inplace '$LOAD_PATH' '$BINARY'"
fi

# Sign
echo "[*] Signing..."
ldid -S "$BINARY" 2>/dev/null || echo "  Binary sign skipped"
ldid -S "$APP_DIR/$DYLIB_NAME" 2>/dev/null || echo "  Dylib sign skipped"

# Repack
echo "[*] Repacking IPA..."
cd "$WORK"
zip -qr "$OUTPUT" Payload

echo "[+] Done: $OUTPUT"
ls -la "$OUTPUT"
