#!/usr/bin/env python3
"""Apply the OnePlus Camera smali patches used by this port.

Three independent edits, all idempotent:

1. ``OPZoomCameraImpl`` — insert an explicit ``android.control.zoomRatio``
   next to the existing OnePlus ``fScale`` write in
   ``onPrepareCaptureRequest()`` and ``onPreparePreviewCaptureRequest()``.
   The Qualcomm ``MultiFovZoomRatioController`` in
   ``com.qti.chi.override.so`` uses the *standard* ratio to pick the
   ultrawide sensor, so without this 0.6x never leaves the main sensor.

2. ``NativeCameraMetadata.<clinit>`` — call
   ``NativeLibraryKt.loadNativeLibraries()`` first. The class's static
   initialiser calls into the native metadata stubs; if the JNI libraries have
   not been loaded yet the stubs are unimplemented and the app aborts before
   the camera opens.

3. ``OPSuperClearCameraImpl.onCheckSupportingState()`` — return false. The
   OOS 11-era APS ``SuperClear`` unit segfaults in
   ``com.oneplus.camera:pictureProcessing`` on this Android 17 camera stack
   (null dereference inside ``camApsProcess``), which kills the picture
   processing session and surfaces as ``BACKGROUND_SERVICE_ERROR``. Disabling
   the wrapper keeps normal capture (and 2x-8x zoom) working.

Usage: patch_smali.py <smali-dir> [<smali-dir> ...]
"""
import re
import sys
from pathlib import Path

ZOOM_REL = "com/oneplus/camera/hardware/camera2/wrappers/OPZoomCameraImpl.smali"
META_REL = "com/oneplus/camera/next/hardware/camera2/NativeCameraMetadata.smali"
SUPERCLEAR_REL = (
    "com/oneplus/camera/hardware/camera2/wrappers/OPSuperClearCameraImpl.smali"
)

# (debug line, class register, key register, class register, value register)
ZOOM_PATCHES = [
    (479, "p2", "p0", "p2", "p1"),   # onPrepareCaptureRequest
    (482, "v1", "p2", "v1", "p1"),   # onPreparePreviewCaptureRequest
]

SET = ("    invoke-virtual {{p3, {key}, {cls}, {val}}}, Lcom/oneplus/camera/next/"
       "hardware/camera2/CaptureRequestBuilder;->set(Landroid/hardware/camera2/"
       "CaptureRequest$Key;Ljava/lang/Class;Ljava/lang/Object;)Lkotlin/Unit;\n")

CLINIT_CALL = (
    "    .line 1\n"
    "    invoke-static {}, Lcom/oneplus/camera/next/NativeLibraryKt;"
    "->loadNativeLibraries()Z\n"
)


def patch_zoom(text: str) -> tuple[str, bool]:
    changed = False
    for line, cls, key, cls_reg, val in ZOOM_PATCHES:
        set_line = SET.format(key=key, cls=cls_reg, val=val)
        anchor_re = re.compile(
            r"    \.line %d\n    const-class %s, Ljava/lang/Float;\n" % (line, cls)
        )
        matches = list(anchor_re.finditer(text))
        if len(matches) != 1:
            raise SystemExit(
                f"error: zoom anchor at line {line} matched {len(matches)} times"
            )
        match = matches[0]
        set_pos = text.find(set_line, match.end())
        if set_pos == -1:
            raise SystemExit(
                f"error: zoom set() call at line {line} not found after anchor"
            )

        marker = (
            f"sget-object {key}, Landroid/hardware/camera2/CaptureRequest;"
            "->CONTROL_ZOOM_RATIO"
        )
        # The inserted block sits right after the original set() call; detect it
        # there so re-running the patch on an already patched APK is a no-op.
        if marker in text[set_pos:set_pos + len(set_line) + 400]:
            print(f"  zoom: line {line} already patched")
            continue

        insert = (
            "\n"
            f"    {marker}:Landroid/hardware/camera2/CaptureRequest$Key;\n"
            "\n"
            + set_line
        )
        insert_at = set_pos + len(set_line)
        text = text[:insert_at] + insert + text[insert_at:]
        changed = True
        print(f"  zoom: patched line {line} block")

    return text, changed


def patch_clinit(text: str) -> tuple[str, bool]:
    method_re = re.compile(
        r"(\.method static constructor <clinit>\(\)V\n"
        r"    \.(?:locals|registers) [0-9]+\n)"
    )
    match = method_re.search(text)
    if not match:
        raise SystemExit("error: NativeCameraMetadata.<clinit> not found")

    end = text.find(".end method", match.end())
    body = text[match.end():end]
    first = next((ln.strip() for ln in body.splitlines()
                  if ln.strip() and not ln.strip().startswith(("#", ".line"))), "")
    if first.startswith(
        "invoke-static {}, Lcom/oneplus/camera/next/NativeLibraryKt;->"
        "loadNativeLibraries()Z"
    ):
        print("  clinit: already patched")
        return text, False

    text = text[:match.end()] + "\n" + CLINIT_CALL + text[match.end():]
    print("  clinit: moved loadNativeLibraries() to the start")
    return text, True


def patch_superclear(text: str) -> tuple[str, bool]:
    method_re = re.compile(
        r"(\.method protected onCheckSupportingState\(\)Z.*?const/4 p0, 0x)([01])",
        re.DOTALL,
    )
    match = method_re.search(text)
    if not match:
        raise SystemExit("error: OPSuperClearCameraImpl.onCheckSupportingState not found")
    if match.group(2) == "0":
        print("  superclear: already disabled")
        return text, False
    text = text[:match.start(2)] + "0" + text[match.end(2):]
    print("  superclear: onCheckSupportingState -> false")
    return text, True


def main() -> int:
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2

    applied = {"zoom": False, "clinit": False, "superclear": False}
    for root in map(Path, sys.argv[1:]):
        for rel, key, func in (
            (ZOOM_REL, "zoom", patch_zoom),
            (META_REL, "clinit", patch_clinit),
            (SUPERCLEAR_REL, "superclear", patch_superclear),
        ):
            path = root / rel
            if not path.is_file():
                continue
            text = path.read_text()
            new_text, changed = func(text)
            applied[key] = True
            if changed:
                path.write_text(new_text)

    missing = [k for k, v in applied.items() if not v]
    if missing:
        print(f"error: patch targets not found: {', '.join(missing)}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
