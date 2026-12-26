# When macOS updates

Every part of this repository checks the Apple code it works with, and does nothing when it
is not the code it was made for. So an update can switch a feature off, but it should not
make one misbehave. The kexts compare the code itself, so an update that does not touch what
they use does not touch them either; the decoders and the encoding service go by a list of
exact builds. The first part of this page is for someone who has
the parts installed. The second part is for whoever adds support for a new build.

[how-it-works.md](how-it-works.md) explains what each check looks at.

## For a user

### What the update does to each part

| Part | Where it lives | After an update |
|---|---|---|
| Decoders | the system volume | Gone. Install them again (below) |
| VCNVTLoader | your OpenCore EFI | Still there. It acts only if AMFI's function starts as it expects |
| Encoding fix | the service in `/usr/local/libexec` and `/Library/LaunchDaemons`, the kext on your EFI | Still there. The service stays off on a build it was not validated for; the kext works as long as the one function it uses is the same code |
| GPU sensors | your OpenCore EFI | Still there. It acts only if the driver's function starts as it expects |
| JPEG decoder (optional) | the kext on your EFI, the plug-in on the system volume | The plug-in is gone like the decoders. The kext works as long as the driver functions it uses are the same code, and stays off if one differs |

**The decoders are lost.** `install/decoders.sh install` put them into a changed copy of
the system volume and booted from a new snapshot of it. A macOS update writes a new system
volume from Apple's files, and the plug-ins are not in it. Until you install them again,
Safari decodes AV1 and VP9 in software.

**The decoders refuse a driver they do not know.** When a video starts, each plug-in reads
the build identifier of Apple's AMD video driver and refuses to open a session if that
identifier is not on its list. So plug-ins installed on a build whose driver they do not
know (with `--force`, for example) do nothing, and Safari decodes in software. The plug-in
logs the refusal:

```bash
/usr/bin/log show --last 10m --predicate 'subsystem == "com.droga.vtav1vcn"'
/usr/bin/log show --last 10m --predicate 'subsystem == "com.droga.vtvp9vcn"'
```

A line such as `vcnav1_create: AMDRadeonVADriver2 build ... not validated` (AV1) or
`... not validated for VP9` (VP9) means this.

**The encoding service stays off** on a build that is not listed for it and leaves Apple's
encoder alone. Hardware encoding still works, at the speed it has without the fix. Its kext
does not need the list: it stays on unless AMD changed the function it uses, and then its
state says so (`off: Apple's AMD driver changed and this version does not know the new one`,
with the library and the function after it).

### Before you update

Look for the new build in `install/validated-builds.json` of the latest version of this
repository. `install/check_lists.sh` prints the list in short form, one build per line,
and changes nothing:

```bash
install/check_lists.sh
```

- `av1` and `vp9` say `true` (decoded correctly on a card) or `"untested-on-gpu"` (the
  driver was checked, nobody has decoded with it yet): the decoders can be installed on
  that build.
- `false`, or a build that is not in the list: the decoders will not work there yet. If
  you update anyway, Safari decodes in software until a version that lists the build.
- `encode` says `true` when the encoding fix was checked on that build.

### After the update

1. Get the version of this repository that lists the new build, and build it
   (`./build.sh`; see [building.md](building.md)).
2. Run the overall check. It changes nothing and needs no `sudo`:

   ```bash
   install/check.sh
   ```

   It prints one line per part and an `Overall:` line. `install/check.sh --full` also
   shows every single check.
3. Do what the decoders' line says:
   - **ready**: `sudo install/decoders.sh install`, then reboot.
   - **blocked, this macOS build is not validated**: wait for a version that lists it.
     `sudo install/decoders.sh install --force` exists, but only for someone who has checked
     the new driver: a wrong message to an unchecked driver can hang the GPU until a
     reboot. And when the driver itself changed, the plug-ins refuse it anyway, so
     `--force` gives you plug-ins that do nothing.
   - a check marked **FAIL** for authenticated-root: run
     `csrutil authenticated-root disable` from Recovery, then run the check again.
   - **blocked, Apple's plug-ins are damaged**: `sudo install/decoders.sh repair`, then
     reboot. See [install/README.md](../install/README.md) first.
