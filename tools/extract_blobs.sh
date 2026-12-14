#!/usr/bin/env bash
# Copy the six OnePlus Camera APS/Blurless libraries from a stock dump into the
# device tree's proprietary vendor lib directory.
#
# Usage:
#   ./extract_blobs.sh /path/to/stock/dump [/path/to/rom/root]
#
# The dump root must contain a vendor/lib64 directory (a mounted vendor image,
# an extracted payload, or the dumped tree from another device all work).
# The ROM root defaults to the current directory and must contain
# vendor/oneplus/ebba/proprietary/vendor/lib64.
#
# These blobs are proprietary. Extract them from hardware you own; never
# redistribute them.

set -euo pipefail

SRC="${1:-}"
ROM="${2:-$PWD}"

if [[ -z "$SRC" || ! -d "$SRC" ]]; then
    echo "usage: $0 /path/to/stock/dump [/path/to/rom/root]" >&2
    exit 1
fi

# Accept either <dump>/vendor/lib64 or a directory that *is* vendor/lib64.
if [[ -d "$SRC/vendor/lib64" ]]; then
    VENDOR_LIB64="$SRC/vendor/lib64"
elif [[ -d "$SRC/lib64" ]]; then
    VENDOR_LIB64="$SRC/lib64"
else
    echo "error: no vendor/lib64 or lib64 under $SRC" >&2
    exit 1
fi

DST="$ROM/vendor/oneplus/ebba/proprietary/vendor/lib64"
mkdir -p "$DST"

LIBS=(
    libAlgoProcess.so
    libapsjpeg.so
    libapsexif.so
    libVDBlurless.so
    libVDDualCameraBlurlessAPI.so
    libVDFusionBlurlessAPI_v2.so
)

missing=0
for lib in "${LIBS[@]}"; do
    if [[ -f "$VENDOR_LIB64/$lib" ]]; then
        cp -a "$VENDOR_LIB64/$lib" "$DST/$lib"
        printf '  + %-32s %10s bytes\n' "$lib" "$(stat -c %s "$DST/$lib")"
    else
        printf '  ! %-32s MISSING\n' "$lib" >&2
        missing=$((missing + 1))
    fi
done

echo
if (( missing > 0 )); then
    echo "error: $missing blob(s) not found in $VENDOR_LIB64" >&2
    exit 1
fi

echo "Copied ${#LIBS[@]} blobs into $DST"
echo
echo "Next: add them to device/oneplus/ebba/proprietary-files.txt, append the"
echo "modules from files/vendor/oneplus/ebba/Android.bp.append to"
echo "vendor/oneplus/ebba/Android.bp, and list them in ebba-vendor.mk."
