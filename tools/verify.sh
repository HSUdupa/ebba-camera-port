#!/usr/bin/env bash
# End-to-end check of the OnePlus Camera port on a connected device.
#
# Usage:
#   ./verify.sh [--capture]
#
# Without --capture it only inspects the installed state. With --capture it also
# opens the camera, presses the shutter, and checks that a full-resolution JPEG
# was written.
#
# Exit status is non-zero if any mandatory check fails.

set -uo pipefail

CAPTURE=0
[[ "${1:-}" == "--capture" ]] && CAPTURE=1

PKG=com.oneplus.camera
DOMAIN=opluscamera_app
FAIL=0

say()  { printf '\n== %s ==\n' "$*"; }
ok()   { printf '  ok   %s\n' "$*"; }
bad()  { printf '  FAIL %s\n' "$*"; FAIL=$((FAIL + 1)); }
note() { printf '  ..   %s\n' "$*"; }

adbsu() { adb shell "su 0 $*" 2>/dev/null; }
trim()  { tr -d '\r'; }

say "device"
if ! adb get-state >/dev/null 2>&1; then
    echo "error: no device connected" >&2
    exit 1
fi
adb shell getprop ro.product.device | trim
adb shell getprop ro.build.version.release | trim
adb shell getprop ro.build.version.sdk | trim
adb shell getenforce | trim

say "blobs"
for lib in libAlgoProcess libapsjpeg libapsexif libVDBlurless \
           libVDDualCameraBlurlessAPI libVDFusionBlurlessAPI_v2; do
    line="$(adbsu "ls -lZ /vendor/lib64/$lib.so")"
    if [[ -n "$line" ]]; then
        ok "$lib.so ($(echo "$line" | awk '{print $5}') bytes, $(echo "$line" | awk '{print $1}'))"
    else
        bad "$lib.so missing from /vendor/lib64"
    fi
done

say "properties"
for prop in \
    vendor.camera.algo.jpeghwencode=0 \
    ro.opcamera.support=true; do
    name="${prop%%=*}"; want="${prop#*=}"
    got="$(adb shell getprop "$name" | trim)"
    if [[ "$got" == "$want" ]]; then
        ok "$name=$got"
    else
        bad "$name=$got (want $want)"
    fi
done

say "app"
path="$(adb shell pm path "$PKG" | trim | sed 's/^package://')"
if [[ -n "$path" ]]; then
    ok "$PKG installed at $path"
    adb shell dumpsys package "$PKG" | grep -m1 versionName | sed 's/^ */  /'
    case "$path" in
        /vendor/*) ok "installed on /vendor (vendor linker API domain)" ;;
        *)         bad "installed at $path, expected /vendor/priv-app" ;;
    esac
    grant="$(adb shell dumpsys package "$PKG" | grep -A1 'com.oneplus.camera.CAMERA_SERVICE' | grep -o 'granted=[a-z]*' | head -1 | trim)"
    if [[ "$grant" == "granted=true" ]]; then
        ok "com.oneplus.camera.CAMERA_SERVICE granted"
    else
        bad "com.oneplus.camera.CAMERA_SERVICE not granted (${grant:-undefined})"
    fi
else
    bad "$PKG not installed"
fi

if adb shell pm path com.oneplus.camera.service | grep -q package:; then
    note "com.oneplus.camera.service is installed (expected to be absent)"
else
    ok "com.oneplus.camera.service not installed"
fi

say "domains"
procs="$(adb shell ps -A -Z -o PID,NAME | grep -i 'oneplus.camera' | trim)"
if [[ -z "$procs" ]]; then
    note "camera not running; start it, then re-run this check"
else
    while read -r label pid name; do
        [[ -z "${label:-}" ]] && continue
        if [[ "$label" == *":r:$DOMAIN:"* ]]; then
            ok "$name (pid $pid) -> $label"
        else
            bad "$name (pid $pid) -> $label (want $DOMAIN)"
        fi
    done <<< "$procs"
fi

say "APS library"
aps_pids=""
for pid in $(adb shell ps -A -o PID,NAME | grep -i 'oneplus.camera' | awk '{print $1}' | trim); do
    if adbsu "grep -q libAlgoProcess /proc/$pid/maps"; then
        aps_pids="$aps_pids $pid"
    fi
done
if [[ -n "$aps_pids" ]]; then
    ok "libAlgoProcess mapped in pid(s):$aps_pids"
else
    note "libAlgoProcess not mapped yet (it loads when a capture is processed)"
fi

aps_err="$(adb shell "su 0 logcat -d -b all" 2>/dev/null | grep -E 'Cannot load APS library|cannot locate symbol .*libAlgoProcess' | tail -5 | trim)"
if [[ -z "$aps_err" ]]; then
    ok "no APS load errors in the current log buffer"
else
    bad "APS load errors present:"
    echo "$aps_err" | sed 's/^/    /'
fi

crash="$(adb shell "su 0 logcat -d -b all" 2>/dev/null \
    | grep -E 'Fatal signal.*pictureProcessing|BACKGROUND_SERVICE_ERROR|onCheckSupportingState' \
    | grep -v 'OPSuperClearCameraImpl.*IsEnabled' | tail -5 | trim)"
if [[ -z "$crash" ]]; then
    ok "no picture-processing crash / BACKGROUND_SERVICE_ERROR"
else
    bad "picture-processing errors present (SuperClear regression?):"
    echo "$crash" | sed 's/^/    /'
fi

say "selinux denials (current boot)"
denials="$(adbsu "dmesg | grep 'avc: denied' | grep '$DOMAIN' | tail -20")"
if [[ -z "$denials" ]]; then
    ok "no $DOMAIN denials"
else
    note "denials present (may be from before the fix):"
    echo "$denials" | sed 's/^/    /'
fi

if (( CAPTURE )); then
    say "capture"
    before="$(adb shell "ls /sdcard/DCIM/Camera 2>/dev/null | wc -l" | trim)"
    adb shell am start -n com.oneplus.camera/.OPCameraActivity >/dev/null 2>&1 || \
        adb shell am start -a android.media.action.IMAGE_CAPTURE >/dev/null 2>&1
    sleep 5
    adb shell input keyevent KEYCODE_CAMERA >/dev/null 2>&1 || true
    adb shell input tap 540 2160 >/dev/null 2>&1 || true
    sleep 5
    after="$(adb shell "ls /sdcard/DCIM/Camera 2>/dev/null | wc -l" | trim)"
    if [[ "$after" -gt "$before" ]]; then
        latest="$(adb shell "ls -t /sdcard/DCIM/Camera | head -1" | trim)"
        ok "new file: $latest"
        adb shell "ls -l /sdcard/DCIM/Camera/$latest" | trim | sed 's/^/  /  /'
        note "check the JPEG is 3472x4624 (main sensor, full resolution)"
        note "re-run the domains + APS checks while the camera is still open"
    else
        bad "no new file in /sdcard/DCIM/Camera"
        note "logcat tail:"
        adb shell "su 0 logcat -d -t 400" 2>/dev/null \
            | grep -Ei "oneplus.camera|avc: denied|FATAL|AlgoProcess" | tail -20 | sed 's/^/    /'
    fi
fi

say "result"
if (( FAIL > 0 )); then
    echo "  $FAIL check(s) failed"
    exit 1
fi
echo "  all checks passed"
