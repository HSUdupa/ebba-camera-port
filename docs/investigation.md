# Investigation log — why the camera failed and how it was proven

Kept for future maintainers so the reasoning does not have to be rediscovered.

## Environment

| Item | Value |
|---|---|
| Device | OnePlus Nord CE 5G, `ebba`, model EB2101 |
| ROM | EvolutionX, Android 17 (`ro.build.version.sdk=37`), user build, SELinux enforcing |
| App | `com.oneplus.camera` 7.6.33 (`versionCode` 27250177), `targetSdk` 29 |
| App path | `/vendor/priv-app/OnePlusCamera/OnePlusCamera.apk` (installed with `vendor: true`) |
| App domain | `u:r:opluscamera_app:s0` for the main process and `:pictureProcessing` / `:captureDecision` |
| Camera provider | Qualcomm legacy HIDL (`2.4`/`2.5`) plus the postproc HIDL service |

This is a non-full-treble device: `/vendor` comes from the OOS 11 dump while
`/system` is the Android 17 ROM. That matters for the SELinux traps below.

## Symptom

The app installed, launched, and opened the viewfinder. Pressing the shutter
either did nothing or produced no processed photo. Two unrelated failures were
stacked on top of each other:

1. the APS/Blurless blobs were missing and, even when present, the app could not
   read/execute `/vendor/lib64` under SELinux; and
2. after that was fixed, `dlopen("/vendor/lib64/libAlgoProcess.so")` still failed
   because the APK's own `libcutils.so` shadowed the vendor copy.

## Failure 1 — missing blobs + SELinux (historical)

Representative denials from the first prototype (PIDs and timestamps trimmed):

```
avc: denied { read open } for pid=... comm="oneplus.camera"
  path="/vendor/lib64/libAlgoProcess.so" ... tclass=file
avc: denied { execute } ... path="/vendor/lib64/libVDBlurless.so" ...
avc: denied { read } ... scontext=u:r:priv_app_36:s0
  tcontext=u:object_r:vendor_file:s0 tclass=dir
avc: denied { find } ... scontext=u:r:priv_app_36:s0
  tcontext=u:object_r:vendor_hal_camera_postproc_hwservice:s0
  tclass=hwservice_manager
```

With a throwaway Magisk module that overlaid the six blobs and these live rules:

```
allow priv_app_36 vendor_file dir { read open }
allow priv_app_36 vendor_file file { read getattr map execute open execute_no_trans }
allow priv_app_36 vendor_hal_camera_postproc_hwservice hwservice_manager { find }
```

a full-resolution capture succeeded (`3472x4624`, `6,552,068` bytes). That proved
the blobs and the permission set, but the `priv_app_36` approach cannot be
shipped on a clean enforcing boot (see below).

## Failure 2 — APS `dlopen` and the bundled `libcutils.so`

After moving the app to `/vendor/priv-app` and into `opluscamera_app`, the app
still logged:

```
E APS    : LoadApsLibrary() - Cannot load APS library
E Aps20  : Setup() - Cannot load APS library
```

The same failure happened with `setenforce 0`, so it was not SELinux. The actual
reason only appears with linker debug logging
(`setprop debug.ld.all dlopen,dlerror`; on this user build the app processes are
non-dumpable, so `/proc/sys/fs/suid_dumpable` also had to be set to `1`):

```
D linker : find_library_internal(ns=vendor-clns-9, task=libcutils.so):
           Already loaded (by soname):
           /vendor/priv-app/OnePlusCamera/OnePlusCamera.apk!/lib/arm64-v8a/libcutils.so
...
D linker : dlopen failed: cannot locate symbol "atrace_get_enabled_tags"
           referenced by "/vendor/lib64/libAlgoProcess.so"
E APS    : LoadApsLibrary() - Cannot load APS library
```

`libAlgoProcess.so` needs `atrace_get_enabled_tags` (and the other `atrace_*`
bodies). The ROM's `/vendor/lib64/libcutils.so` exports them. The APK bundles an
older `lib/arm64-v8a/libcutils.so` that does not, and the linker resolves
`DT_NEEDED libcutils.so` by SONAME to the already-loaded APK copy. The `DT_NEEDED`
comes from the APK's own `libcamera_metadata.so`; it does not actually use any
libcutils symbol, it just declares the dependency.

