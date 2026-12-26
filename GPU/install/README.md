# Installing

Command-line tools and one list. Build first (`./build.sh` at the top of the repository);
nothing here builds anything.

## Before you start

- Keep a USB stick that boots your current OpenCore EFI.
- **Decoders:** written to macOS's sealed system volume; requires `csrutil authenticated-root disable` from Recovery.
- **Kexts:** go into your OpenCore EFI after **Lilu 1.7.0 or newer** enabled in `config.plist`.
- **Code trust (for decoders):** you need one of AMFIPass, VCNVTLoader (built here), or plug-ins signed with a certificate authority of your own that this Mac trusts; see [decode/loader/README.md](../decode/loader/README.md).
- **Encoding service (optional):** needs SIP Debugging Restrictions off (bit `0x4` of `csr-active-config`); see [encode/README.md](../encode/README.md).
- **macOS build:** only validated builds in `install/validated-builds.json` run, because an unvalidated driver call can hang the GPU until a reboot.

Start with:

```bash
install/check.sh          # everything, one line per part and one for the whole; changes nothing
install/install.sh plan   # what this Mac needs, and why; changes nothing
sudo install/install.sh   # installs exactly that, then reboot
# After the reboot:
install/check.sh          # should say "Overall: working."
```

`install.sh` looks at the Mac first: the macOS build, the card, whether AMFI is off or
AMFIPass is running, Lilu, SIP, and what is already installed. It installs the decoders,
and the loader kext only when nothing else lets the plug-ins in. The encoding fix and the
GPU sensors are optional: add `--with-encoder` and `--with-sensors`. With the sensors kext
already current, `--with-sensors` copies only `gpucontrol` and `gpusensors` to
`/Library/PrivilegedHelperTools` when they are missing or differ, and links them in
`/usr/local/bin` when that folder is root's too. It finds the EFI
partition OpenCore started from (or the only one that holds OpenCore), or takes `--efi`.
`plan` looks at the EFI partitions too, without mounting any: when more than one mounted
EFI partition holds OpenCore and OpenCore does not say which one it started from, the plan
is blocked and says what to do, before any password.
When any part asked for cannot be installed, it installs nothing and says why. The one
exception is a check that a step of the same run settles: when all the decoders wait for is
the loader kext (none yet, or one built for other plug-ins) and the loader kext can go in,
it goes in first and the decoders right after it, in one run; they load after the reboot.
A step that fails stops the rest, and `sudo install/undo.sh` takes everything off (see
[Undo everything](#undo-everything)). A loader kext put in just before the decoders stays
when they fail: it lets in only these plug-ins and the next run needs it.

| File | What it is |
|---|---|
| `install.sh` | Decides what this Mac needs and runs the tools below in order. `plan` only says what it would do |
| `check.sh` | Runs every `check` below once and sums them up. It counts the loader kext only when this Mac needs it. `--full` also shows every single check; `--json-dir DIR` also writes each part's `check --json` answer to `DIR/<part>.json`, from the same look (the app uses it) |
| `undo.sh` | Takes off everything below that it finds installed, each part with its own `uninstall`, EFI parts first, after one confirmation, and `gpucontrol` and `gpusensors` from `/Library/PrivilegedHelperTools` and their link in `/usr/local/bin` (ours only) even when the sensors kext is gone already. `--dry-run` only lists the steps. It never picks a partition that is not of type EFI (a rescue USB stick) by itself |
| `decoders.sh` | Installs, repairs or removes the AV1 and VP9 decoder plug-ins |
| `loader.sh` | Puts VCNVTLoader, the kext the plug-ins need on a Mac without AMFIPass, on your EFI, or takes it off |
| `sensors.sh` | Puts GPUSensors, the optional kext that shows the GPU readings macOS hides, on your EFI, or takes it off |
| `jpeg.sh` | Puts VCNJpeg, the optional kext that decodes JPEG on the GPU (macOS 26.7.3 only), on your EFI, or takes it off. The plug-in that uses it goes in with `decoders.sh install --jpeg`; see [jpeg/README.md](../jpeg/README.md) |
| `encoder.sh` | Installs or removes the optional encoding fix |
| `validated-builds.json` | The list of macOS builds that were checked. Both tools read it |
| `check_lists.sh` | Checks that this list agrees with the lists compiled into the decoders |

Every tool has `--help`. The `check` commands change nothing and need no `sudo`. Run them
first.

## A part newer than this package

An install never puts an older part over a newer one. It compares the version of what is on
the Mac with its own, number by number (1.10.0 is newer than 1.9.9), and when the Mac's is
higher it says "kept ... newer than this package's", leaves it, and goes on with the rest.
That holds for the kexts on the EFI, the service of the encoding fix, the decoder plug-ins,
the DaVinci Resolve library, and `gpucontrol` and `gpusensors`, which go with GPUSensors.kext.
The `config.plist` entry of a kext that stays is still checked and repaired. `check` calls
the part "newer than this package's" and does not offer an update. When the EFI is not
mounted, the version that is running counts.

The same version of another build is replaced, and so is a part whose version cannot be read;
the install says so.

To go back to the older part on purpose, use the Terminal and add `--allow-older` to the
install, for one part or for all of them:

```
sudo install/loader.sh install --allow-older
sudo install/install.sh --with-encoder --with-sensors --with-jpeg --allow-older
```

The loader kext lists the plug-ins of its own package, so go back with the loader and the
decoders together. The installer window has no button for this.

## Undo everything

To remove every part this repository installed, in a safe order (EFI kexts first, decoders
last):

```bash
install/undo.sh --dry-run                      # list what would be removed; changes nothing
sudo install/undo.sh [--efi diskNsM]           # remove all installed parts, then reboot (--yes skips the prompt)
```

`--sealed` makes the decoder step `decoders.sh uninstall --sealed` (see
[What `uninstall --sealed` does](#what-uninstall---sealed-does)), for a system volume that the
plain uninstall refuses.

Or remove individual parts (then reboot after any EFI or system-volume change):

- Decoders: `sudo install/decoders.sh uninstall` (or `uninstall --sealed`, see below)
- Loader kext: `sudo install/loader.sh uninstall [--efi diskNsM]`
- GPU sensors kext: `sudo install/sensors.sh uninstall [--efi diskNsM]`
- JPEG kext: `sudo install/jpeg.sh uninstall [--efi diskNsM]`
- Encoding fix: `sudo install/encoder.sh uninstall [--efi diskNsM|auto]`

If the Mac does not boot after a change:

- Boot your rescue USB EFI and copy the backup (`config.plist.backup-<date>-<time>-pre-*`,
  saved next to `EFI/OC/config.plist` before each EFI edit) back over `EFI/OC/config.plist`.
- Or add the kext off switches to OpenCore `boot-args`: `-vcnflooroff` (encoding kext;
  `-vcnrecoveroff` only its restart of a hung video engine), `-vcnvtoff` (loader kext),
  `-gpusensoff` (GPU sensors kext), `-vcnjpegoff` (JPEG kext).
- To boot Apple's original sealed snapshot again: `sudo install/decoders.sh uninstall
  --sealed`, then reboot. It checks that snapshot first (see
  [What `uninstall --sealed` does](#what-uninstall---sealed-does)). **Warning:** the Mac then
  boots without every other change made to the system volume, not only the decoder plug-ins.

## The decoders

```bash
install/decoders.sh check                 # is this Mac ready? changes nothing
sudo install/decoders.sh install          # then reboot
sudo install/decoders.sh uninstall        # then reboot
sudo install/decoders.sh uninstall --sealed   # boot Apple's own sealed snapshot again instead; then reboot
sudo install/decoders.sh repair           # only if check tells you to
```

The MPEG-2, VC-1 and MPEG-4 plug-ins are built and the loader kext lists them, but they are
installed only with `--legacy` (or `VCNVT_LEGACY_DECODERS=1`; `install.sh
--with-legacy-decoders` passes it on). They work with the video drivers of macOS 15.8.2 to
15.8.5 and 26.7.2 to 26.7.5, and have not run through VideoToolbox on a GPU yet.
With `--legacy`, `check` also looks at the `legacy` column of `validated-builds.json`, and
`install` puts all five plug-ins in place. Without `--legacy`, `install` and `repair` take off
the three if an earlier install with `--legacy` left them, and `check` reports them (a warning,
and `installed` is `outdated`, so `install.sh` does not skip the decoders). `uninstall` always
removes all five. The DMG
carries the three only when it is built with `VCNVT_LEGACY_DECODERS=1`.

The JPEG plug-in works the same way with `--jpeg` (or `VCNVT_JPEG_DECODER=1`; `install.sh
--with-jpeg` passes it on and puts `VCNJpeg.kext` on the EFI too). It decodes through that
kext, not through Apple's video driver, so `check` looks at the `jpeg` column of
`validated-builds.json` for it. The DMG carries both only when it is built with
`VCNVT_JPEG_DECODER=1`.

### What `check` looks at

The checks run in this order. `install` runs the same checks and stops if one fails.

| Check | What it means |
|---|---|
| macOS version | The builds of Sequoia 15 and Tahoe 26 listed in `install/validated-builds.json` |
| GPU driver validated | Your exact macOS build must be in `validated-builds.json`. The decoders talk to Apple's AMD video driver. A wrong message to it can hang the GPU until a reboot, so a build nobody checked is refused |
| Authenticated-root disabled | macOS normally refuses to boot from a system volume that was changed. `csrutil authenticated-root status` must say `disabled`. You turn it off from Recovery with `csrutil authenticated-root disable` |
| macOS accepts the plug-ins | Safari decodes video in protected Apple programs that refuse plug-ins not signed by Apple. One of the four options below must allow these exact plug-ins; `check` verifies them before anything is installed |
| Supported AMD GPU | A warning only. Radeon RX 6800, 6800 XT and 6900 XT (Navi 21), plus RX 6950 XT and RX 6900 XT XTXH when OpenCore presents them as `0x73BF` (never run); see [docs/hardware.md](../docs/hardware.md) |
| NootRX | A warning only, shown when NootRX is loaded. NootRX loads GPU firmware of its own in place of Apple's, and the decoders were only tested with Apple's. When Apple's driver supports the card by itself (its device ID is in `AMDRadeonX6000.kext`'s `IOPCIMatch`, such as the RX 6600 at `0x73FF`), it says NootRX is not needed there and to try WhateverGreen if videos freeze the Mac |
| System video plug-ins intact | Apple's own plug-ins must all be in `/System/Library/Video/Plug-Ins`. If some are missing, `repair` puts them back |
| Decoder bundles present | `decode/build` must hold both plug-ins. Run `./build.sh decode` |
| No macOS update staged | A warning only. Software Update has staged a macOS update (a `com.apple.os.update-MSUPrepareUpdate` snapshot), or it downloads updates by itself (`AutomaticDownload`). A staged update sets the system volume back at the next boot and undoes an install; see [Why a change can be undone at the next boot](#why-a-change-can-be-undone-at-the-next-boot). `install` and `repair` refuse while an update is staged |

How **macOS accepts the plug-ins** is checked:

- **AMFIPass** running.
- **VCNVTLoader** (`decode/loader/`, open source, accepts only these plug-ins) on your EFI,
  built together with the plug-ins. A `VCNVTLoader` on an EFI, enabled after an enabled Lilu
  in its `config.plist`, counts even if you have not rebooted into it yet, and `check` says so.
- The plug-ins signed with **your own certificate authority**, and a kext loaded that makes
  macOS trust it (not part of RyzenStatus).
- AMFI switched off with `amfi_get_out_of_my_way=0x1` (not advised: it switches the
  protection off for everything).
- **Verification and EFI scanning:** when neither AMFIPass nor `amfi_get_out_of_my_way=0x1`
  applies, `check` asks macOS itself whether it would load these exact plug-ins (with
  `decode/build/lvprobe`, which loads nothing), so a kext built for other plug-ins or an
  untrusted signature is caught beforehand. `check` looks at mounted EFI partitions only; as
  root, `install` and `repair` also mount unmounted EFI partitions read-only to look
  (`loader.sh install` unmounts the one it used).

`check` also says whether the plug-ins are installed now, and whether they are the same
code as the ones in `decode/build`.

`check --json` prints the same result as one JSON object. It always ends with status 0.
The plain `check` ends with 0 when `install` would go ahead, 3 when only the macOS build
is in the way, and 2 for anything else.

### What `install` changes

The system volume is the read-only disk macOS boots from. It cannot be changed while it
runs. So `install` works on a second, writable mount of it and makes a new boot snapshot:

1. It mounts the system volume at `/System/Volumes/Update/mnt1`. A mount that is already
   there is used only when it is the system volume and writable.
2. It checks that the volume is the system this Mac boots next, and that no macOS update is
   staged; otherwise it stops before any change (see
   [What the scripts check around `bless`](#what-the-scripts-check-around-bless)).
3. It copies `AV1VCNDecoder.bundle` and `VP9VCNDecoder.bundle` into
   `System/Library/Video/Plug-Ins` on that mount, each first under a temporary name
   (`.bundle.new`). Only a copy that is complete and has the same code signature hash as
   the one it was built with replaces the older one. The script can delete these folders and
   nothing else.
4. It checks again, in place, that each plug-in has that code signature hash.
5. It puts one link per plug-in in `System/Volumes/macOS/System/Library/Video/Plug-Ins`
   on that mount, pointing at the copy in `/System/Library/Video/Plug-Ins` (see "Apps that
   also encode" below).
6. It deletes a copy of the two plug-ins in `/Library/Video/Plug-Ins`, if there is one.
   macOS ignores our plug-ins there. This step takes effect at once.
7. It runs `bless --create-snapshot`. That makes a snapshot of the changed volume and
   tells the Mac to boot from it next time. It then checks that snapshot; when it is not
   right, the Mac is set back to the snapshot it was going to boot, and `install` fails.

You must reboot. Until then the running system is the old snapshot. Apart from step 6,
nothing has changed for it. The script unmounts `/System/Volumes/Update/mnt1` when it
ends, if it mounted it.

Why the system folder: macOS loads video plug-ins from `/System/Library/Video/Plug-Ins`
without checking who signed them. In `/Library/Video/Plug-Ins` it only accepts plug-ins
signed by Apple.

### Apps that also encode

CoreMedia reads each plug-in folder once per app and keeps the rules of the first reader.
VideoToolbox's encoder side reads `/System/Library/Video/Plug-Ins` demanding Apple's
signature, so in an app that looks at the encoders before it decodes (DaVinci Resolve does
at launch) our decoders are dropped until the app quits, and it decodes AV1, VP9 and the
rest in software. The decoder side also reads
`/System/Volumes/macOS/System/Library/Video/Plug-Ins` without a signature check (Sequoia
and Tahoe), and the encoder side never reads it. The links there keep our decoders in those
apps. VideoToolbox lists each plug-in once even when both folders lead to it.

The folders on the way to the links are made by `install` when they are missing. If one of
them holds anything that is not ours, `install` leaves the links out and says so. `check`
warns when plug-ins of ours run without their links (an install made before this change).

`--force` installs on a macOS build that is not in the list. Do not use it unless you have
checked that build's driver yourself. The plug-ins also carry their own list of drivers
and stay off on a driver that is not in it. So on a build with a new driver, `--force`
gives you plug-ins that do nothing.

### What `repair` does

Use it only when `check` says that Apple's plug-ins are damaged or missing.

1. It finds Apple's original snapshot of the system volume (`com.apple.os.update-` and 64
   hexadecimal digits; never `com.apple.os.update-MSUPrepareUpdate`), checks the system
   volume as `install` does, and mounts that snapshot read-only in a new folder of root's
   (made with `mktemp`), which it removes afterwards. A snapshot of another macOS build than
   the one that runs is not used (exit status 5).
2. It copies every Apple plug-in that is missing back into the system folder, and completes
   one that is there without its `Contents/Info.plist` from Apple's copy. It never deletes a
   plug-in. The only thing it deletes is a stray `Contents` (folder, file or link) directly
   inside `Plug-Ins`.
3. It installs the two decoders as `install` does. On a macOS build that is not in the
   list it skips this step, unless you pass `--force`.
4. It makes the new boot snapshot and checks it, as `install` does. Reboot.

### What `uninstall` does

It checks the system volume as `install` does, deletes our decoder plug-ins and their links
from it (and the folders the links were in once they are empty) and makes a new boot snapshot,
which it checks too. Reboot. Apple's plug-ins are not touched. When
neither the volume nor the snapshot the Mac boots next holds any of them it says so and makes
no snapshot. A staged macOS update does not stop it: the log notes it, because that update
would undo the removal too.

### What `uninstall --sealed` does

It does not change the system volume. It sets the Mac back to Apple's own sealed snapshot of
this macOS (`bless --last-sealed-snapshot`, given the system volume mounted writable at
`/System/Volumes/Update/mnt1`; a read-only mount is refused there). It uses that snapshot
only when it is the macOS build that runs, has `boot.efi`, and holds none of our plug-ins, and
afterwards it checks that the Mac boots it next, or sets the Mac back to the snapshot it was
going to boot. It also requires that snapshot to have the same boot files (`boot.efi`, kernel
collections) as the snapshot the Mac boots next, so that setting the Mac back is safe; otherwise
exit status 5. Use it when the plain `uninstall` refuses the volume (exit status 7). The Mac
then boots without every other change made to the system volume.

### Why a change can be undone at the next boot

`com.apple.MobileSoftwareUpdate`, the part of Software Update that stages a macOS update,
unmounts the system volume a few seconds after boot and sets it back to a snapshot (the one
`diskutil apfs listSnapshots` marks `RevertTo`). Every snapshot newer than that one is
deleted, the one `bless` just made among them, and the Mac boots Apple's own system as if
nothing had been installed or removed. This was seen in the kernel log of Izzy's Mac (his
vcn-video-decoders installer, 2026-11-26) while Software Update had an update staged (a
`com.apple.os.update-MSUPrepareUpdate` snapshot) with automatic download on. On the same Mac
the system volume held macOS 26.7.3 while the Mac ran 15.8.2, so a boot snapshot made from it
would have been another macOS with this one's boot files, and would not boot. To stop the
staging:

```bash
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticDownload -bool false
sudo defaults write /Library/Preferences/com.apple.SoftwareUpdate AutomaticCheckEnabled -bool false
sudo softwareupdate --schedule off
```

Then restart.

### What the scripts check around `bless`

Before `install`, `repair` or `uninstall` changes the system volume:

- The Mac boots a snapshot of the system volume (`diskutil info /` names one), as macOS does
  unless it was blessed otherwise. A Mac that runs the system volume itself is refused before
  anything is mounted: that volume is in use and cannot be mounted a second time, and what a
  new boot snapshot would replace cannot be checked. Exit status 7.
- The volume holds the macOS build that runs (`ProductBuildVersion`). Otherwise: exit
  status 7.
- The volume matches the snapshot the Mac boots next (`RootTo`; the booted one when none is
  marked, or when `diskutil` does not give `RootTo`): the same macOS version file, the same
  `boot.efi` and boot kernel collection (by content), the same kernel collections and number
  of extensions, and the same entries in the video plug-ins folder (names, sizes, dates).
  Two differences in that folder are allowed: our own plug-ins, and what a repair changes
  (an Apple plug-in that the snapshot lacks or has incomplete, on the volume with the same
  files and sizes as in Apple's sealed snapshot of this macOS, and a stray `Contents` the
  volume no longer has).
  So an `install`, `repair` or `uninstall` whose `bless` failed can be run again. The snapshot
  the Mac booted is read at `/`, because APFS refuses to mount it a second time ("Resource
  busy"); any other snapshot is mounted read-only in a new folder of root's. Otherwise: exit
  status 7.
- The volume is not set to go back to another snapshot than that one (`RevertTo`).
  Otherwise: exit status 7.
- For `install` and `repair`: no macOS update is staged. Otherwise: exit status 8.

After `bless --create-snapshot`:

- The Mac boots a new snapshot next, and the volume is not set to go back to another one.
- The new snapshot is the macOS build that runs, has `boot.efi`, a kernel collection and
  Apple's video plug-ins, and holds our plug-ins as asked: the ones of this run after
  `install` or `repair`, none after `uninstall`, and the same links of ours in
  `System/Volumes/macOS/System/Library/Video/Plug-Ins` as the volume.
- Two seconds later the new snapshot is still the one the Mac boots next.

When `bless` fails or one of these does not hold, the Mac is set back to the snapshot it was
going to boot (`bless --snapshot`), and the command fails, so the app does not report success.
If even that fails, the script says so and prints the command to run before restarting.
`bless --snapshot` copies no boot files, so the ones the failed step copied stay; they suit
the snapshot the Mac is set back to, because its boot files were checked to be the same
(those of the system volume, or of Apple's sealed snapshot for `uninstall --sealed`).

`RootTo` and `RevertTo` come from `diskutil apfs listSnapshots -plist`. Tahoe's `diskutil`
gives them; whether every Sequoia build does was not checked. When a key is missing the
scripts say what they could not check and go on: the new snapshot is the one `bless` added,
that the Mac boots it next is taken from `bless`, and the revert checks are left out. A missing
key alone never sets the root back or fails a run.
Every step is written to `/var/log/ryzenstatus-gpu-decoders.log`, with the snapshots before and
after. `tests/decoders_snapshot.sh` runs `install`, `repair` and `uninstall` against a made-up
system volume with stand-ins for `diskutil`, `mount`, `mount_apfs`, `umount` and `bless`
(they are used only when the script does not run as root).

### How to undo

- `sudo install/decoders.sh uninstall`, then reboot.
- Or go back to Apple's original sealed snapshot: `sudo install/decoders.sh uninstall
  --sealed`, then reboot. The Mac then boots without every other change that was made to your
  system volume.
- To remove all parts together, see [Undo everything](#undo-everything).

### If something goes wrong

- A step fails before the snapshot is made: the script says so and stops. Your running
  system and the snapshot it boots from are unchanged. Fix the cause and run the same
  command again.
- Exit status 7: the system volume is not the system this Mac boots next, it is set to go
  back to another snapshot, or this Mac does not boot a snapshot of it. Nothing was changed. Restart and run the command again; if it
  still refuses, use `uninstall --sealed`.
- Exit status 8: a macOS update is staged. Nothing was changed. Stop the staging (see
  [Why a change can be undone at the next boot](#why-a-change-can-be-undone-at-the-next-boot)),
  restart and run the command again.
- `bless` fails, or the new snapshot is not right: the files are already changed on the
  mount, but the Mac is set back to boot the snapshot it was going to boot, so the next boot
  does not use them. Run the same command again.
- Video stops working after the reboot: uninstall, or use the second way under "How to
  undo".
- The Mac does not boot after an install or uninstall (it stops right after OpenCore,
  before the Apple logo): start macOS Recovery and open Terminal. Find your system volume
  with `diskutil list` (the one named like your Mac's disk, without "- Data"), then:

  ```bash
  diskutil unmount /Volumes/<your volume>
  mkdir -p /Volumes/sysrw
  mount -t apfs -o nobrowse /dev/diskXsY /Volumes/sysrw
  bless --mount /Volumes/sysrw --bootefi --last-sealed-snapshot
  ```

  Use your volume's name and its `diskXsY`. Restart: the Mac boots the last sealed
  snapshot, from before the change. `bless --mount /` does not work in Recovery, because
  that volume is read-only there.

## The loader kext

Only for a Mac without AMFIPass. `install/decoders.sh check` says whether yours needs it
(the check "macOS accepts the plug-ins").

```bash
install/loader.sh check                 # changes nothing; ends in one line
sudo install/loader.sh install          # then reboot
sudo install/loader.sh uninstall        # then reboot
```

Install the decoders and the kext from the same build: the kext lets through only the
plug-ins it was built with. The order does not matter, as long as both are done before the
reboot.

### Which EFI

Without `--efi` the script takes the EFI partition OpenCore says it started from. OpenCore
only says so when `Misc > Security > ExposeSensitiveData` has bit `0x1`; otherwise the
script takes the only partition that holds OpenCore. When there are several, it compares
each copy's `Kernel > Add` with the kexts this Mac is running: the copy with the same
versions is the one this Mac started from (an old copy on another disk holds older versions
of some of them). When the copies are identical it takes the one on the disk macOS runs
from and says that this is a guess, naming the other partition. When even that cannot
tell, it lists them and stops: run it again with `--efi diskNsM`. `--efi-folder DIR` works
on a folder that holds `EFI/OC` instead, such as a USB stick that is already mounted, or a
copy. `check` says so before any install, when it can tell without mounting anything: a
check row "EFI partition to install on" appears when more than one mounted EFI partition
holds OpenCore.

### What `install` checks first

Nothing is changed until all of these hold:

| Check | Why |
|---|---|
| The kext is built and lists the plug-ins in `decode/build` | a kext built for other plug-ins refuses them |
| macOS is Sequoia 15 or Tahoe 26 | the kext only starts there |
| The EFI holds OpenCore and Lilu 1.7.0 or newer, enabled in `config.plist` | the kext is a Lilu plug-in |
| `config.plist` is an XML OpenCore config that can be read | OpenCore needs XML |
| There is room on the partition | the copy is made next to the old one first |

`check` also says whether the kext is needed at all: with AMFIPass running or AMFI switched
off, the plug-ins load without it.

### What `install` changes

All of it on the EFI partition:

1. The kext is copied to `EFI/OC/Kexts/VCNVTLoader.kext.new`, compared with the original,
   and swapped in. A copy that was there before is replaced; the same build is left alone.
2. One entry is added to `Kernel > Add` in `config.plist`, after Lilu. A backup named
   `config.plist.backup-<date>-<time>-pre-vcnvtloader` is written next to it first. The
   edit is checked: the new file must be the old one plus the entry, nothing else. An entry
   that was there with other settings (switched off, for example) is replaced.
3. The result is read back as OpenCore will find it.

The partition is mounted if needed and unmounted again, also when the script stops early.
The kext is copied before its entry is added, and `uninstall` removes the entry before the
kext, so an interrupted run never leaves an entry that points to a missing kext.

### If the Mac does not start

Start it from another EFI (the USB stick) and copy the backup over
`EFI/OC/config.plist`, or add `-vcnvtoff` to the boot arguments. The install prints the
name of the backup. See [Undo everything](#undo-everything) to remove all parts.

## The GPU sensors

Optional, and independent of everything else here. See
[sensors/README.md](../sensors/README.md) for what it shows.

```bash
install/sensors.sh check                 # changes nothing; ends in one line
sudo install/sensors.sh install          # then reboot
sudo install/sensors.sh uninstall        # then reboot
sudo install/sensors.sh uninstall-tools  # only gpucontrol and gpusensors, when the kext is gone
```

The commands go to `/Library/PrivilegedHelperTools`, root's and outside the `/usr/local` tree
Homebrew owns on an Intel Mac, and are linked in `/usr/local/bin` when that folder is root's
too. Where it is not, `check` says to run them by their full path.

It puts the kext on the EFI the same way `loader.sh` does (the code is shared:
`efikext.zsh`), with the same choice of EFI, the same backup of `config.plist` and the same
rescue (boot-arg `-gpusensoff`; see [Undo everything](#undo-everything)). Before anything is
changed it also checks that the card is a Navi 21 or a Navi 23, and that the driver function
the kext reads from starts on this Mac as the kext expects.

## The encoding fix

This part is optional and separate. It never touches the decoders or the system volume.
It has two halves:

- **The service.** A small program that runs in the background and corrects two settings
  in Apple's encoder process. It works at once, with no reboot.
- **The kext.** `VCNEncodeFloor.kext`, a kernel extension that OpenCore loads at boot. It
  keeps the video engine's clocks up while encoding. It needs Lilu and a reboot.

```bash
install/encoder.sh check                                 # changes nothing
sudo install/encoder.sh install                          # the service only
sudo install/encoder.sh install --efi auto               # find the OpenCore EFI automatically
sudo install/encoder.sh install --efi disk0s1            # or name the partition, then reboot
sudo install/encoder.sh uninstall --efi disk0s1          # remove both (--efi auto also works), then reboot
```

`--efi` accepts a partition identifier (`diskNsM`, as listed by `check`) or `auto` (the
partition OpenCore says it started from, else the only EFI partition with OpenCore), for
both `install` and `uninstall`. Unlike `loader.sh` and `sensors.sh`, `encoder.sh` does not
take `--efi-folder`, and unlike the standalone package's `install.sh`, it does not take a
mount point such as `/Volumes/EFI`.

### What `check` looks at

| Check | What it means |
|---|---|
| Encoding fix package present | `encode/dist/VCNEncodeFix-<version>` exists and its files match their checksums. Run `./build.sh encode` |
| macOS build validated for encoding | Your macOS build must have `"encode": true` in `validated-builds.json` |
| Encoder files match | The service found the exact code it corrects in Apple's files |
| Access to the encoder process | A warning only. The service needs SIP's "Debugging Restrictions" off (bit `0x4` in `csr-active-config`). See `encode/README.md`, Requirements. The kext works without it |
| Navi 21 GPU | Radeon RX 6800, 6800 XT and 6900 XT (Navi 21), plus RX 6950 XT and RX 6900 XT XTXH when OpenCore presents them as `0x73BF` (never run); see [docs/hardware.md](../docs/hardware.md). Stops on any other card |
| Lilu loaded | A warning only. The kext needs Lilu. The service does not |

`install/encoder.sh` stops if the `Navi 21 GPU` check fails and has no `--force` option.
To test on another card (such as Navi 23), run the package's own installer directly with
`--force` (`sudo encode/dist/VCNEncodeFix-<version>/install.sh --force [--efi /Volumes/EFI]`):
`--force` skips only the GPU check and still checks the macOS build patches and EFI.

It also shows whether the service is installed and running, whether the kext is loaded,
and, for each EFI partition that is mounted, whether it holds OpenCore, the config entry
and the kext. `check` never mounts a partition.

### What `install` changes

`encoder.sh` runs the checks, then hands over to the package's own `install.sh`.

The service:

- `/usr/local/libexec/vcnencodefix` (the program)
- `/Library/LaunchDaemons/com.droga.vcnencodefix.plist` (starts it at boot)
- `/etc/newsyslog.d/vcnencodefix.conf` and `/var/log/vcnencodefix.log` (its log)
- An earlier test version named `com.droga.vcnpreset` is removed if it is there.

With `--efi`, also the kext:

- The partition is mounted if it is not, and unmounted again at the end.
- It must hold `EFI/OC/config.plist`, `EFI/OC/OpenCore.efi` and `EFI/OC/Kexts/Lilu.kext`
  (1.7.0 or newer, enabled in `config.plist`), and enough free space. An entry for the kext
  that is disabled, before Lilu or with other settings is refused (exit status 3): fix or
  remove it by hand. If any of this fails, nothing is changed, the service included.
- `VCNEncodeFloor.kext` is copied into `EFI/OC/Kexts`.
- One entry is added to Kernel > Add in `config.plist`, or the MinKernel of an entry written
  by an earlier version is updated. A copy of the file is saved first, next to it, as
  `config.plist.backup-<date>-<time>-pre-vcnencodefix`. The edit is checked afterwards.

### How to undo

- `sudo install/encoder.sh uninstall` removes the service. The log file is kept.
- `sudo install/encoder.sh uninstall --efi diskNsM` (or `--efi auto`) also removes the kext
  and its config entry. The kext stays loaded until you reboot.
- If the Mac does not start after adding the kext: boot another EFI (your USB stick), then
  either add `-vcnflooroff` to boot-args or copy the backup over `EFI/OC/config.plist`.
- To remove all parts together, see [Undo everything](#undo-everything).

## DaVinci Resolve (VP9 in WebM and Matroska)

Optional. `sudo install/resolve.sh install` makes DaVinci Resolve decode VP9 in `.webm` and
`.mkv` files with the GPU, as it already does for MP4. Close Resolve first. The script
copies `vcnresolve.dylib`, adds one weak load command for it to Resolve's executable, and
signs Resolve again, which takes about a minute. `install/resolve.sh check` tells you in
one line whether it works. `sudo install/resolve.sh uninstall` takes it off. Run install
again after each Resolve update. Why and how: `resolve/README.md`.

## The list of validated builds

`validated-builds.json` has one entry per macOS build:

| Field | Meaning |
|---|---|
| `build`, `product`, `name` | The macOS build, for example `25G342`, `26.7.3`, `Tahoe 26.7.3` |
| `driverUUID` | The identifier of that build's AMD video driver (`AMDRadeonVADriver2`). Two builds with the same value have the same driver |
| `av1`, `vp9` | `true`: decoded correctly on a real card. `"untested-on-gpu"`: the driver was checked but nobody ran it yet. `false`: the decoder refuses this driver |
| `legacy` | The same, for the MPEG-2, VC-1 and MPEG-4 plug-ins, which share one list |
| `encode` | `true`: the encoding fix was checked on this build |

The decoders carry their own copy of the driver identifiers (`kValidatedDrivers` in
`decode/av1/vcnav1.c`, `decode/vp9/vcnvp9.c` and `decode/common/vcnlegacy.c`). When you add a
build, change every place,
then run:

```bash
install/check_lists.sh
```

It prints both lists and fails if they name different drivers.

## Testing the refusals

`VCNVT_FAKE_BUILD=<build>` makes the checks see another macOS build. For example
`VCNVT_FAKE_BUILD=99Z999 install/decoders.sh check` shows the answer for a build that is
not in the list. It is for testing only.
