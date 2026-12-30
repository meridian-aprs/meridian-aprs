#!/usr/bin/env bash
# Installs a release APK on the connected emulator, starts it, and fails if it
# doesn't stay open. Used by .github/workflows/release-builds.yml.
#
# Usage: tool/check_android_start.sh <apk>
set -euo pipefail

apk=$1
app=com.meridianaprs.meridian_aprs
out=build/android-start
mkdir -p "$out"

# It replaces the app and its data, so never do this to a real phone.
if [[ $(adb shell getprop ro.kernel.qemu | tr -d '\r') != 1 ]]; then
  echo "Not an emulator. Stopping."
  exit 1
fi

adb install -r "$apk"
adb logcat -c
adb shell am start -W -n "$app/.MainActivity"

first=$(adb shell pidof "$app" | tr -d '\r' || true)
sleep 30
last=$(adb shell pidof "$app" | tr -d '\r' || true)
adb logcat -d > "$out/log.txt"
adb exec-out screencap -p > "$out/screen.png"

if [[ -z $first || $first != "$last" ]]; then
  echo "The app closed or restarted."
  grep -A 40 -E 'FATAL EXCEPTION|Fatal signal' "$out/log.txt" || tail -n 100 "$out/log.txt"
  exit 1
fi
# Errors in Dart code don't close the app.
if grep -E 'E/flutter|E flutter' "$out/log.txt"; then
  echo "The app reported errors."
  exit 1
fi
echo "The app started and stayed open."