4. If the loader kext's line says the running kext was built for other plug-ins, or tells
   you to run `sudo install/loader.sh install`, do that as well. The kext lets through only
   the exact plug-ins it was built with, so new plug-ins need the kext of the same build.
   Do both before the one reboot.
5. If the encoding fix's line says an update is ready, run
   `sudo install/encoder.sh install`, adding `--efi auto` (or `--efi diskNsM`) when the kext is part of the
   update.
   Steps 3 to 5 can also be done in one go: `install/install.sh plan` lists what this Mac
   needs, and `sudo install/install.sh` installs it (add `--with-encoder` or
   `--with-sensors` for those parts).
6. After the reboot, run `install/check.sh` again. `Overall: working` means the decoders
   are installed and macOS lets Safari use them. It ends with status 0 only then.

Each part has its own check if you want more detail: `install/decoders.sh check`,
`install/loader.sh check`, `install/encoder.sh check`, `install/sensors.sh check`. For the
encoding fix, `doctor.sh` in the package folder (`encode/dist/VCNEncodeFix-<version>`)
says why a half is off.

### The kexts on the EFI

They are not on the system volume, so the update leaves them in place. Each one checks the
Apple code it hooks every time it starts:

- **VCNVTLoader** acts only when the two AMFI functions it uses start the way they did in
  the builds it was checked with. Otherwise `ioreg -r -c VCNVTLoader -l` shows a `Status`
  that starts with `off:`, `install/loader.sh check` says the kext is loaded but does
  nothing, AMFI refuses the plug-ins, and Safari decodes in software.
- **GPUSensors** reads one driver function only when its first 17 bytes are the expected
  ones. Otherwise its `Status` is `off: function does not start as expected`;
  `sensors/build/gpusensors` still shows what macOS publishes by itself.
- **VCNEncodeFloor** and **VCNJpeg** compare the whole code of every driver function they use
  with the code they were made for. When something differs, their state on `IOResources`
  (`ioreg -rd1 -c IOResources | grep VCN`) starts with `off:` and names the function.

They start only on the macOS versions in their Lilu settings: VCNVTLoader and GPUSensors on
Sequoia 15 and Tahoe 26, VCNEncodeFloor on Sonoma 14 to Tahoe 26. The boot arguments
`-vcnvtbeta`, `-gpusensbeta` and `-vcnfloorbeta` lift only that version limit, not the
build checks above. Each kext has its own off switch too: `-vcnvtoff`, `-gpusensoff`,
`-vcnflooroff`; `-vcnrecoveroff` turns off only the restart of a hung video engine and what
keeps it from hanging, and `-vcnpoweroff` only the second.

## For the maintainer

A new macOS build gets support part by part. Nothing here is automatic: each list is
changed by hand, after the checks below. Apple's files and anything made from them (kernel
collections, shared caches, disk images, disassembly, `dscdiff.py` output) stay out of this
repository.

Write down what was run, on which card and build, in [status.md](status.md).

### The decoders: the driverUUID rule

The decoders work with one Apple file, `AMDRadeonVADriver2`. Its build identifier (its
`LC_UUID`) decides everything:

- The same UUID as a build already in the list means the same binary. The new build only
  needs an entry in `install/validated-builds.json`. No code changes.
- A new UUID means a new driver. Its decode path must be compared and run on a card before
  the UUID goes into any list.

The UUID is listed in three places, and they must agree:

| File | What it holds |
|---|---|
| `install/validated-builds.json` | One entry per macOS build: `build`, `product`, `name`, `driverUUID`, `av1`, `vp9`, `encode`. The installers read it |
| `kValidatedDrivers` in `decode/av1/vcnav1.c` | The driver UUIDs the AV1 plug-in accepts |
| `kValidatedDrivers` in `decode/vp9/vcnvp9.c` | The driver UUIDs the VP9 plug-in accepts |