Static analysis was misleading: host `readelf` showed every dependency present,
and `linker64 --list /vendor/lib64/libAlgoProcess.so` exited 0 — but that ran in
the system/default linker namespace, not the app's `vendor-clns`, and with a
different already-loaded libcutils.

Fix: remove `lib/arm64-v8a/libcutils.so` from the APK and re-sign it, so the app
resolves libcutils from `/vendor/lib64`. This was verified safe by symbol-set
comparison:

- no APK native library uses a symbol that only the bundled libcutils provides;
- the ten libcutils symbols used by the vendor APS closure are all present in
  `/vendor/lib64/libcutils.so`.

`tools/patch_camera_apk.sh` performs the removal, `zipalign -p 4`, and signing
with the ROM testkey. The app has no `sharedUserId`; its `com.heytap.shield`
signature code verifies *callers* of the camera's services, not the camera APK
itself.

After the libcutils shadowing was fixed, three more blockers surfaced and were
fixed in the same pipeline:

- **`libc++.so` must stay in the APK.** Removing it breaks `libion.so`:
  `dlopen failed: library "libc++.so" not found ... libion.so`. The app's
  linker namespace does not search `/vendor/lib64`, and `libc++_shared.so` has
  a different SONAME. The stock APK already ships `libc++.so`; keep it.
- **`libcamera_metadata.so`'s bogus `DT_NEEDED libcutils.so`** still pulls in
  the system libcutils chain after the APK copy is gone, which fails the app's
  namespace and aborts `NativeLibraryKt.loadNativeLibraries()`. The library
  imports no libcutils symbol, so `tools/patch_elf_needed.py` rewrites the
  `.dynstr` entry to `libc.so`.
- **`NativeCameraMetadata.<clinit>` calls the JNI stubs before
  `loadNativeLibraries()`.** The stock code calls it at the end of the static
  initialiser, after code that already needs the native metadata; the smali
  patch moves the call to the top.
- **`com.oneplus.camera.CAMERA_SERVICE` is undeclared.** `CameraActivity`
  queries it and throws `NameNotFoundException` out of `onResume`. It is now
  declared `signature|privileged` in `OplusPermStub` and in
  `oplus-camera-permissions.xml`.

## SELinux facts established (final architecture)

- Installing the app to `/vendor/priv-app` is what puts its linker namespace in
  the vendor API domain, so it can see `/vendor/lib64` at all.
- `system/sepolicy/private/domain.te` grants
  `allow { domain -coredomain } vendor_file_type:file { read open getattr execute map };`.
  `priv_app_36` is a coredomain and is excluded by a `full_treble_only`
  neverallow, so vendor policy can never give it this access.
- Therefore the camera runs in `opluscamera_app`, a dedicated non-coredomain
  vendor app domain (`device/.../sepolicy/vendor/opluscamera_app.te`).
- Secondary processes are labelled separately. `seapp_contexts` needs the prefix
  `name=com.oneplus.camera:*` in addition to the exact package name; the parser
  strips the trailing `*` and compares `strncasecmp(..., len-1)`
  (`external/selinux/libselinux/src/android/android_seapp.c`).
- Do not use `priv_app_domain(opluscamera_app)`: it adds `priv_app_all`, whose
  grants assume a coredomain and trip `full_treble_only` neverallows.
- Do not use `hal_client_domain(opluscamera_app, hal_camera)` on this device: the
  non-full-treble macro also puts the app into the `hal_camera` attribute, so
  every `allow hal_camera ...` rule applies to an appdomain member and violates
  `app.te` when the monolithic recovery policy is linked. Join only
  `halclientdomain` + `hal_camera_client` and add the HAL-server memfd rules.
- `neverallow { domain -hal_camera_client -hal_camera_server }
  vendor_hal_camera_postproc_hwservice:hwservice_manager find` is why the app
  must stay in `hal_camera_client`.
- `camera_config_prop` (public `system_vendor_config_prop`) covers
  `camera.disable_*`. `exported_system_prop` (which includes `persist.camera.*`)
  is already readable by every domain via `get_prop(domain, exported_system_prop)`
  in `domain.te`.
- Policy validation used the generated `sepolicy_neverallows.checkpolicy.conf`
  (0 violations) **and** the monolithic recovery `secilc` link, because the
  `hal_camera` attribute traps only show up there.

## Magisk prototype (discarded)

Two throwaway modules were used while iterating; neither is needed anymore:

