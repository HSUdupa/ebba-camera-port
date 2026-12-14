# OnePlus Camera port for OnePlus Nord CE 5G (`ebba`) — EvolutionX / Android 17

Full ROM integration of the **OOS 11-era `com.oneplus.camera`** (version 7.6.33,
`versionCode` 27250177, `targetSdk` 29) that ships in the Nord CE 5G stock dump.

This is **not** a ColorOS `com.oplus.camera` / `oplus-framework` port. The
installed app is the older OnePlus camera, so `oplus-framework.jar`,
`PRODUCT_BOOT_JARS`, and the `oplus.permission.*` allowlist are irrelevant. Do
not port those.

> Status: verified on a clean flash of the EvolutionX 17 build under SELinux
> Enforcing. Two more fixes were needed after the earlier bring-up:
> the bundled OOS 11 `libc++.so` was replaced with the ROM platform copy (so
> `LoadApsLibrary()` succeeds) and the app's `opluscamera_app` domain is used
> from `/vendor/priv-app`. Preview at 1x and 2x and JPEG capture work.
>
> Patched APK release asset:
> [`OnePlusCamera-7.6.33-ebba.apk`](https://github.com/HSUdupa/ebba-camera-port/releases/download/camera-7.6.33-v1/OnePlusCamera-7.6.33-ebba.apk)
> (md5 `73e515b40588e81329170a5763465e06`). Proprietary files originate from
> your own stock dump; verify before redistributing.

---

## 1. What actually breaks

The camera is an app-side pipeline: the APK ships its own capture code, but the
heavy APS (image processing) and "Blurless" (multi-frame fusion) stages live in
`/vendor/lib64` as separate shared libraries. They are part of the stock vendor
image and are **not** referenced by the vendor camera HAL, so they were dropped
when this device tree was built from a LineageOS-era vendor blob list.

Several independent failures stack on top of each other:

### 1.1 Missing APS / Blurless libraries

`libAlgoProcess.so` is the app's JNI entry point. It is not bundled in the APK;
it is `dlopen`ed from `/vendor/lib64`. It then `dlopen`s more libraries by
absolute path. Six blobs are required (all from the stock `vendor` image,
`/vendor/lib64`):

| Blob | Size (bytes) | Role |
|---|---|---|
| `libAlgoProcess.so` | 1,660,656 | JNI shim; `dlopen`s the rest by absolute path |
| `libapsjpeg.so` | 356,912 | APS JPEG encode |
| `libapsexif.so` | 226,440 | APS EXIF writer |
| `libVDBlurless.so` | 2,197,496 | Blurless core |
| `libVDDualCameraBlurlessAPI.so` | 2,514,216 | Dual-camera Blurless |
| `libVDFusionBlurlessAPI_v2.so` | 2,126,072 | Fusion Blurless |

Ignoring the full ~257 MB APS set is deliberate: only these six are ever
loaded. Shipping the whole set wastes vendor space for no benefit.

Two details matter when packaging them:

- `libVDFusionBlurlessAPI_v2.so` has `DT_SONAME` `libVDBlurlessAPI_v2.so`
  (filename ≠ SONAME). It must keep its **filename**; disable the build-time
  ELF check for it rather than "fixing" the SONAME.
- `libAlgoProcess.so` resolves its dependencies at runtime on the device. Its
  `DT_NEEDED` list (`libion`, `libPolarrRender`,
  `vendor.qti.hardware.camera.postproc@1.0`, …) only has to be satisfied in
  `/vendor/lib64` at run time, not at build time, so these prebuilts are
  declared without `shared_libs`.

### 1.2 APS `dlopen` failure: the APK's bundled `libcutils.so` shadows `/vendor/lib64`

This is the subtle one. Even after all six blobs are installed and SELinux is
permissive, `dlopen("/vendor/lib64/libAlgoProcess.so")` can fail. The linker log
gives the exact reason:

```
D linker : find_library_internal(ns=vendor-clns-9, task=libcutils.so):
           Already loaded (by soname):
           /vendor/priv-app/OnePlusCamera/OnePlusCamera.apk!/lib/arm64-v8a/libcutils.so
...
D linker : dlopen failed: cannot locate symbol "atrace_get_enabled_tags"
           referenced by "/vendor/lib64/libAlgoProcess.so"
```

The APK bundles its own `lib/arm64-v8a/libcutils.so`. The dynamic linker resolves
`DT_NEEDED libcutils.so` by **SONAME**, and an already-loaded copy wins. That
bundled copy is an old libcutils that does not export
`atrace_get_enabled_tags`; the ROM's `/vendor/lib64/libcutils.so` does. So the
APS blob links against the wrong libcutils and the whole APS load aborts.

The fix is **not** a sepolicy rule (reproduced with `setenforce 0`) and **not** a
missing dependency. Remove the stale `libcutils.so` from inside the APK and
re-sign it; the app then resolves libcutils from `/vendor/lib64`, which is also
the copy the vendor APS blob was built against. Verified safe: no APK native
library uses a symbol that only the bundled libcutils provides, and the ten
libcutils symbols used by the vendor APS closure all exist in
`/vendor/lib64/libcutils.so`. `libc++_shared.so` and `libc++.so` must stay: the
bundled `libion.so` declares `DT_NEEDED libc++.so`, and the app's linker
namespace does not search `/vendor/lib64` (section 1.6). The `libc++.so` copy
itself must be the ROM's, not the stock APK's.

`tools/patch_camera_apk.sh` applies this reproducibly. The APK in the tree is
already patched and re-signed with the ROM testkey (the app has no
`sharedUserId`, and its `com.heytap.shield` signature code only authenticates
*callers* of the camera's services).

### 1.3 SELinux: a vendor-domain app that can read `/vendor/lib64`

The clean solution is to install the app to `/vendor/priv-app` **and** run it in
a dedicated non-coredomain vendor app domain. Installing on `/vendor` is what
puts the process in the vendor linker API domain (`ApiDomainFromPathList`), so
it can see `/vendor/lib64` at all. The domain is what allows the access under
enforcing SELinux.

- `system/sepolicy/private/domain.te` grants
  `allow { domain -coredomain } vendor_file_type:file { read open getattr execute map };`
  and the equivalent for `vendor_file_type:dir`. A coredomain (such as
  `priv_app_36`) is excluded by a `full_treble_only` neverallow, so
  `priv_app_36` can never be allowed to execute vendor blobs from vendor policy.
  Hence the custom non-coredomain domain.
- `seapp_contexts` maps both the main package and its secondary processes to
  `opluscamera_app`. The secondary processes (`:pictureProcessing`,
  `:captureDecision`) get their own SELinux context, so an exact
  `name=com.oneplus.camera` entry is not enough; the prefix entry
  `name=com.oneplus.camera:*` is required. The parser strips the trailing `*`
  and compares `strncasecmp(..., len-1)`
  (`external/selinux/libselinux/src/android/android_seapp.c`).
- Do **not** call `priv_app_domain(opluscamera_app)`: it adds `priv_app_all`,
  whose service/property grants assume a coredomain and trip the
  `full_treble_only` neverallows.
- Do **not** call `hal_client_domain(opluscamera_app, hal_camera)` on this
  non-full-treble device: the macro also puts the app into the `hal_camera`
  attribute itself, and every `allow hal_camera ...` rule then applies to an
  appdomain member and violates `app.te` when the monolithic recovery policy is
  linked. Join only `halclientdomain` and `hal_camera_client`. That grants the
  post-processing HIDL `hwservice_manager find`
  (`vendor_hal_camera_postproc_hwservice`) and the binder/fd client access
  without pulling in the HAL server-side rules. Add the memfd read/write/map
  rules against `hal_camera_server` explicitly.
- `get_prop(opluscamera_app, camera_config_prop)` covers the public
  `camera.disable_*` feature flags. The `persist.camera.*` debug props are
  labeled `exported_system_prop`, which `domain.te` already grants every domain
  via `get_prop(domain, exported_system_prop)`.

### 1.4 Hardware JPEG encoder crash

With the picture pipeline finally reaching the encoder, the legacy app crashes
in the vendor HW-JPEG path (`JPEG HW encode` / `libjpeg*`). The stock OOS system
image works around this by forcing the software encoder:

```
vendor.camera.algo.jpeghwencode=0
```

Stock ships this in `system/build.prop` (line 181 of the OOS 11 dump), so the
port does the same. Do **not** put it on `vendor_default_prop`: even a
non-coredomain app cannot read `vendor_internal_property_type`, and the property
would land in the wrong partition anyway. Map it to `camera2_extensions_prop`
(`system_vendor_config_prop`) instead — `appdomain` already has
`get_prop(appdomain, camera2_extensions_prop)`, and `init` may set it.

### 1.5 Feature-gating properties

The app checks several properties that the stock ROM sets. They are set through
`system.prop` (see `files/device/oneplus/sm7250-common/system.prop`):

```
ro.opcamera.support=true
persist.camera.privapp.list=...,com.oneplus.camera
persist.vendor.camera.privapp.list=...,com.oneplus.camera
vendor.camera.aux.packagelist=...,com.oneplus.camera
vendor.camera.algo.jpeghwencode=0
```

The `*privapp.list` properties are what Qualcomm's camera stack consults when
deciding whether a privileged app may be treated as a camera client; without
them the app can open the camera and preview, but still fails at capture time
with a vendor-tag/`ParamService` error.

### 1.6 Remaining APK-side runtime blockers

With the blobs present and libcutils unshadowed, three more app-side issues had
to be fixed before the camera stayed open:

1. **The stock `libc++.so` must be replaced, not kept.** The app's linker
   namespace does not include `/vendor/lib64`, so `libion.so`'s
   `DT_NEEDED libc++.so` cannot be satisfied from the vendor partition, and
   `dlopen` fails with
   `library "libc++.so" not found ... libion.so`. `libc++_shared.so` has a
   different SONAME and does not satisfy it. The stock APK's own `libc++.so` is
   OOS 11-era and shadows the ROM's; OOS 13-era vendor libraries then fail with
   `cannot locate symbol "_ZNSt3__122__libcpp_verbose_abortEPKcz" referenced by
   /vendor/lib64/vendor.qti.hardware.camera.postproc@1.0.so`, which makes
   `LoadApsLibrary()` fail and the activity finish itself. The script therefore
   always overwrites `lib/arm64-v8a/libc++.so` with the ROM platform copy from
   `files/apk/libc++.so`.

2. **`libcamera_metadata.so` declares a bogus `DT_NEEDED libcutils.so`.** Even
   after the APK copy is removed, this bundled library pulls in the *system*
   libcutils (which needs libbase/libc++), which fails in the app's namespace
   and aborts `NativeLibraryKt.loadNativeLibraries()`. The library imports no
   libcutils symbol; `tools/patch_elf_needed.py` rewrites that one `.dynstr`
   entry to `libc.so` in place.

3. **`NativeCameraMetadata.<clinit>` uses the JNI stubs before loading the
   libraries.** The stock static initialiser calls
   `NativeLibraryKt.loadNativeLibraries()` only at the *end*; earlier code in
   the same initialiser reaches the native metadata stubs, which are
   unimplemented until then. The smali patch moves the call to the first
   instruction.

4. **`com.oneplus.camera.CAMERA_SERVICE` is not defined by any vendor blob.**
   `CameraActivity.getRequiredPermissions()` calls
   `PackageManager.getPermissionInfo()` and aborts `onResume` with
   `NameNotFoundException`. It is declared as `signature|privileged` in
   `OplusPermStub` (`vendor/oplus/camera/perm_stub/AndroidManifest.xml`) and
   mirrored in `oplus-camera-permissions.xml`; the app is installed privileged,
   so it is granted. The permission is also added to the app's privapp
   allowlist (`proprietary/system_ext/etc/permissions/com.oneplus.camera.xml`)
   so the grant is clean even when `ro.control_privapp_permissions=enforce`.

5. **The OOS 11 APS `SuperClear` unit segfaults.** On this Android 17 camera
   stack, `com.oneplus.camera:pictureProcessing` dies with a null dereference in
   `camApsProcess()` while processing a `SuperClear` session, which the app
   surfaces as `BACKGROUND_SERVICE_ERROR` and closes the activity. The smali
   patch makes `OPSuperClearCameraImpl.onCheckSupportingState()` return false,
   so normal (multi-frame APS) capture is used instead. This is what makes
   2x-10x reliable.

---

## 2. Files changed

Contents of this package:

```
files/device/oneplus/sm7250-common/system.prop
files/device/oneplus/sm7250-common/sepolicy/private/property_contexts
files/device/oneplus/sm7250-common/sepolicy/vendor/opluscamera_app.te
files/device/oneplus/sm7250-common/sepolicy/vendor/seapp_contexts
files/vendor/oneplus/ebba/Android.bp.append
files/apk/libc++.so          # platform libc++ used to replace the stock copy
tools/extract_blobs.sh      # copy the 6 blobs from a stock dump
tools/patch_camera_apk.sh   # full APK patch pipeline (libs + smali + sign)
tools/patch_smali.py        # zoom ratio, native-lib init, SuperClear disable
tools/patch_elf_needed.py   # retarget libcamera_metadata DT_NEEDED
tools/verify.sh             # end-to-end device check (optional --capture)
docs/investigation.md       # evidence, prototype rules, rejected approaches
```

All paths are relative to the ROM root.

### 2.1 Blob manifest — `device/oneplus/ebba/proprietary-files.txt`

Add the six libraries to the vendor lib list (near `libPolarrRender.so`):

```
vendor/lib64/libAlgoProcess.so
vendor/lib64/libPolarrRender.so
vendor/lib64/libVDBlurless.so
vendor/lib64/libVDDualCameraBlurlessAPI.so
vendor/lib64/libVDFusionBlurlessAPI_v2.so
vendor/lib64/libapsexif.so
vendor/lib64/libapsjpeg.so
vendor/lib64/libarcsoft_beautyshot.so
```

Remove the unused face-unlock blob (it was the only consumer of ~60 MB of vendor
space, and the face-unlock service is disabled in `device.mk`):

```
# delete this line
odm/lib64/libstfaceunlockocl.so:vendor/lib64/libstfaceunlockocl.so
```

`libstfaceunlockocl.so` has no dependants in the tree (`readelf -d` on every
other blob shows no `NEEDED` entry for it) and `OPFaceUnlock` is not installed.

### 2.2 Prebuilt modules — `vendor/oneplus/ebba/Android.bp`

`Android.bp` is generated by `extract-utils`; editing `proprietary-files.txt`
alone does not create modules. Append one module per library (see
`files/vendor/oneplus/ebba/Android.bp.append`). Each is:

```
cc_prebuilt_library_shared {
    name: "libAlgoProcess",
    owner: "oneplus",
    check_elf_files: false,
    strip: {
        none: true,
    },
    target: {
        android_arm64: {
            srcs: [
                "proprietary/vendor/lib64/libAlgoProcess.so",
            ],
        },
    },
    compile_multilib: "64",
    prefer: true,
    soc_specific: true,
}
```

`check_elf_files: false` is required because the blobs are shipped without
declaring `shared_libs`, and because `libVDFusionBlurlessAPI_v2.so` has a
SONAME that does not match its filename.

Also delete the now-unused `libstfaceunlockocl` module.

### 2.3 Package list — `vendor/oneplus/ebba/ebba-vendor.mk`

Add the names to `PRODUCT_PACKAGES` next to `libPolarrRender`, and remove
`libstfaceunlockocl`:

```
    libAlgoProcess \
    libPolarrRender \
    libVDBlurless \
    libVDDualCameraBlurlessAPI \
    libVDFusionBlurlessAPI_v2 \
    libapsexif \
    libapsjpeg \
    libarcsoft_beautyshot \
```

`ebba-vendor.mk` is also generated from `proprietary-files.txt`. If you re-run
extraction, regenerate it instead of re-editing it by hand.

### 2.4 SELinux — `device/oneplus/sm7250-common/sepolicy/vendor/`

Two files are required; the old prototype `priv_app.te` must be deleted so it
cannot re-add coredomain rules:

- `opluscamera_app.te` — declares the non-coredomain app domain, the
  `app_domain()`/`net_domain()` basics, the exempt service list, the manual
  `halclientdomain` + `hal_camera_client` membership, the HAL-server memfd
  rules, and `get_prop(..., camera_config_prop)`. The file contains comments
  explaining why `priv_app_domain()` and `hal_client_domain()` must not be used
  here.
- `seapp_contexts` — must map both package names and the worker-process prefix,
  because SELinux labels each Android process separately:

  ```
  user=_app isPrivApp=true name=com.oneplus.camera      domain=opluscamera_app type=privapp_data_file levelFrom=user
  user=_app isPrivApp=true name=com.oneplus.camera.service domain=opluscamera_app type=privapp_data_file levelFrom=user
  user=_app isPrivApp=true name=com.oneplus.camera:*    domain=opluscamera_app type=privapp_data_file levelFrom=user
  ```

  The `com.oneplus.camera.service` line is vestigial (that package is not
  shipped, section 2.7) but harmless; keep it in case the service is ever
  platform-signed and installed.

The directory is already on `BOARD_VENDOR_SEPOLICY_DIRS`, so no build plumbing
is needed. Validate before flashing: the neverallow `checkpolicy` conf must
report 0 violations, and the monolithic recovery policy must link with 0
neverallows (`secilc`), because that is where the non-full-treble `hal_camera`
attribute traps show up.

### 2.5 Property context — `device/oneplus/sm7250-common/sepolicy/private/property_contexts`

`files/device/oneplus/sm7250-common/sepolicy/private/property_contexts`:

```
ro.opcamera.support                u:object_r:camera2_extensions_prop:s0 exact bool
vendor.camera.algo.jpeghwencode    u:object_r:camera2_extensions_prop:s0 exact int
```

`sepolicy/private` is already on `SYSTEM_EXT_PRIVATE_SEPOLICY_DIRS`.

Why `camera2_extensions_prop` and not a new vendor property type:

- `appdomain` already has `get_prop(appdomain, camera2_extensions_prop)`
  (`system/sepolicy/private/app.te`), so the camera app can read it with no new
  rule.
- It is a `system_vendor_config_prop`, which `init` is allowed to set from
  `/system/build.prop`.
- Granting an app domain read access to a vendor-internal property type would
  trip a build-time `neverallow` (`coredomain` ×
  `vendor_internal_property_type`), so `vendor_default_prop` is not an option.

Only map the two properties above in this file. The `persist.camera.*` debug
props read by APS (including `persist.camera.privapp.list`) are already mapped
to `exported_system_prop` by
`hardware/oplus/sepolicy/qti/private/property_contexts`. That type is a member
of `system_public_prop`, and `system/sepolicy/private/domain.te` grants
`get_prop(domain, exported_system_prop)`, so the camera app can read them with no
new rule. Do not duplicate either set of entries.

### 2.6 System properties — `device/oneplus/sm7250-common/system.prop`

`files/device/oneplus/sm7250-common/system.prop` carries the camera props. Wire
it in `device/oneplus/sm7250-common/BoardConfigCommon.mk`:

```make
# Properties
TARGET_SYSTEM_PROP += $(COMMON_PATH)/system.prop
TARGET_SYSTEM_EXT_PROP += $(COMMON_PATH)/system_ext.prop
```

`TARGET_SYSTEM_PROP` feeds `/system/build.prop`, matching where stock OOS puts
`vendor.camera.algo.jpeghwencode`.

### 2.7 The app itself — `vendor/oplus/camera`

The APK is imported as a privileged **vendor** prebuilt (`vendor: true`), which
is what selects the vendor linker API domain:

```make
# vendor/oplus/camera/camera.mk
PRODUCT_PACKAGES += \
    OnePlusCamera \
    libsingle_camera_bokeh_native \
    privapp-permissions-oneplus-camera \
    oplus-camera-permissions \
    OplusPermStub
```

inherited from `device/oneplus/sm7250-common/common.mk`:

```make
$(call inherit-product-if-exists, vendor/oplus/camera/camera.mk)
```

`vendor/oplus/camera/Android.bp` also carries a prominent comment: the APK in
the tree is **modified**, not pristine. It is produced by
`tools/patch_camera_apk.sh`: bundled `libcutils.so` removed, `libc++.so`
replaced with the ROM platform copy, `libcamera_metadata.so`'s bogus
`DT_NEEDED` retargeted, smali patched (zoom
ratio, native-library init, `SuperClear` disabled), and re-signed with the ROM
testkey (sections 1.2 and 1.6). If the APK is ever replaced with a fresh file
from the stock dump, re-run the script or APS/capture will fail again.

`privapp-permissions-oneplus-camera` installs
`proprietary/system_ext/etc/permissions/com.oneplus.camera.xml`; it allowlists
`com.oneplus.camera.CAMERA_SERVICE` in addition to the stock permissions so the
grant is clean under `ro.control_privapp_permissions=enforce`.

`OnePlusCameraService` is **not** shipped. It declares
`android:sharedUserId="android.uid.system"` but is signed with the OnePlus
release key, so PackageManager rejects it at boot. Making it run would require
platform-signing an OEM service (full system UID), which is not worth it: the
camera logs `Fail to open camera service` but preview and still capture work.

There is **no** framework jar and **no** boot-classpath entry in this port.

---

## 3. Building and flashing

```bash
source build/envsetup.sh
lunch evolution_ebba-userdebug

# Fast policy + prebuilt check first:
m sepolicy OnePlusCamera libAlgoProcess

# Full image + OTA:
m evolution
```

Then flash `vendor.img` (new blobs) and `system.img` (build.prop) — or the whole
OTA. First boot must be a clean, enforcing boot with no Magisk prop/overlay
modules active.

### Remove the old Magisk workarounds first

If you prototyped this with Magisk, disable/remove:

- `opcam_props` — superseded by `system.prop`
- `opcam_aps` — superseded by the six prebuilt blobs

and clear the manually set property so the shipped value is what gets tested:

```bash
adb shell su -c 'resetprop --delete persist.vendor.camera.algo.jpeghwencode'
```

The six `.so` files must not also be pushed into `/vendor/lib64` by a module;
the build now owns them.

---

## 4. Verification

`tools/verify.sh` checks the whole chain from a connected device:

```bash
./tools/verify.sh
```

Manual checks:

```bash
# Blobs installed and labelled as vendor_file
adb shell ls -l /vendor/lib64/libAlgoProcess.so /vendor/lib64/libVDBlurless.so
adb shell ls -Z /vendor/lib64/libAlgoProcess.so

# Property present in system build.prop
adb shell getprop vendor.camera.algo.jpeghwencode      # -> 0
adb shell getprop ro.opcamera.support                  # -> true

# App location and domain: main process AND :pictureProcessing/:captureDecision
# must all be opluscamera_app
adb shell pm path com.oneplus.camera
adb shell "su 0 ps -A -Z -o PID,NAME" | grep oneplus.camera

# APS actually loaded in the picture-processing process (not just present on disk)
adb shell "su 0 logcat -d | grep -E 'Cannot load APS|dlopen failed.*AlgoProcess'"
for p in $(adb shell ps -A -o PID,NAME | grep oneplus.camera | awk '{print $1}'); do
    adb shell "su 0 grep -l libAlgoProcess /proc/$p/maps"
done

# Capture
adb shell am start -a android.media.action.IMAGE_CAPTURE
adb shell ls -l /sdcard/DCIM/Camera | tail
```

Expected result: a `3472x4624` JPEG of roughly 6.5 MB (main sensor), with no
`avc: denied` for `opluscamera_app` in `dmesg`, no `Cannot load APS library`
line, and no HW-JPEG crash in logcat.

Reference success from the working device:

```
11:22  /sdcard/DCIM/Camera/IMG_...jpg   3472x4624   6,552,068 bytes
```

---

## 5. Non-blocking residuals

These appear in logcat but do not stop capture. Fix only if a specific mode
misbehaves:

| Symptom | Meaning |
|---|---|
| `hidden API ... CameraDevice#setVendorStreamConfigMode(int)` | app targets SDK 29; blocked hidden API, falls back |
| `ParamService ... find` denial | vendor tag service unavailable; affects some vendor tags |
| `isPreviewFrameDropped` vendor tag missing | cosmetic; preview still works |
| missing `ANDROID_JPEG_GPS_COORDINATES` / `ANDROID_JPEG_GPS_TIMESTAMP` | GPS EXIF may be blank |
| battery-temp sysfs denial | thermal gating disabled; no functional impact |

Do not widen SELinux to chase these; each is an app-version limitation, not a
port bug.

---

## 6. Why the common "OOS camera port" recipes do not apply

- **No `oplus-framework.jar`.** That is only needed by `com.oplus.camera`
  (ColorOS 12+). This app is a self-contained OnePlus APK.
- **No boot-jar / `PRODUCT_BOOT_JARS`.** Same reason.
- **No platform re-signing for permissions.** All permissions the app actually
  needs are privileged or normal; the signature-level `com.oneplus.camera.*`
  permissions are optional for capture. The APK is re-signed with the ROM
  testkey only because the bundled `libcutils.so` has to be removed
  (section 1.2), not to grant anything.
- **No "flash the full APS blob set" step.** Six libraries are sufficient; the
  rest is dead weight and cannot fit in the 910 MB vendor image without
  evicting working blobs.
- **No live `magiskpolicy` rules.** The sepolicy above is the build-time
  equivalent of the prototype rules and survives a clean enforcing boot.

## 7. Ultrawide (0.6x) and 1x

The stock app only expresses zoom through OnePlus vendor metadata (`fScale`,
`ZoomMode`, `IZOOMsnapshot`) and `SCALER_CROP_REGION`. The Qualcomm
`MultiFovZoomRatioController` in `com.qti.chi.override.so` uses the *standard*
`android.control.zoomRatio` to choose the physical sensor, so 0.6x stayed on the
main sensor. Two changes are required:

1. **Framework** — `frameworks/av/services/camera/libcameraservice/device3/ZoomRatioMapper.{h,cpp}`.
   The vendor HAL does not advertise `ANDROID_CONTROL_ZOOM_RATIO_RANGE`, so the
   framework normally folds the app zoom into the crop region and erases
   `CONTROL_ZOOM_RATIO`. For logical OnePlus SAT cameras (both
   `LOGICAL_MULTI_CAMERA_PHYSICAL_IDS` and the
   `com.oneplus.camera2.staticMeta.availableMinDigitalZoom` vendor tag
   `0x808a0005` present), a **below-1.0** ratio is kept and passed to the HAL so
   the MultiFov controller can select the ultrawide sensor. Ratios of 1.0 and
   above deliberately keep the stock legacy path and are folded into
   `SCALER_CROP_REGION`; these HALs ignore an unfolded `CONTROL_ZOOM_RATIO`, so
   the fold is what makes 1x and 2x-10x work at all.
2. **APK** — `tools/patch_smali.py` inserts `CONTROL_ZOOM_RATIO` into
   `OPZoomCameraImpl.onPrepareCaptureRequest()` and
   `onPreparePreviewCaptureRequest()` next to the existing `fScale` write.

Do **not** force `OPZoomCameraImpl.isZoomRatioAsCaptureRequest()` to true.
That makes `ZoomCameraImpl.setZoomCaptureRequest()` set only
`CONTROL_ZOOM_RATIO` and skip `SCALER_CROP_REGION`. At exactly 1x the framework
erases the ratio (or, on a stock framework, does not synthesize a crop), so the
HAL receives a request with no crop and falls back to the wide FOV: the camera
then appears to switch only between 0.6x and 2x. The direct insertion above is
sufficient and keeps the stock crop behaviour.

`tools/patch_camera_apk.sh` applies the library fixes and all smali patches
reproducibly, and the APK in the tree is the patched, release-testkey-signed
result.

### 7.1 Verified live: the APK alone is not enough

The patched APK was bind-mounted over `/vendor/priv-app/OnePlusCamera` on the
stock-framework flash and tested end to end:

- 1x is correct (main sensor, `fScale=1.0`, full-array crop, EXIF 4.73 mm).
- 2x works.
- 0.6x still uses the main sensor. The request shows `fScale=0.66` but the dump
  reports `android.control.zoomRatio=1.0` and full-array crop, and the 0.6x
  capture is pixel-identical in framing to 1x (NCC 0.997 at scale 1.00, EXIF
  focal length also 4.73 mm).

So the framework `ZoomRatioMapper` change is mandatory for true ultrawide, and
it reaches the device only through a rebuilt `cameraserver` in the ROM image.
The APK change by itself only restores 1x and keeps 2x working.

### 7.2 Verified live: 2x-10x and the SuperClear crash (2026-12-11)

Tested with the fully patched APK from `tools/patch_camera_apk.sh`
(`6ea8e2fd…`) on a live install, SELinux permissive (a `/data/app` install
cannot get the `opluscamera_app` domain; that still needs the boot from
`/vendor/priv-app`).

Zoom gesture on this UI: tap the right-hand zoom-pill button for 2x
(`fScale=2.0`, crop `[2312 1736 4624 3472]`), or pinch out on the preview for
fractional ratios. A synthetic two-pointer pinch (sendevent on
`/dev/input/event1`) reached `fScale=6.41`, crop `[3902 2930 1443 1084]`.

Results:

| Ratio | `fScale` | `SCALER_CROP_REGION` (x y w h) | JPEG |
|---|---|---|---|
| 1x | 1.0 | `0 0 9248 6944` | 3472x4624, ~3.2 MB |
| 2x | 2.0 | `2312 1736 4624 3472` | 3472x4624, ~5.8 MB |
| 6.41x | 6.41 | `3902 2930 1443 1084` | 3472x4624, ~5.3 MB |

All three captures completed and the activity stayed in the foreground.

Before `OPSuperClearCameraImpl` was disabled, every capture at 2x (and above)
crashed `com.oneplus.camera:pictureProcessing`:

```
Aps20PictureProcessingService: onSetupSession() - Processing units: [SuperClear, DistortionCorrection]
F libc: Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0
       ... name: Thread-3 >>> com.oneplus.camera:pictureProcessing <<<
E OPCamera2CoreImpl/4: notifyError() - error: BACKGROUND_SERVICE_ERROR
```

The 1x path happened not to hit the `SuperClear` unit; 2x uses the logical
dual-camera stream set (`Camera:0` + `Camera:2`) and always did. Disabling the
wrapper makes the app fall back to the normal capture path and removes the
crash without touching the vendor APS libraries.
