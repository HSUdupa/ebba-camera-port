#!/usr/bin/env bash
# Prepare the stock OnePlusCamera.apk for this ROM. Reproduces the exact APK
# that is shipped in the tree from a pristine OnePlus blobs dump:
#
#   1. Drop the bundled lib/arm64-v8a/libcutils.so and the stale JAR
#      signature. The APK ships an old libcutils that the dynamic linker
#      prefers by SONAME, shadowing /vendor/lib64/libcutils.so. That copy lacks
#      atrace_get_enabled_tags, so dlopen("/vendor/lib64/libAlgoProcess.so")
#      fails with:
#        cannot locate symbol "atrace_get_enabled_tags"
#      None of the APK's libraries need a symbol that only the bundled
#      libcutils provides.
#
#   2. Replace libc++.so with the ROM's platform copy. The app's linker
#      namespace does not search /vendor/lib64, but the bundled libion.so
#      declares DT_NEEDED libc++.so, so a copy must be inside the APK.
#      libc++_shared.so (already in the APK) has a different SONAME and does
#      not satisfy that entry. The stock 7.6.33 APK ships an OOS 11-era
#      libc++.so; it must NOT be kept, because it shadows the ROM libc++ and
#      lacks symbols used by OOS 13-era vendor libraries, e.g.
#        dlopen failed: cannot locate symbol
#        "_ZNSt3__122__libcpp_verbose_abortEPKcz" referenced by
#        /vendor/lib64/vendor.qti.hardware.camera.postproc@1.0.so
#      The copy always comes from files/apk/libc++.so (the ROM build's
#      system/lib64/libc++.so) and is stored uncompressed.
#
#   3. Patch the bundled libcamera_metadata.so: rewrite its spurious
#      DT_NEEDED libcutils.so to libc.so in place. The library imports no
#      libcutils symbols; the stale dependency made the loader pull in the
#      system libcutils/libbase chain, which fails in the app namespace and
#      aborts NativeLibraryKt.loadNativeLibraries().
#
#   4. Smali patches (tools/patch_smali.py):
#      - OPZoomCameraImpl emits android.control.zoomRatio next to fScale, so
#        the Qualcomm MultiFov controller can reach the ultrawide sensor.
#      - NativeCameraMetadata.<clinit> loads the JNI libraries before touching
#        the native metadata stubs.
#      - OPSuperClearCameraImpl is disabled; its OOS 11 APS SuperClear unit
#        segfaults inside camApsProcess on this camera stack.
#
#   5. Re-align and re-sign with the ROM testkey.
#
# Usage:
#   ROM_ROOT=$HOME/evox ./patch_camera_apk.sh
#   ./patch_camera_apk.sh /path/to/rom
#   APK_OVERRIDE=/tmp/copy.apk ./patch_camera_apk.sh   # patch a copy, no install
#   LIBCXX_SO=/path/to/libc++.so ./patch_camera_apk.sh
#
# The APK is modified in place. Re-extract OnePlusCamera.apk from the stock dump
# if you need the pristine file again.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROM_ROOT="${ROM_ROOT:-${1:-$HOME/evox}}"
DEFAULT_APK="$ROM_ROOT/vendor/oplus/camera/proprietary/system_ext/priv-app/OnePlusCamera/OnePlusCamera.apk"
APK="${APK_OVERRIDE:-$DEFAULT_APK}"
KEY_PK8="${KEY_PK8:-$ROM_ROOT/vendor/evolution-priv/keys/testkey.pk8}"
KEY_CERT="${KEY_CERT:-$ROM_ROOT/vendor/evolution-priv/keys/testkey.x509.pem}"
LIBCXX_SO="${LIBCXX_SO:-$HERE/../files/apk/libc++.so}"
BIN="$ROM_ROOT/out/host/linux-x86/bin"
JDK="$ROM_ROOT/prebuilts/jdk/jdk21/linux-x86/bin"
SMALI_DIR="$ROM_ROOT/prebuilts/extract-tools/common/smali"