- `opcam_aps` — overlaid 3 of the 6 APS libraries into `/vendor/lib64`
- `opcam_props` — set `ro.opcamera.support`, `persist.camera.privapp.list`,
  `persist.vendor.camera.privapp.list`, `vendor.camera.aux.packagelist`

The build now owns the blobs, the properties, and the policy. No live
`magiskpolicy` rules and no `resetprop` are required.

## Things that were tried and rejected

| Idea | Why rejected |
|---|---|
| Port `oplus-framework.jar` + boot classpath | Wrong app generation (`com.oneplus.camera`, not `com.oplus.camera`) |
| Run the app as `priv_app_36` | Coredomain cannot be allowed to execute vendor blobs (full_treble neverallow) |
| `priv_app_domain(opluscamera_app)` | Adds `priv_app_all`, trips service/property neverallows |
| `hal_client_domain(..., hal_camera)` here | Non-full-treble macro adds the app to `hal_camera`; violates `app.te` |
| Add SELinux rules for `atrace_get_enabled_tags` | Not a SELinux denial; it is a linker SONAME shadowing problem |
| Re-sign the APK with platform keys for permissions | Not needed; the APK is re-signed with the testkey only to drop the bundled libcutils |
| Keep the APK's bundled `libcutils.so` | It shadows the vendor libcutils and lacks `atrace_get_enabled_tags` |
| Ship the full ~257 MB APS blob set | Only 6 libs are loaded; vendor image has no room |
| `allow priv_app vendor_default_prop:file read` | Build-time `neverallow` for vendor-internal properties |
| Patch SELinux at boot with Magisk | Must work on a clean enforcing boot |
| Keep hardware JPEG | Crashes the legacy app on this platform; stock forces SW JPEG |

## How the six blobs were identified

1. `strings`/`readelf` on `libAlgoProcess.so` to get `DT_NEEDED` and the
   absolute `dlopen` paths.
2. Diffing the installed vendor image against the stock OOS vendor dump
   (`/vendor/lib64`) for those names.
3. Reading the app's `dlopen` error chain from `logcat` while reproducing the
   failure.
4. Adding only the missing names, then confirming no new library is requested.

The stock dump also contains `libVDSuperPhotoAPI.so`, which `libAlgoProcess`
tries to `dlopen`; it is optional and its absence does not affect normal photo
capture, so it was not shipped (vendor space is tight).

## If it regresses

```
# app and workers must all be opluscamera_app
adb shell "su 0 ps -A -Z -o PID,NAME" | grep oneplus.camera

# APS must load when a capture is processed
adb shell "su 0 logcat -d" | grep -E 'Cannot load APS|dlopen failed.*AlgoProcess'
for p in $(adb shell ps -A -o PID,NAME | grep oneplus.camera | awk '{print $1}'); do
    adb shell "su 0 grep -l libAlgoProcess /proc/$p/maps"
done
```

If the APK was replaced with a fresh stock copy, re-run
`tools/patch_camera_apk.sh`; the symptom is the `atrace_get_enabled_tags`
`dlopen` failure above.

## Ultrawide (0.6x) does not switch lenses

Symptom: tapping the 0.6x control changes `fScale` to 0.66 but preview and
capture keep using the main sensor (`ZoomActiveCamera=[0]`,
`SensorName=n2_ov64b40_main`).

### What the app sends

`OPZoomCameraImpl.onPreparePreviewCaptureRequest()` and
`onPrepareCaptureRequest()` set the OnePlus zoom metadata:

- `com.oneplus.camera2.metadata.fScale (808b000c)` = 0.66
- `ZoomMode (808b000e)` = 0, `IZOOMsnapshot (808b0018)` = 0
- `SCALER_CROP_REGION` = full active array for 0.6x

After patching the app to also set `CaptureRequest.CONTROL_ZOOM_RATIO` to the
same value, the HAL request still had no `android.control.zoomRatio`, while the
crop region was rewritten to exactly the active array (`9248x6944`). That is
the signature of `ZoomRatioMapper::updateCaptureRequest()` taking its
"legacy HAL" path: it folds the ratio into the crop and erases the key.

### Root cause

The vendor HAL's static metadata has no `ANDROID_CONTROL_ZOOM_RATIO_RANGE`
(higher bit: the framework *adds* `zoomRatioRange=[1.0,10.0]`,
`zoomRatio` request/result keys, and `zoomMethod`). So
`CameraProviderManager::supportNativeZoomRatio()` is false and
`ZoomRatioMapper` strips every explicit app zoom ratio.