In the JSON, `av1` and `vp9` are `true` once the build decoded the conformance streams
correctly on a card, `"untested-on-gpu"` when the driver was checked but nobody decoded
with it yet, and `false` when the plug-in refuses this driver. A build may be listed with
both `false` for the encoding fix alone (Sonoma 14.8.9 is).

`install/check_lists.sh` compares the JSON with the two C lists and fails when a build
marked usable has a driver missing from a C list, when a C list holds a driver no usable
build names, when one driver is usable for one build and `false` for another, or when an
entry is malformed. `tests/run.sh` runs it on every run.

#### Validating a new build

The steps are in [decode/tests/gpu/README.md](../decode/tests/gpu/README.md), "Validating a
new macOS build". In short:

1. Read the driver's UUID.
   - On a Mac running that build: `decode/build/gpu/driveruuid` (built by
     `decode/tests/gpu/build.sh`; it loads the driver's code to read the header and sends
     nothing to the GPU).
   - Before installing it: turn the update's system image patch into a disk image with
     `decode/build/gpu/rawpatch <patch> <out.dmg>` (for example the patch
     `payloadv2/image_patches/cryptex-system-x86_64`), mount it read-only, and run
     `dscdiff.py info` on its shared cache:
     ```bash
     python3 tools/driver/dscdiff.py info \
       <mount>/System/Library/dyld/dyld_shared_cache_x86_64h AMDRadeonVADriver2
     ```
2. Same UUID as a listed build: add the entry to `install/validated-builds.json` with that
   `driverUUID`, and `av1` and `vp9` set to `"untested-on-gpu"` until someone decodes on
   that build (15.8.3 is listed so, with the same driver as 15.8.2). Run
   `install/check_lists.sh`. Done.
3. New UUID: compare the driver with a validated one,
   `python3 tools/driver/dscdiff.py diff <old cache> <new cache> AMDRadeonVADriver2`
   (needs `pip install capstone`). It masks code that only moved. Review every changed
   function on the decode path, and `VAContext::submitDataBuffers`, which the dry runs
   trap.
