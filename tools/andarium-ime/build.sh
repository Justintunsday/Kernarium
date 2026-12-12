#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Build the lightweight Andarium iOS Keyboard bridge IME APK using Android SDK tools
# (aapt2, javac, d8, zipalign, apksigner) with zero Gradle downloads.
set -euo pipefail

ROOT="$(CDPATH= cd -- "$(dirname "$0")" && pwd)"
RAW_OUT="${1:-$ROOT/../../.build/andarium-ime/AndariumIme.apk}"
mkdir -p "$(dirname "$RAW_OUT")"
OUT_DIR="$(CDPATH= cd -- "$(dirname "$RAW_OUT")" && pwd)"
OUT_APK="$OUT_DIR/$(basename "$RAW_OUT")"
WORK="$OUT_DIR/work"
rm -rf "$WORK"
mkdir -p "$WORK/res" "$WORK/gen" "$WORK/classes" "$WORK/dex"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-/usr/local/lib/android/sdk}}"
if [ ! -d "$SDK" ]; then
    echo "error: Android SDK not found (checked ANDROID_HOME, ANDROID_SDK_ROOT, /usr/local/lib/android/sdk)" >&2
    exit 1
fi

PLATFORM_DIR="$(printf '%s\n' "$SDK"/platforms/android-* | sort -V | tail -1)"
BUILD_TOOLS="$(printf '%s\n' "$SDK"/build-tools/* | sort -V | tail -1)"
ANDROID_JAR="$PLATFORM_DIR/android.jar"

for tool in aapt2 d8 zipalign apksigner; do
    if [ ! -x "$BUILD_TOOLS/$tool" ]; then
        echo "error: missing $tool in $BUILD_TOOLS" >&2
        exit 1
    fi
done
if [ ! -f "$ANDROID_JAR" ]; then
    echo "error: missing android.jar in $PLATFORM_DIR" >&2
    exit 1
fi

echo "Building AndariumIme.apk using $PLATFORM_DIR and $BUILD_TOOLS"

"$BUILD_TOOLS/aapt2" compile \
    --dir "$ROOT/res" \
    -o "$WORK/res.zip"

"$BUILD_TOOLS/aapt2" link \
    -I "$ANDROID_JAR" \
    --manifest "$ROOT/AndroidManifest.xml" \
    --min-sdk-version 30 \
    --target-sdk-version 35 \
    --java "$WORK/gen" \
    -o "$WORK/unaligned.apk" \
    "$WORK/res.zip"

javac \
    -source 11 \
    -target 11 \
    -classpath "$ANDROID_JAR" \
    -d "$WORK/classes" \
    "$ROOT/src/com/kernarium/andarium/ime/AndariumImeService.java" \
    "$WORK/gen/com/kernarium/andarium/ime/R.java"

"$BUILD_TOOLS/d8" \
    --min-api 30 \
    --lib "$ANDROID_JAR" \
    --output "$WORK/dex" \
    $(find "$WORK/classes" -name '*.class')

cp "$WORK/unaligned.apk" "$WORK/with-dex.apk"
(CDPATH= cd -- "$WORK/dex" && zip -q -u "$WORK/with-dex.apk" classes.dex)

"$BUILD_TOOLS/zipalign" -f -p 4 "$WORK/with-dex.apk" "$WORK/aligned.apk"

KEYSTORE="$WORK/debug.keystore"
if [ ! -f "$KEYSTORE" ]; then
    keytool -genkeypair \
        -keystore "$KEYSTORE" \
        -storepass android \
        -keypass android \
        -alias andarium-ime \
        -keyalg RSA \
        -keysize 2048 \
        -validity 10000 \
        -dname "CN=Andarium IME,O=Kernarium,C=US" >/dev/null 2>&1
fi

"$BUILD_TOOLS/apksigner" sign \
    --ks "$KEYSTORE" \
    --ks-pass pass:android \
    --key-pass pass:android \
    --ks-key-alias andarium-ime \
    --v1-signing-enabled true \
    --v2-signing-enabled true \
    --v3-signing-enabled true \
    --out "$OUT_APK" \
    "$WORK/aligned.apk"

"$BUILD_TOOLS/apksigner" verify --verbose "$OUT_APK"
ls -lh "$OUT_APK"