The Qualcomm/OnePlus HAL does consume that key: `com.qti.chi.override.so`
contains `MultiFovZoomRatioController` (`TranslateZoomForUltraWide`,
`GetAppZoomRatio`, `TranslateRequestSettingsForUltraWide`,
`UpdateScalerCropForSnapshot`). Its zoom helper returns 1.0 when the key is
missing, so the controller never sees the ultrawide request and keeps the main
sensor.

### Fix

`frameworks/av/services/camera/libcameraservice/device3/ZoomRatioMapper.{h,cpp}`:

- Detect logical OnePlus SAT cameras by the presence of both
  `ANDROID_LOGICAL_MULTI_CAMERA_PHYSICAL_IDS` and the
  `com.oneplus.camera2.staticMeta.availableMinDigitalZoom` vendor tag
  (`0x808a0005`).
- For those cameras, treat the HAL as native-zoom capable: do not call
  `combineZoomAndCropLocked()` and do not erase `CONTROL_ZOOM_RATIO`, so the
  app's 0.66 ratio reaches the vendor HAL together with `fScale`.

This must ship in the ROM build (`cameraserver`, which statically links
`libcameraservice`), not as a runtime patch.

## 1x regression: forcing isZoomRatioAsCaptureRequest

An intermediate APK also forced
`OPZoomCameraImpl$isZoomRatioAsCaptureRequest$2.invoke()` to return true. That
flag makes `ZoomCameraImpl.setZoomCaptureRequest()` emit **only**
`CONTROL_ZOOM_RATIO` and skip `SCALER_CROP_REGION`.

Observed on device (stock framework, lambda-forced APK): at fScale 1.04 the
framework synthesized crop `[178 134 8892 6676]` = `9248/1.04`, but at exactly
1.0 `ZoomRatioMapper` leaves the ratio alone/erases it, so the HAL request had
no crop at all. The preview then used the wide FOV and the user-visible result
was "0.6x and 2x work, 1x is missing".

Resolution: drop the lambda edit. The direct `CONTROL_ZOOM_RATIO` insertion in
`onPrepareCaptureRequest` / `onPreparePreviewCaptureRequest` is enough, and the
stock `calculateScalerCropRegion()` path keeps the 1x request correct. The
framework change additionally guards on `!zoomRatioIs1` so a 1.0 ratio can never
take the native path.

## Live APK-only test on the stock framework (2026-12-10)

Bind-mounted the corrected APK (`5d0d6178`, lambda reverted, direct
`CONTROL_ZOOM_RATIO` insert kept) over
`/vendor/priv-app/OnePlusCamera/OnePlusCamera.apk` on the flashed Dec 9 build
(stock framework) and restarted the app.

Results:

- **1x is fixed.** Preview is the normal main-sensor field of view, request has
  `fScale=1.0` and crop `[0 0 9248 6944]`. Capture: `3472x4624`, EXIF focal
  length `4.73 mm` (OV64B main).
- **2x still works** (digital crop of the main sensor).
- **0.6x still does not switch to the ultrawide sensor.** The request carries
  `fScale=0.66`, but the dump shows `android.control.zoomRatio = 1.0` and full
  array crop: the stock `ZoomRatioMapper` folded the ratio away. The 0.6x
  capture is `3472x4624`, EXIF focal length `4.73 mm`, and normalized
  cross-correlation against the 1x capture is **0.997 at scale 1.00** - i.e.
  the two images are the same field of view, same physical sensor.

This confirms the APK change alone cannot deliver true 0.6x. The framework
`ZoomRatioMapper` change is mandatory, and it only reaches the device through a
rebuilt `cameraserver` (statically linked into the ROM image). The APK change
alone does restore 1x and keeps 2x-8x working (digital crop of the main
sensor).

Note: the earlier impression that the 0.6x *preview* looked wider was wrong; the
same NCC check on the two screenshots also peaks at scale 1.00.

## SuperClear crash at 2x (2026-12-11)

With the linker blockers gone the app opened and captured at 1x, but every 2x
capture killed the picture-processing process and surfaced as

```
E OPCamera2CoreImpl/4: notifyError() - error: BACKGROUND_SERVICE_ERROR
E CameraActivity: onCameraErrorOccurred() - Camera : {OPCamera2CoreImpl:Camera2/4},
                  error : BACKGROUND_SERVICE_ERROR
```

