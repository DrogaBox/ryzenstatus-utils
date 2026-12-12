# Batch 177: GPU commands when /usr/local/bin belongs to the user

Worktree `.claude/worktrees/gpu-tools-root-dir`, branch `fix/gpu-tools-root-dir` (from main).

## Problem

On Intel Macs with Homebrew, `/usr/local` and every folder under it belong to the user.
`GPU/install/sensors.sh` (`tools_install`, `tool_dir_unsafe` / `gpu_dir_unsafe`) therefore
refused to copy `gpucontrol` and `gpusensors` there ("belongs to izzy, not root"), and
"Install tools" always failed. The refusal is correct: the app runs
`/usr/local/bin/gpucontrol arm` as root through the administrator dialog
(`GPUControlPage.swift:265-280`), so the file must be one only root can change.

## The folder picked

`/Library/PrivilegedHelperTools`. Why:

- Homebrew on Intel owns `/usr/local` itself, so **every** `/usr/local/...` path fails the
  whole-path rule (`gpu_dir_unsafe` walks up through `/usr/local`). No subfolder works.
- `/Library/PrivilegedHelperTools` exists on macOS, is `root:wheel` mode `1755` (no group or
  other write, no ACL), is outside Homebrew's tree, has no spaces, and is the conventional
  place for a helper that runs as root.
- `/Library/Application Support/...` would work too but has a space: the AppleScript
  `do shell script "<command>"` and every caller would need inner quoting. Avoided.
- `/usr/libexec` is SIP-protected; `/var/root` is not a tools folder.

`gpusensors` is a reader, not a root helper, but it travels with `gpucontrol` and the same
folder keeps one rule for both.

`/usr/local/bin` is now only a link folder. The link is made only when
`gpu_dir_unsafe /usr/local/bin` passes (root-owned, no group/other write, no ACL); on this Mac
it does, on a Homebrew Intel Mac it does not. When it does not, the link is skipped, our older
root-owned copy there is removed, and the check row says to run the full path. "Install tools"
succeeds in both cases.

## Changes

- `GPU/install/common.zsh`: `GPU_TOOL_DIR=/Library/PrivilegedHelperTools`, new
  `GPU_LINK_DIR=/usr/local/bin`; `gpu_tools_look` scans both and treats a link to our real
  file as ours.
- `GPU/install/sensors.sh`:
  - `tools_install` creates the real folder root's, copies both binaries there, then calls
    `tools_link`.
  - `tools_link` makes `/usr/local/bin` links only when that folder is safe; removes our older
    copy/link there; leaves another program's file alone; never fails the install.
  - `tools_check` reports the real file and the link, marks a skipped link as information
    (with the full path) instead of a failure.
  - `tools_uninstall` removes the link (only when it points to our real file), an older copy
    that is ours, the real files, and the now-empty real folder. Foreign files stay.
- `Source`/app: `GPUControlArmTool.installedPath =
  /Library/PrivilegedHelperTools/gpucontrol`, `armCommand` follows it;
  `GPUControlBootArm.folders = ["/Library/PrivilegedHelperTools", "/Library", "/"]`.
- UI text that named `/usr/local/bin` (app's `notInstalled` in all languages, installer
  messages, install plan, README) now names the real folder (and the link where relevant).
- Tests updated (`GPUControlPageTests`, `GPUControlBootArmTests`,
  `GPUInstallerDMGTests` comment, `GPU/tests/{command_paths,install_paths,install_plan}.sh`).
  Added a page test: a user-owned `/usr/local/bin` does not stop the button, because the
  dialog runs the real folder; and the user-owned tools-folder case is still unsafe.

## Proof

- `./build.sh --test`: `TESTS OK (41364 checks)`, `BUILD_TEST_EXIT=0`. The first run failed the two
  checks below; both were fixed and the second run passed:
  - `GPUControlPageTests`: the unreadable-folder case now removes `/Library` (a folder in the new
    path) from the table instead of the old `/usr`.
  - `GPUInstallerDMGTests`: the committed parts zip was stale. `ReleaseAssets/GPU-Package.zip` was
    rebuilt with the four changed install scripts and its `SHA256SUMS` regenerated; the new
    `GPU_PAYLOAD_SUMS_SHA256` in `Tools/make-dmg.sh` is
    `3ffe477cf1801b19622cf2e69ac7e76f5b4d5da43dd6f4ff70a3c763b3098491`. The unpacked zip verifies
    against its `SHA256SUMS` and its `SHA256SUMS` hash matches the pin.
- `GPU/tests/install_plan.sh`, `install_paths.sh`, `command_paths.sh`, `amfidetect.sh`,
  `nootrx_warning.sh`, `efi_tiebreak.sh`: all exit 0. `command_paths.sh`: "177 command paths, all
  there". `install_paths.sh`: both `/usr/local/bin` and `/Library/PrivilegedHelperTools` are safe
  on this Mac.
- Not run: `GPU/tests/loader_install.sh` and `fetch_media.sh` need the GPU build artifacts and the
  downloaded test media; this change does not touch them. `GPU/tests/run.sh` was not run for the
  same reason (it builds all the kexts and needs the GPU deps).
- Nothing was installed on this Mac and the installer was not run as root.

## CHANGELOG sentence (for the next release entry, no `[Unreleased]` heading)

The GPU commands now go to `/Library/PrivilegedHelperTools`, a folder only root can change,
and are linked in `/usr/local/bin` only when that folder is root's too; on an Intel Mac with
Homebrew "Install tools" no longer fails with "belongs to the user, not root".

## Commits

- One commit on `fix/gpu-tools-root-dir` with the app, installers, tests, docs, the rebuilt parts
  zip and the new pin. Author Droga. No push, no tag.