for f in "$APK" "$KEY_PK8" "$KEY_CERT" "$LIBCXX_SO" "$BIN/zipalign" \
         "$BIN/apksigner" "$JDK/java" "$SMALI_DIR/smali.jar" \
         "$SMALI_DIR/baksmali.jar" "$HERE/patch_smali.py" \
         "$HERE/patch_elf_needed.py"; do
    [[ -e "$f" ]] || { echo "error: missing $f" >&2; exit 1; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "== input =="
md5sum "$APK"
cp -a "$APK" "$WORK/work.apk"

echo "== drop bundled libcutils and stale JAR signature =="
# Note: write the listing to a file instead of piping into `grep -q`. With
# `set -o pipefail`, grep -q exits early, unzip gets SIGPIPE and the pipeline
# status becomes non-zero, which would silently skip the removal below.
DROP_LIBS=(lib/arm64-v8a/libcutils.so)
unzip -Z1 "$WORK/work.apk" > "$WORK/entries.txt"
for lib in "${DROP_LIBS[@]}"; do
    if grep -qx "$lib" "$WORK/entries.txt"; then
        zip -q -d "$WORK/work.apk" "$lib"
    fi
done
if grep -qE '^META-INF/.*\.(SF|RSA|DSA|EC)$|^META-INF/MANIFEST\.MF$' "$WORK/entries.txt"; then
    zip -q -d "$WORK/work.apk" \
        'META-INF/*.SF' 'META-INF/*.RSA' 'META-INF/*.DSA' \
        'META-INF/*.EC' 'META-INF/MANIFEST.MF'
fi

unzip -Z1 "$WORK/work.apk" > "$WORK/entries.txt"
for lib in "${DROP_LIBS[@]}"; do
    if grep -qx "$lib" "$WORK/entries.txt"; then
        echo "error: $lib is still in the APK" >&2
        exit 1
    fi
done

echo "== replace libc++.so (needed by libion.so and vendor libs) =="
# The stock APK already ships an OOS 11-era libc++.so. It shadows the ROM's
# libc++ and lacks symbols that OOS 13-era vendor libraries require, e.g.
#   dlopen failed: cannot locate symbol
#   "_ZNSt3__122__libcpp_verbose_abortEPKcz" referenced by
#   /vendor/lib64/vendor.qti.hardware.camera.postproc@1.0.so
# Always overwrite it with the ROM's libc++ instead of keeping the stock one.
mkdir -p "$WORK/libstage/lib/arm64-v8a"
cp -a "$LIBCXX_SO" "$WORK/libstage/lib/arm64-v8a/libc++.so"
if grep -qx 'lib/arm64-v8a/libc++.so' "$WORK/entries.txt"; then
    zip -q -d "$WORK/work.apk" lib/arm64-v8a/libc++.so
fi
# Native libraries are stored uncompressed for the linker; keep that.
( cd "$WORK/libstage" && zip -q -0 -X "$WORK/work.apk" lib/arm64-v8a/libc++.so )

echo "== retarget libcamera_metadata.so DT_NEEDED =="
mkdir -p "$WORK/libstage/lib/arm64-v8a"
unzip -p "$WORK/work.apk" lib/arm64-v8a/libcamera_metadata.so \
    > "$WORK/libstage/lib/arm64-v8a/libcamera_metadata.so"
python3 "$HERE/patch_elf_needed.py" \
    "$WORK/libstage/lib/arm64-v8a/libcamera_metadata.so" libcutils.so libc.so
zip -q -d "$WORK/work.apk" lib/arm64-v8a/libcamera_metadata.so
( cd "$WORK/libstage" && zip -q -0 -X "$WORK/work.apk" lib/arm64-v8a/libcamera_metadata.so )

echo "== patch smali (zoom ratio, native lib init, SuperClear) =="
mapfile -t DEXES < <(unzip -Z1 "$WORK/work.apk" | grep -E '^classes[0-9]*\.dex$' | sort -V)
(( ${#DEXES[@]} > 0 )) || { echo "error: no classes*.dex in APK" >&2; exit 1; }
SMALI_DIRS=()
for dex in "${DEXES[@]}"; do
    name="${dex%.dex}"
    mkdir -p "$WORK/dexout/$name"
    unzip -p "$WORK/work.apk" "$dex" > "$WORK/dexout/$name/$dex"
    "$JDK/java" -jar "$SMALI_DIR/baksmali.jar" disassemble \
        -o "$WORK/smali/$name" "$WORK/dexout/$name/$dex"
    SMALI_DIRS+=("$WORK/smali/$name")
done
python3 "$HERE/patch_smali.py" "${SMALI_DIRS[@]}"

cp -a "$WORK/work.apk" "$WORK/patched.apk"
# Replace only the dex entries. Do NOT rewrite the whole zip: the native libs
# are stored uncompressed for linker mmap, and recompressing them would break
# the app at runtime (and shrink the APK from ~124 MB to ~82 MB).
for dex in "${DEXES[@]}"; do
    name="${dex%.dex}"
    "$JDK/java" -jar "$SMALI_DIR/smali.jar" assemble \
        "$WORK/smali/$name" -o "$WORK/dexout/$name/$dex"
    zip -q -d "$WORK/patched.apk" "$dex"
    ( cd "$WORK/dexout/$name" && zip -q -X "$WORK/patched.apk" "$dex" )
done
unzip -Z1 "$WORK/patched.apk" | grep -E '^classes.*\.dex$'
for dex in "${DEXES[@]}"; do
    unzip -p "$WORK/patched.apk" "$dex" | md5sum
done

echo "== align stored native libs (page size 4K) =="
"$BIN/zipalign" -p -f 4 "$WORK/patched.apk" "$WORK/aligned.apk"

echo "== sign with ROM testkey (minSdk 29) =="
PATH="$JDK:$PATH" "$BIN/apksigner" sign \
    --key "$KEY_PK8" --cert "$KEY_CERT" \
    --min-sdk-version 29 \
    --v1-signing-enabled false \
    --v2-signing-enabled true \
    --v3-signing-enabled true \
    --v4-signing-enabled false \
    --out "$WORK/signed.apk" "$WORK/aligned.apk"

echo "== verify =="
PATH="$JDK:$PATH" "$BIN/apksigner" verify --verbose --print-certs "$WORK/signed.apk" \
    | sed -n '1,4p;/certificate DN/p;/SHA-256 digest/p'
"$BIN/zipalign" -c -p 4 "$WORK/signed.apk"

unzip -Z1 "$WORK/signed.apk" > "$WORK/entries.txt"
for lib in "${DROP_LIBS[@]}"; do
    if grep -qx "$lib" "$WORK/entries.txt"; then
        echo "error: $lib reappeared after signing" >&2
        exit 1
    fi
done
for lib in lib/arm64-v8a/libc++.so lib/arm64-v8a/libcamera_metadata.so; do
    grep -qx "$lib" "$WORK/entries.txt" || {
        echo "error: $lib missing after signing" >&2; exit 1;
    }
done

if [[ -n "${APK_OVERRIDE:-}" ]]; then
    cp -f "$WORK/signed.apk" "$APK"
    echo "== patched copy =="
    md5sum "$APK"
    echo "done (APK_OVERRIDE set, tree not touched): $APK"
else
    echo "== install =="
    cp "$WORK/signed.apk" "$APK"
    md5sum "$APK"
    echo "done: $APK"
fi