The tombstone pinpointed the APS native library, not SELinux and not the app's
Kotlin code:

```
Process uptime: 26s
Cmdline: com.oneplus.camera:pictureProcessing
signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0 (read)
Cause: null pointer dereference
```

Just before the crash the session logged its processing units:

```
Aps20PictureProcessingService: onSetupSession() - Processing units: [SuperClear, DistortionCorrection]
```

`camApsProcess()` then dereferenced null for the `SuperClear` frame set. This is
an OOS 11 APS library running against an Android 17 camera request/stream
layout; the same request at 1x does not select the `SuperClear` unit, which is
why only zoomed captures died. There is no usable fallback inside the blob.

Fix: disable the wrapper in the APK by making
`OPSuperClearCameraImpl.onCheckSupportingState()` return false. The app then
takes the normal capture path (which still runs APS JPEG encode/EXIF) and stays
alive. This is the setting that makes 2x-8x reliable.

Verified at 1x, 2x and 6.41x on the live install (SELinux permissive): all three
wrote a full-resolution `3472x4624` JPEG, the crop region scaled exactly with
the ratio, and the activity remained foreground. The enforcing-domain check
still requires the ROM rebuild so the app boots from `/vendor/priv-app` as
`opluscamera_app`.

## Zoom gesture used for the tests

- 1x/2x: tap the right-hand button in the zoom pill (`x=636, y=1509` at
  1080x2400 once the status bar is visible). The button cycles 1x <-> 2x.
- Fractional/high zoom: pinch on the preview. A two-pointer `sendevent`
  gesture on `/dev/input/event1` (raw coordinates are 4x screen coordinates)
  reached `fScale=6.41`, crop `[3902 2930 1443 1084]`.

## APS load failure: stale bundled libc++.so (fixed)

After the 4th ROM build the camera still finished itself right after the first
preview frame, even with SELinux permissive. The app log showed the real chain:

```
W/OPCamera2CoreImpl/4: onSessionClosed() - Base picture processing session closed unexpectedly
I/wm_finish_activity: [... com.oneplus.camera/.OPCameraActivity,app-request]
```

and the APS subprocesses explained why the session closed:

```
E/APS: LoadApsLibrary() - Cannot load APS library
E/Aps20: Setup() - Cannot load APS library
E/Aps20CaptureDecisionService: onActivateSession() - Failed to create APS
```

`LoadApsLibrary()` calls `dlopen("/vendor/lib64/libAlgoProcess.so", RTLD_NOW)`
and ignored `dlerror()`. Enabling linker debug (`debug.ld.all dlopen,dlerror`)
and restarting zygote produced the exact reason:

```
dlopen failed: cannot locate symbol
  "_ZNSt3__122__libcpp_verbose_abortEPKcz"
  referenced by /vendor/lib64/vendor.qti.hardware.camera.postproc@1.0.so
```

The APK ships its own OOS 11-era `lib/arm64-v8a/libc++.so`
(md5 `f939b1080dfee9ee992bd99bce33ac1b`). The app's linker namespace loads it
before the system one, so OOS 13-era vendor libraries (postproc, hidlbase)
resolve libc++ symbols against that old copy and fail. The ROM's
`system/lib64/libc++.so` (md5 `da194e209887208dc7a71c78a9e83dde`) exports both
`std::__1::__libcpp_verbose_abort` and the `basic_ostringstream` vtable.

Fix: `tools/patch_camera_apk.sh` now always removes the stock `libc++.so` and
inserts `files/apk/libc++.so` (the ROM's platform copy) instead of keeping the
stock entry when present. The shipped APK was rebuilt by swapping only that
one entry in the previously tested APK (`classes*.dex` unchanged) and
re-signing with the ROM testkey.

Verified on device with SELinux enforcing: `LoadApsLibrary() - APS library
loaded`, preview stays up at 1x and 2x, and the shutter wrote
`IMG_20261211_111409.jpg`. The only remaining denials are benign
(`SoundDecoder_2` reading `default_prop`, battery sysfs reads).

Note: when testing by bind-mounting an APK from `/data/local/tmp`, the mount
inherits `shell_data_file`; the app then crashes in
`ConfigurationController.updateLocaleListFromAppContext` because it cannot read
its resources. `chcon u:object_r:vendor_app_file:s0` the source file (or test
from a real flash) before drawing conclusions.