4. On the new build, in this order: `probe_ctx`; the AV1 dry run with
   `tools/driver/dryrun.py`; one small GPU run (`decode_ivf` on a 16x16 vector); all the
   vectors; then the VP9 dry runs with `tools/driver/dryrun_vp9.py` and the VP9 runs.
   On a driver that is not listed, `decode_ivf` and the AV1 dry run need
   `VCNAV1_ALLOW_UNVALIDATED_DRIVER=1` (in lldb's environment for the dry run), set only
   after a dry run passed. VP9 has no such override: add the UUID to
   `decode/vp9/vcnvp9.c` only after the AV1 checks and the function compare. Read the
   warnings in the GPU test README first: these runs can hang the GPU.
5. Last, `vtav1test` and `vtvp9test` with `-load`, and the pages in `tests/web/`.
6. Add the UUID to both `kValidatedDrivers` lists and the build to the JSON, and run
   `install/check_lists.sh`.

A change to either C list changes the plug-ins, so their code directory hashes change too.
Then:

- rebuild VCNVTLoader (`decode/loader/build.sh`) so that it lists the new plug-ins, and
  ship the two together;
- when a release is published, add the `CDHash` of its plug-ins to
  `decode/loader/released-builds.txt`, so a later kext still accepts them.
  `decode/loader/released_builds.py` reads the packages of the release tags and prints the
  lines that are missing;
- whoever signs the plug-ins with their own certificate authority signs the new ones.

### The encoding fix: per-build tables

The encoding fix works with three Apple files, so its support is per macOS build, not per
driver UUID: Tahoe 26.7.2 has the same video driver as 26.7.3 and is still
`"encode": false`. A build needs an entry in each table below. The service matches by
`LC_UUID`. The kext has no such table (see [below](#vcnjpeg-and-vcnencodefloor)).

The same `LC_UUID` does not promise the same bytes. macOS 26.7.5 has the four libraries of
llrc of 26.7.4, but its shared cache holds VideoToolbox one page further while the data stayed
in place, so an instruction that reads that data holds another distance. The service looked for
the old bytes, found none and left llrc off. For that, `kLlrcBuilds` may have two entries with
the same four UUIDs, and the service takes the one whose bytes are there. The other tables have
no such distance in their bytes, or the library did not move.

| Table | File | For |
|---|---|---|
| `kPresetBuilds` | `encode/tool/patches.c` | `AMDRadeonVADriver2`: the UUID and the bytes of the preset site |
| `kWideBuilds` | `encode/tool/patches.c` | `AppleGVAHEVCEncoder`: the UUID and the bytes of the call site |
| `kWidedecBuilds` | `encode/tool/patches.c` | `AMDRadeonVADriver2`: the UUID and the bytes of the HEVC width check and of the reference buffer size (`encode/tests/widedec_test.c` checks a copy given in `WIDEDEC_IMAGES`) |
| the call site and cave of each build | `encode/tests/wide_test.c` | The CPU test of the wide patch |

Then set `"encode": true` for the build in `install/validated-builds.json`.

So far each build was checked by reading the code (the same fields and offsets as 26.7.3)
and by running the wide patch on the CPU at that build's call site
(`encode/build.sh` runs `wide_test`). Only 26.7.3 has run on a card here; a user reported
15.8.3 on an RX 6900 XT. Sonoma 14.8.9 and 14.8.10, Sequoia 15.8.2, 15.8.4 and 15.8.5 and
Tahoe 26.7.5 have not run on a card.

On a Mac running the new build, `install/encoder.sh check` shows in "Encoder files match"
whether the service's tables cover its files (`vcnencodefix status` says which build is not
validated), and the kext's state is the `VCNEncodeFloor` property of `IOResources`
(`ioreg -rd1 -c IOResources | grep VCNEncodeFloor`). The encoding fix keeps its own history
in `encode/CHANGELOG.md`.

### VCNVTLoader

The kext has no list of macOS builds. It accepts any AMFI whose failure function
(`_library_validation_failure`) starts with a plain prologue and whose code directory hash
accessor starts with the 13 bytes read in the builds below
(`decode/loader/allow_logic.hpp`). To check a new build before booting it, read those
functions from its boot kernel collection and give them to the test:

```bash
python3 tools/driver/amficheck.py <label>=<path>/BootKernelExtensions.kc > entries.txt
decode/build.sh tests
decode/build/tests/loadertest entries.txt
```

`tests/run.sh` does the same with the running Mac's own collection. Checked so far:
14.8.9, 14.8.10, 15.8.2 to 15.8.5 and 26.7.2 to 26.7.5. Not checked: 26.7.1. Not booted on
Sequoia.

The kext's own list is of plug-in builds, not macOS builds: see the end of the decoders'
section above.

### GPUSensors

The kext has no list of macOS builds either. Its one build check is the first 17 bytes of
`_PEM_CWDDEPM_QueryPMLogData` (`kPrologue` in `sensors/kext/pmlog_logic.hpp`). To check a
new build, read the function from its system kernel collection and give it to the test:

```bash
python3 tools/driver/kcfunc.py com.apple.kext.AMDRadeonX6000HWLibs \
  _PEM_CWDDEPM_QueryPMLogData <label>=<path>/SystemKernelExtensions.kc > entries.txt
sensors/build.sh tests
sensors/build/tests/pmlogtest entries.txt
```

Do the same for `com.apple.kext.AMDRadeonX6800HWLibs`. `install/sensors.sh check` makes
the same comparison for the library the running Mac loads, and `tests/run.sh` checks the
running Mac too.

The prologue says nothing about the table itself: what each id means was read in the
driver, the fine points in that of 26.7.3 ([sensors/README.md](../sensors/README.md)).
After booting a new build, `sensors/build/gpusensors --compare` must show the same values
as macOS for the readings both publish (see [testing.md](testing.md)).

### VCNJpeg and VCNEncodeFloor

These two have no list of macOS builds. When the driver loads they look for every function
they call, hook or whose layout they rely on, and compare its whole code with the one that was
read (`kextcheck/code_check.hpp`). The addresses the linker fills in are left out, because they
move with every build; where such an address leads to another function of the list, it must lead
there. Whatever does not match, the kext does nothing and its state says why, in one of two
sentences:

- `off: Apple's AMD driver changed and this version does not know the new one`;
- `off: another plug-in is using the same part of Apple's AMD driver`.

The library, the function and the detail follow in brackets. `install/jpeg.sh check` and
`install/encoder.sh check` print the state as it is.

Another Lilu plug-in may route a function of the list before or after them: Lilu writes a jump
over its first bytes, and the check compares the rest and goes on. The second sentence is only
for a function the kext has to route itself when the other plug-in left a short jump there,
which Lilu answers with a panic. None of the plug-ins looked at (the kexts of this folder,
WhateverGreen 1.7.2, RadeonSensor 0.3.3 and the usual ones from the same authors) uses a
function of the lists.

To know before an update whether they will work with it, give the new build's kernel collection
to the same check:

```sh
kextcheck/build.sh
kextcheck/build/check_build <SystemKernelExtensions.kc of the new build>
```

Without a file it looks at this Mac's, and with `--routed` it also loads the kexts beside each
other, in both orders, and beside a plug-in that routed each function before. If it says `the code it was made for` for every line,
nothing has to be done. The lines `engine recovery` are the part of VCNEncodeFloor that starts a
hung video engine again: if only those say otherwise, the clock floor goes on without it. If a function changed, read what changed in it, correct the kext if
needed, and make the tables again with the builds that are to be supported. A function that was
read in two shapes keeps both. The builds with symbols go first, because 14.8.9 ships the
libraries stripped and its functions are found by the code of the others:

```sh
for t in jpeg/kext/jpeg_code encode/kext/encode_code encode/kext/recover_code; do
  python3 kextcheck/gen_table.py $t.txt $t.hpp \
    --build "26.7.3 (25G342)" <SystemKernelExtensions.kc of 25G342> \
    --build "26.7.4 (25G422)" <SystemKernelExtensions.kc of 25G422> \
    --build "26.7.4 (25G429)" <SystemKernelExtensions.kc of 25G429> \
    --build "26.7.5 (25G450)" <SystemKernelExtensions.kc of 25G450> \
    --build "15.8.2 (24H232)" <SystemKernelExtensions.kc of 24H232> \
    --build "15.8.3 (24H241)" <SystemKernelExtensions.kc of 24H241> \
    --build "15.8.4 (24H326)" <SystemKernelExtensions.kc of 24H326> \
    --build "15.8.5 (24H350)" <SystemKernelExtensions.kc of 24H350> \
    --build "14.8.9 (23J631)" <SystemKernelExtensions.kc of 23J631> \
    --build "14.8.10 (23J643)" <SystemKernelExtensions.kc of 23J643>
done
```

A kext that starts to use one more function needs it in its `.txt` first, with `routed` at the
end of the line if the kext routes it.

`jpeg/kext/jpeg_layout.hpp` holds the offsets VCNJpeg reads inside the driver's objects; the
functions that use those offsets are in its list. Only 26.7.3 ran on a GPU (RX 6800 XT). In `install/validated-builds.json`, `jpeg` is `true` or `"untested-on-gpu"` for
the builds the table was made from and `false` for one nobody has read, where the installer
warns and the kext decides (`install/check_lists.sh` compares the two).

### A new macOS version

The version limits are in each kext's `PluginConfiguration` (`kern_start.cpp`):
`KernelVersion::Sequoia` to `KernelVersion::Tahoe` for VCNVTLoader and GPUSensors,
`KernelVersion::Sonoma` to `KernelVersion::Tahoe` for VCNEncodeFloor. The installers check
the version too: `decoders.sh` accepts Sequoia 15 to Tahoe 26, and `loader.sh` and
`sensors.sh` Sequoia 15 and Tahoe 26. Change these only together with the build checks
above.
