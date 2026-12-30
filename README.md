# Conrain M301 LineageOS 20

Reproducible scripts and notes for building, patching, and flashing **LineageOS 20** (Android 13 TrebleDroid GSI) on the **Conrain M301** media player.

This repository does **not** contain LineageOS source, stock firmware, or prebuilt partition images. Dump `boot` and `vendor` from the device, build or obtain a GSI `system.img`, then patch those images with the scripts below. Upload finished images to [GitHub Releases](#uploading-prebuilt-images-to-github-releases), never to git.

## Device

| Item | Value |
| --- | --- |
| Model / device / product | `M301` |
| Manufacturer | `alps` |
| SoC / platform | MediaTek `MT6750` (`androidboot.hardware=mt6755`) |
| ABI | `arm64-v8a` |
| Stock kernel | `3.18.119` |
| Stock vendor | Android 9 / SDK 28 |
| Treble | Enabled, VNDK 28 (`plat_sepolicy_vers.txt`: `28.0`) |
| Partition layout | System-as-Root, non-VNDKLite, no `vbmeta` partition |
| Bootloader | Unlocked (`ro.boot.flash.locked=0`) |
| `system` partition | `1920991232` bytes (1,832 MiB) |
| `boot` partition | `16777216` bytes |
| Rear camera | Samsung `S5K3L8` (`SENSOR_DRVNAME_S5K3L8_MIPI_RAW`), Back, orientation `270`, no flash |
| Stock camera HAL | 32-bit `/vendor/bin/hw/camerahalserver` registers Camera HAL1 (`device@1.0/internal/0`) |

The port keeps the stock Android 9 vendor image and replaces `system` with a trimmed LineageOS 20 GSI. Android 13 `first_stage_mount` cannot mount that vendor while the stock DTB still requests dm-verity 1.0, so `boot` must be patched as well.

## What this project changes

These are the behaviours the scripts in this repository are written to produce:

- Boots LineageOS 20 / Android 13 against the stock Android 9 vendor after the boot and system patches.
- Restores Camera HAL1 so the stock `camerahalserver` can enumerate the `S5K3L8`.
- Corrects 180° upside-down / mirrored Camera2 legacy **preview and video**. Saved JPEG photos are left untouched.
- Fits the packaged `system.img` inside the 1,832 MiB `system` partition.
- Treats the device as Wi-Fi-only: telephony feature flags are marked unavailable so Quick Settings and the lockscreen stop showing “No service” / “No SIM card”.
- Enables USB ADB (`sys.usb.ffs.aio_compat=1`) and skips `boringssl_self_test` for a faster boot.
- Optionally raises speaker PGA from the stock 12 dB table to 17 dB (`speaker_pga` `10` → `15`).
- Sets `androidboot.selinux=permissive` on the patched boot cmdline.

This is an unofficial GSI port. Hardware that is not listed above is outside the scope of these scripts.

## Repository layout

```
.
├── README.md
├── LICENSE
├── .gitignore
├── configs/
│   ├── m301-no-telephony.xml    # unavailable-feature flags for Wi-Fi-only
│   └── m301_audio.rc            # bind-mount for the boosted speaker table
└── scripts/
    ├── apply-hal1-patches.sh    # Camera HAL1 + 180° fix in a lineage-20-td tree
    ├── patch-boot.py            # stock boot.bin → boot-noverity.img
    └── package-system.sh        # trim / patch / shrink system.img
```

## Host requirements

**Source build** (tested on a Linux desktop with 16 GB RAM + 32 GB swap + 400 GB free disk):

- LineageOS build packages and `repo` ([LineageOS wiki](https://wiki.lineageos.org/devices/TP1803/build))
- `git`, `ccache`

**Image packaging** (this machine, as root):

- `python3`, `e2fsprogs` (`resize2fs`, `e2fsck`, `dumpe2fs`), `mount`/`umount`
- Optional: `secilc` from an Android host tools build, `simg2img` if the built image is sparse

**Flashing**:

- [mtkclient](https://github.com/bkerler/mtkclient)
- USB cable and a powered-off M301 that can enter BROM / preloader

## 1. Dump stock partitions

Keep a full backup before writing anything. There is no `vbmeta` partition on this device.

```bash
# From an mtkclient checkout, device powered off, then connect USB
python mtk.py printgpt
python mtk.py r boot boot.bin
python mtk.py r vendor vendor.bin
python mtk.py r system stock_system.bin
python mtk.py rl stock-backup
```

Store `boot.bin`, `vendor.bin`, and the rest of `stock-backup/` somewhere safe. Restoring those dumps is the recovery path.

## 2. Build LineageOS 20 TrebleDroid

This port uses AndyCGYan’s [`lineage_build_unified`](https://github.com/AndyCGYan/lineage_build_unified) on branch `lineage-20-td` (LineageOS 20 / Android 13).

```bash
mkdir lineage-20-td && cd lineage-20-td

repo init -u https://github.com/LineageOS/android.git -b lineage-20.0 --git-lfs
git clone https://github.com/AndyCGYan/lineage_build_unified lineage_build_unified -b lineage-20-td
git clone https://github.com/AndyCGYan/lineage_patches_unified lineage_patches_unified -b lineage-20-td

# Sync + apply TrebleDroid patches. nosync later skips this step.
bash lineage_build_unified/buildbot_unified.sh treble 64VN
```

`64VN` maps to lunch target `lineage_arm64_bvN-userdebug` (`TARGET_DEVICE`: `tdgsi_arm64_ab`). The M301 vendor is **non-VNDKLite**, so use the `bvN` (vanilla, AB / system-as-root) image.

After the tree is synced and patched, apply the camera work in the next section **before** the final `systemimage` build.

Manual rebuild after HAL1 patches:

```bash
cd lineage-20-td
source build/envsetup.sh
export USE_CCACHE=1
export OVERRIDE_PRODUCT_EXTRA_VNDK_VERSIONS=28
lunch lineage_arm64_bvN-userdebug
m systemimage -j$(nproc)
```

The built image is typically `out/target/product/tdgsi_arm64_ab/system.img`.

## 3. Camera HAL1 + 180° preview/video fix

Android 13 dropped Camera HAL1 (`device@1.0`). The M301 still ships a 32-bit HAL1 `camerahalserver`. Run the helper from this repository against the `lineage-20-td` tree:

```bash
/path/to/conrain-m301-lineageos/scripts/apply-hal1-patches.sh /path/to/lineage-20-td
```

The script:

1. Creates backup branch `pre-hal1` in both `frameworks/base` and `frameworks/av`.
2. **`frameworks/base`**: merges [`LineageOS-UL/android_frameworks_base`](https://github.com/LineageOS-UL/android_frameworks_base) (`lineage-20.0`) and reverts Qualcomm-only commit `b5d27d01b3`.
3. **`frameworks/av`**: merges [`LineageOS-UL/android_frameworks_av`](https://github.com/LineageOS-UL/android_frameworks_av) (`lineage-20.0`) and reverts Qualcomm-only commits `ed4ee2a54c` and `f3f2b82615`.
4. Ensures `"CameraParameters.cpp",` is present in `camera/Android.bp` (`libcamera_client`).
5. Restores `media/`, `services/audiopolicy/`, and `camera/cameraserver/` from `pre-hal1`.
6. Checks out the four `CameraSource` files from commit `48752303ff`:
   - `media/libstagefright/CameraSource.cpp`
   - `media/libstagefright/CameraSourceTimeLapse.cpp`
   - `media/libstagefright/include/media/stagefright/CameraSource.h`
   - `media/libstagefright/include/media/stagefright/CameraSourceTimeLapse.h`
7. Fixes 180° preview/video in `frameworks/base/core/java/android/hardware/camera2/legacy/SurfaceTextureRenderer.java`:
   - `FLIP_TYPE_HORIZONTAL : FLIP_TYPE_NONE` → `FLIP_TYPE_HORIZONTAL : FLIP_TYPE_BOTH`
   - `FLIP_TYPE_BOTH : FLIP_TYPE_VERTICAL` → `FLIP_TYPE_BOTH : FLIP_TYPE_HORIZONTAL`

Rebuild `systemimage` after the patches apply cleanly.

If the camera still reports 0 devices after flashing, clear leftover persistent properties over rooted ADB:

```bash
adb shell setprop persist.vendor.mtkcam.aosp_hal_version ""
adb shell setprop debug.camera.force_device ""
adb shell setprop persist.vendor.camera.HAL3.enabled 0
adb reboot
```

## 4. Patch the boot image

```bash
./scripts/patch-boot.py boot.bin boot-noverity.img
```

`scripts/patch-boot.py` takes `<stock_boot.bin> <output_boot.img>` and:

- Replaces the single `wait,verify\0` string in the embedded DTB with `wait,nofail\0`, so Android 13 `first_stage_mount` can mount the stock Android 9 `/vendor` without a dm-verity 1.0 failure.
- Replaces `veritykeyid=<id>` (for example `veritykeyid=id:7e4333f9bba00adfe0ede979e28ed1920492b40f`) in the 512-byte boot header cmdline (`d[64:576]`) with `androidboot.selinux=permissive`.
- Asserts the rewritten cmdline is shorter than 512 bytes and null-pads `d[64:576]`.
- Asserts the output is within the 16,777,216-byte `boot` partition.

Patch **each** M301’s own `boot.bin`. Do not reuse another unit’s boot image.

## 5. Package the system image

```bash
sudo ./scripts/package-system.sh \
    /path/to/lineage-20-td/out/target/product/tdgsi_arm64_ab/system.img \
    vendor.bin \
    m301-lineage-system.img
```

Optional flags:

```bash
sudo ./scripts/package-system.sh --secilc /path/to/secilc \
    system.img vendor.bin m301-lineage-system.img

sudo ./scripts/package-system.sh --no-audio-boost \
    system.img vendor.bin m301-lineage-system.img
```

`scripts/package-system.sh` takes `<built_system.img> <stock_vendor.bin> <output_system.img>` and:

1. Copies the built image, expands it by `+512M`, then runs `resize2fs` and `e2fsck -fy -E unshare_blocks`.
2. Mounts the output system read-write and the stock `vendor.bin` read-only. A `trap` always unmounts both.
3. Removes unused VNDK APEXes `system/system_ext/apex/com.android.vndk.v{27,29,30,31,32}*` and duplicate `.apex` / `.capex` files in `system/apex/` and `system/system_ext/apex/`.
4. Removes unused apps while keeping Music, AudioFX, Aperture Camera, Gallery, Calendar, Files, and Settings:
   - `system/product/app/Jelly`
   - `system/product/app/Messaging` and `system/product/app/messaging` (lowercase on LineageOS 20)
   - `system/product/app/Seedvault`
   - `system/product/app/PhotoTable`
   - `system/product/app/LiveWallpapersPicker`
   - `system/product/priv-app/Dialer`
   - `system/system_ext/priv-app/EmergencyInfo`
   - `system/app/PrintSpooler`
   - `system/app/BuiltInPrintService`
   - `system/app/NfcNci`
   - `system/app/Stk`
   - `system/app/BasicDreams`
   - `system/priv-app/CellBroadcastLegacyApp`
5. Disables telephony UI:
   - Removes `android.hardware.telephony.gsm.xml` and `android.hardware.telephony.ims.xml`
   - Installs `configs/m301-no-telephony.xml` as `system/etc/permissions/m301-no-telephony.xml` (`0:0`, `0644`, `u:object_r:system_file:s0`)
   - Appends `ro.radio.noril=yes` to `system/build.prop`
6. Appends `sys.usb.ffs.aio_compat=1` to `system/build.prop`.
7. Comments out `exec_start boringssl_self_test` in `system/etc/init/hw/init.rc`.
8. Strips `(genfscon <fs> <path> …)` rules in `system_ext_sepolicy.cil`, `product_sepolicy.cil`, and `plat_sepolicy.cil` whose `(fs, path)` pair collides with `vendor/etc/selinux/vendor_sepolicy.cil`. If `secilc` is provided or found, compiles the combined CIL set with `-m -M true -G -N -c 30` and requires exit code `0`.
9. Unless `--no-audio-boost` is set, reads `etc/audio_param/PlaybackVolAna_AudioParam.xml` from the mounted vendor image, changes `speaker_pga="10"` to `speaker_pga="15"` for `param_id="0"` and `param_id="1"`, writes `system/etc/m301_PlaybackVolAna_AudioParam.xml`, and installs `configs/m301_audio.rc` as `system/etc/init/m301_audio.rc`.
10. Shrinks with `e2fsck -fy` and `resize2fs -M`, truncates to `Block size * Block count`, verifies with `e2fsck -fn`, and asserts the result is `<= 1920991232` bytes, reporting headroom.

## 6. Flash with mtkclient

Power the M301 off, start the write command, then connect USB so the device enumerates in BROM / preloader.

```bash
python mtk.py w boot boot-noverity.img
python mtk.py w system m301-lineage-system.img
```

A first boot of a new Android release needs a clean data partition:

```bash
python mtk.py e userdata,metadata,cache
python mtk.py reset
```

Disconnect USB and let the device boot. First boot can take several minutes.

The stock `vendor` partition stays in place. Do not flash a GSI vendor image over it.

## 7. Restore stock firmware

Write the dumps from [step 1](#1-dump-stock-partitions) back to the same unit:

```bash
python mtk.py w boot boot.bin
python mtk.py w system stock_system.bin
python mtk.py w vendor vendor.bin
# or, if you dumped every partition:
python mtk.py wl stock-backup
python mtk.py reset
```

Use dumps from **that** device. Mixing `boot` / `vendor` images across units is unsupported.

## 8. Clone to another M301

The packaged `system.img` can be reused. Device-specific partitions cannot.

1. Confirm the second unit reports model / device / product `M301`, manufacturer `alps`, and `androidboot.hardware=mt6755`.
2. Dump **that** unit’s stock `boot.bin` and `vendor.bin` (and a full `stock-backup/`).
3. Patch **that** unit’s `boot.bin` with `scripts/patch-boot.py`.
4. If you rebuild `system.img`, package it against **that** unit’s `vendor.bin` so the SELinux `genfscon` strip and speaker table match its vendor.
5. Flash the patched boot image and the packaged system image, then wipe data as in [step 6](#6-flash-with-mtkclient).

## Troubleshooting

| Symptom | What to try |
| --- | --- |
| Stuck on the bootloader / vendor mount failure | Confirm `boot-noverity.img` was flashed, and that `patch-boot.py` reported both the DTB and cmdline replacements. |
| Boot loop after a new system image | Wipe `userdata`, `metadata`, and `cache`, then boot again. |
| Camera shows 0 devices | Confirm the HAL1 source patches were in the tree that produced `system.img`. Then clear `persist.vendor.mtkcam.aosp_hal_version`, `debug.camera.force_device`, and set `persist.vendor.camera.HAL3.enabled=0` as shown above. |
| Preview / video still upside down | Confirm both `SurfaceTextureRenderer.java` replacements are present in the built framework. |
| `adb` missing over USB | Confirm `sys.usb.ffs.aio_compat=1` is in the packaged `system/build.prop`. |
| Packaged image larger than 1,832 MiB | Re-run `package-system.sh`. The script fails if the shrunk image exceeds `1920991232` bytes. |
| `secilc` compile fails | Pass `--secilc` to a host `secilc` built from the same Android 13 tree, and inspect the colliding `genfscon` rules the script stripped. |
| Need to undo everything | Restore the stock dumps from [step 7](#7-restore-stock-firmware). |

## Uploading prebuilt images to GitHub Releases

Git ignores `*.img`, `*.bin`, `*.xz`, and `*.gz`. Publish binaries only as release assets.

1. Package `boot-noverity.img` and `m301-lineage-system.img`.
2. Optionally compress them (`xz -9` or `gzip -9`) to stay under GitHub’s per-asset limit.
3. Create a GitHub Release for this repository and attach:
   - `boot-noverity.img` or `boot-noverity.img.xz`
   - `m301-lineage-system.img` or `m301-lineage-system.img.xz`
   - SHA-256 checksums (`sha256sum`)
4. In the release notes, record the LineageOS 20 build date, whether the speaker boost was applied, and a reminder that each device still needs **its own** patched `boot` image if the stock `boot.bin` differs.

Do not attach stock `vendor.bin` or a full-flash dump; those images come from the device owner’s hardware.

## License

Scripts and documentation in this repository are released under the [MIT License](LICENSE).

LineageOS, TrebleDroid, LineageOS-UL, AndyCGYan’s build scripts, and mtkclient are separate projects with their own licenses. Stock Conrain / MediaTek firmware is not redistributed here.

## Battery fix (v1.2)

The M301 is used offline, but the GSI kept the MediaTek modem searching for a network, which used about 72 mA in standby. v1.2 adds two source patches:

- `patches/frameworks_opt_telephony_radio_off.patch` keeps the cellular radio powered off in `ServiceStateTracker`. Wi-Fi and Bluetooth are unaffected.
- `patches/frameworks_base_no_motion_sensor.patch` sets `config_autoPowerModeUseMotionSensor` to `false`, so deep idle works without a significant-motion sensor (the M301 has only an accelerometer).

Apply them in the `lineage-20-td` tree with `git -C frameworks/opt/telephony apply <repo>/patches/frameworks_opt_telephony_radio_off.patch` and `git -C frameworks/base apply <repo>/patches/frameworks_base_no_motion_sensor.patch`, then rebuild `systemimage` and run `scripts/package-system.sh` as usual.

Measured on the device: overnight standby about 16 mA (98% to 89% over 11h45m) and screen-off headphone playback about 42 mA.
