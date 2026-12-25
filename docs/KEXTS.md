# Installing and updating the AMD kexts

RyzenStatus ships the two kexts it needs in the `Kexts` folder of the disk image: `AMDRyzenCPUPowerManagement.kext` and `SMCAMDProcessor.kext`. Always replace them as a pair, from the same release as the app, and never mix versions: `SMCAMDProcessor.kext` reads data straight out of `AMDRyzenCPUPowerManagement.kext`, and that data moves between versions. Up to 3.49.0 a mixed pair loaded and could read wrong values. Since 3.50.0, if only one of the two was replaced, `SMCAMDProcessor.kext` stays off: the app keeps working, but the processor sensors it gives to VirtualSMC are missing until both are the same version. The app also runs with an older pair, but then Hardware Validation reports the driver version, and features that need the newer kext stay off (the idle clock limit needs 3.41.0 or later).

Most releases do not change the kexts. Each [changelog](../CHANGELOG.md) entry names the kext version in its title, for example "kexts 3.42.0 (No kext changes)": when it says no kext changes, your EFI needs nothing. `AMDCCDScheduler.kext` has its own version and is updated only when its changelog line says so.

## First install

These kexts replace the original SMCAMDProcessor project's: they keep its bundle identifiers (`wtf.spinach.AMDRyzenCPUPowerManagement` and `wtf.spinach.SMCAMDProcessor`), so an older copy of either must come out of your EFI, not sit beside the new one. They need OpenCore 0.7.1 or newer with the AMD Vanilla kernel patches and `ProvideCurrentCpuInfo` enabled, plus Lilu and VirtualSMC.

1. Keep a copy of the EFI that boots today (step 1 below).
2. Copy both bundles from the disk image's `Kexts` folder into `/Volumes/EFI/EFI/OC/Kexts`.
3. In `config.plist`, add one entry per kext under `Kernel › Add`, after Lilu and VirtualSMC, in this order:

   | Kext | `BundlePath` | `ExecutablePath` | `PlistPath` |
   |---|---|---|---|
   | AMDRyzenCPUPowerManagement | `AMDRyzenCPUPowerManagement.kext` | `Contents/MacOS/AMDRyzenCPUPowerManagement` | `Contents/Info.plist` |
   | SMCAMDProcessor | `SMCAMDProcessor.kext` | `Contents/MacOS/SMCAMDProcessor` | `Contents/Info.plist` |

   Set `Enabled` to true. Tools such as OCAT or ProperTree fill these fields when you add the kexts; either way the result is the same.
4. Restart, and check that they loaded (step 3 below). In RyzenStatus, the kext version row in Settings › AMD Ryzen › Hardware Validation should pass.

## 1. Keep a copy of the EFI that boots today

Find your EFI partition with `diskutil list` (on most Macs it is `disk0s1`), mount it, and copy the whole `EFI` folder outside it, for example to the Desktop or to a USB stick:

```bash
sudo diskutil mount disk0s1
cp -R /Volumes/EFI/EFI ~/Desktop/EFI-backup
```

## 2. Replace the two kexts

Open the disk image's `Kexts` folder and drag both bundles into `/Volumes/EFI/EFI/OC/Kexts`, replacing the old ones. Leave every other kext alone, including `AMDCCDScheduler.kext`. GPU kexts (`GPUSensors.kext`, `VCNJpeg.kext`) live in the disk image's "GPU RX 6000" folder and use their own installer, not manual copying into OC/Kexts.

Keep the folder names as they are. OpenCore loads only the kexts listed under `Kernel › Add` in `config.plist`, and each entry's `BundlePath` must name a folder that is really there: if it points at a missing folder, OpenCore stops at boot. An extra copy under another name is ignored, so a backup in the same folder is harmless.

## 3. Restart and check what loaded

```bash
kmutil showloaded | grep -E 'AMDRyzen|SMCAMD'
```

Both lines should show the same, new version, for example `(3.42.0)`. If they differ, or the SMCAMDProcessor line is missing, one kext is still the old one: replace it too before using the app. In RyzenStatus, Hardware Validation's kext version row should pass. With 3.42.0, two programs talking to the CPU kext also coordinate fan writes so they no longer undo each other. If it still shows the old version, the old kext is the one OpenCore loaded: check that you copied into the EFI you boot from.

## 4. If the Mac does not boot

Boot from the OpenCore USB you installed with (or any USB with a working EFI) and pick your macOS disk. That OpenCore uses the USB's own kexts, so macOS starts with the old pair. Then mount the internal EFI again, move the new `EFI` folder aside and put your copy back:

```bash
sudo diskutil mount disk0s1
mv /Volumes/EFI/EFI /Volumes/EFI/EFI-new
cp -R ~/Desktop/EFI-backup /Volumes/EFI/EFI
```

Restart. Without a USB that boots, the copy from step 1 is your only way back, so keep one before every update.

If the Mac restarts while loading the new kexts, add `-amdoff` to the OpenCore boot-args (`NVRAM › Add › 7C436110-AB2A-4BBB-A880-FE41995C9F82 › boot-args`) and restart: the CPU kext then does not start, so macOS can boot. Remove it after restoring the old pair, or boot your backup EFI.
