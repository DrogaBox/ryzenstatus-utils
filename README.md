<p align="center">
  <img src="docs/assets/readme/header.png" width="100%" alt="RyzenStatus: your Ryzen hackintosh, in the menu bar. Tosh, the DrogaBox capybara, drinks mate in a hammock hung from the menu bar">
</p>

<h1 align="center">RyzenStatus</h1>

<p align="center">
  A menu bar app for macOS: system monitor, AMD Ryzen power and fan control, and everyday utilities in one place.<br>
  Free, open source, and everything runs on your Mac.
</p>

<p align="center">
  <a href="https://github.com/DrogaBox/ryzenstatus-utils">GitHub</a> ·
  <a href="#what-you-need">Requirements</a> ·
  <a href="#install">Install</a> ·
  <a href="#everything-it-does">Features</a> ·
  <a href="#private-by-default">Privacy</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <a href="https://github.com/DrogaBox/ryzenstatus-utils/releases"><img src="https://img.shields.io/github/v/release/DrogaBox/ryzenstatus-utils?label=release&color=4c8dff&cacheSeconds=3600" alt="Latest release"></a>
  <a href="https://github.com/DrogaBox/ryzenstatus-utils/releases"><img src="https://img.shields.io/github/downloads/DrogaBox/ryzenstatus-utils/total?color=4c8dff&cacheSeconds=86400" alt="Downloads"></a>
  <a href="https://github.com/DrogaBox/ryzenstatus-utils/actions/workflows/ci.yml"><img src="https://github.com/DrogaBox/ryzenstatus-utils/actions/workflows/ci.yml/badge.svg?branch=main&event=push" alt="CI status"></a>
  <!-- align advertised OS version with Package.swift/Info.plist minimum macOS 14.0 through macOS 26 Tahoe -->
  <a href="#what-you-need"><img src="https://img.shields.io/badge/macOS-14%20to%2026%20AMD%2FIntel-black" alt="macOS 14 to 26 (Sonoma to Tahoe), AMD/Intel"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-blue" alt="License GPL 3.0 or later"></a>
</p>

<p align="center">
  <img src="docs/assets/readme/panel-system.png" width="332" alt="System tab of the menu bar panel with CPU and GPU cards, usage history and memory pressure">
  <img src="docs/assets/readme/panel-amd-power.png" width="332" alt="AMD Ryzen Power tab with fan speed, Auto EPP, package power and temperature graphs, power presets and advanced controls">
</p>

## What it is

RyzenStatus lives in the menu bar. It started as a monitor and power tool for AMD Ryzen Hackintoshes and grew into a set of everyday utilities: a system monitor, fan curves and power presets for Ryzen, GPU sensors and video decoding for Radeon RX 6000 cards, a per app volume mixer, a window switcher, window snapping, clipboard history, a Command Bar, an optional Dynamic Island, and more.

You install only the parts you want. There is no account, no telemetry and no subscription.

## What you need

- **macOS 14 Sonoma through macOS 26 Tahoe**, on an Intel or AMD Mac. The app is built for x86_64.
- **For the AMD pages** (telemetry, fan curves, power presets): a Hackintosh with an **AMD Ryzen CPU** and the two kexts that ship with each release, `AMDRyzenCPUPowerManagement.kext` and `SMCAMDProcessor.kext` (they support macOS 13 Ventura through macOS 26 Tahoe). Supported: Ryzen 1000 through Ryzen 9000, Threadripper 1000 through 7000, and the Raven Ridge, Picasso, Renoir, Cezanne, Rembrandt and Phoenix APUs. The per-family table is in the [driver README](SMCAMDProcessor_Source/README.md#supported-amd-processors). Ryzen 7000 and 9000 (Zen 4 and Zen 5) have the fewest reports so far; the report in **Settings › AMD Ryzen › Hardware Validation** is how support for them gets better.
- **On an AMD APU**, the AMD pages cover the CPU side (telemetry and power). The GPU parts below are for Radeon RX 6000 cards only, not for integrated graphics.
- **Without an AMD CPU**, everything outside the AMD pages works the same. On Intel processors the monitor shows the hottest core's temperature, and Settings › Sensors lists each core.
- **Optional, for AMD Radeon RX 6800, 6800 XT and 6900 XT:** an OpenCore EFI with Lilu 1.7.0 or newer for the GPU parts. Some of them need authenticated root or part of SIP turned off; [GPU/README.md](GPU/README.md#before-you-start) says which.
- **Optional, for Ryzen CPUs with two or more CCDs:** `AMDCCDScheduler.kext`, see [One CCD per app](#one-ccd-per-app-optional).

## Install

### 1. The app

1. Download the disk image from the [releases page](https://github.com/DrogaBox/ryzenstatus-utils/releases).
2. Drag **RyzenStatus** into Applications.
3. Open it. The app is not signed with a paid Apple Developer ID, so macOS blocks the first launch. Open **System Settings › Privacy & Security**, find the note about RyzenStatus and click **Open Anyway**. On macOS 14 you can also Control-click the app and choose Open.

RyzenStatus has no Dock icon: look for it in the menu bar. Once installed, it updates itself.

### 2. The AMD kexts (AMD Ryzen only)

The disk image's **Kexts** folder holds the pair for this release. Copy both into `EFI/OC/Kexts`, add them to `config.plist` under `Kernel › Add` after Lilu and VirtualSMC (`AMDRyzenCPUPowerManagement.kext` first, then `SMCAMDProcessor.kext`), and restart.

- Always install the two kexts together, from the same release as the app. Since 3.50.0, with only one of them replaced, `SMCAMDProcessor.kext` stays off until both are the same version; older ones read wrong values.
- Each changelog entry names the kext version in its title, for example "kexts 3.42.0 (No kext changes)", so you can tell when your EFI needs an update.
- They replace the original SMCAMDProcessor project's kexts (same bundle identifiers): take any older copy out of your EFI.
- Keep a copy of the EFI that boots today. [Installing and updating the AMD kexts](docs/KEXTS.md) has the `config.plist` entries, the check after the restart, and the way back if the Mac does not boot.

After the restart, the kext version row in **Settings › AMD Ryzen › Hardware Validation** should pass.

Without the kexts the app still runs; only the AMD pages stay empty.

### 3. Optional parts

- **GPU RX 6000 folder:** open the RyzenStatus GPU installer there. One window installs or updates the video decoders, the encoding fix, GPUSensors and the JPEG decoder, checks how AMFI is set up, and asks for a password only on the steps that need one. Details in [GPU/README.md](GPU/README.md).
- **AMDCCDScheduler.kext:** also in the Kexts folder. Add it after Lilu, and keep a fallback EFI for the first boot. See [docs/CCD_SCHEDULER.md](docs/CCD_SCHEDULER.md).

## First run and permissions

On the first launch a short onboarding sets the language and asks which bundle you want to start with: **Essentials**, **Windows**, or **Battery and quiet**. You can change everything later.

Every permission is optional. RyzenStatus asks for one only when a feature you switched on needs it, and the feature stays off or runs in a lighter mode if you say no. **Settings › Features › Permissions** lists each permission with the features that use it, and tells you when a permission you granted is no longer needed by anything, with a shortcut to revoke it.

| Permission | Used by | Without it |
|---|---|---|
| Accessibility | Switcher, Dock features, window controls, mouse and keyboard features, snippets, cut and paste | Those features stay off |
| Screen Recording | Switcher and Dock Preview thumbnails, copy text from screen, screen recordings | Previews fall back or stay off |
| System Audio Recording | Per app volume, pan, effects and output routing in the mixer | Apps stay on normal system audio |
| Microphone | Recordings with your voice | Recordings have no voice track |
| Camera | Camera preview mirror | The preview window stays off |
| Notifications | Keep awake, battery, monitor and update alerts | The app stays silent |
| Calendars | Upcoming events in the Dynamic Island | The island shows no events |
| Location | "Time to leave" for calendar events with a place | No travel time is shown |
| Bluetooth | Accessory notices in the Dynamic Island and Bluetooth sleep | Those features stay off |
| Files and folders | WhatsApp Downloads organizer, the cleaner's screenshot sweep | Those folders are not scanned |
| Full Disk Access | Deeper cleaner and uninstaller scans, Repair permissions | Only reachable places are scanned |
| Automation | Now Playing (Music, Spotify), Finder cut and paste, the uninstaller, the Homebrew Terminal handoff | Those players, Finder or Terminal steps stay out of reach |
| Administrator, once | Password free closed lid toggling | A password prompt per toggle |
| Administrator, until restart | Allow GPU Changes | The GPU Control page stays read only |

The shelf and almost every quick toggle need no permission at all. After an update, **Repair permissions** (Settings › Advanced) ties the permissions you already gave back to the new version without granting anything new. Every permission in detail: [docs/PERMISSIONS.md](docs/PERMISSIONS.md).

## Install only what you use

The Features page in Settings installs and uninstalls whole features. What you uninstall disappears from the entire app and stops loading, so it spends no CPU, memory or energy. Nothing is deleted, and installing again brings your old settings back. Features you installed but never switched on are offered for removal in one batch, with Undo. A search field finds a feature by name or description, and every feature has an energy badge saying what it keeps running while on.

<p align="center">
  <img src="docs/assets/readme/settings-features.png" width="720" alt="The Features page in Settings, with the number of installed features, the never turned on batch and the Dynamic Island group">
</p>

Settings is grouped by tool and searchable down to the exact setting. The menu bar panel has an editor with a live miniature to reorder and hide its sections. Settings export to a file and import on a new Mac. The app speaks fifteen languages: English (US), Português (Brasil), Español, Deutsch, Français, Italiano, 日本語, 한국어, Русский, Türkçe, Slovenčina, Українська, 简体中文, 繁體中文 (香港), and 繁體中文 (台灣).

<p align="center">
  <img src="docs/assets/readme/settings-menu-bar.png" width="720" alt="Menu bar settings with a live miniature of the panel, its tabs in order and the menu bar icon gallery">
</p>

## Everything it does

### Know what your Mac is doing

- **Menu bar monitor.** Keep the readings you care about in the bar itself: label above, one line, value only, or icon and value. Usage readings can also be bars, a ring, a history graph or per-core graphs. Network and disk put upload or writes above and download or reads below.
- **Menu bar appearance.** Fixed width or fit to the value, narrow text, high values in system orange and red, monochrome or color graphs, and ten graph palettes for light and dark menu bars. VoiceOver reads the readings as words. Any system symbol can stand in for the RyzenStatus icon.
- **System monitor.** CPU (user and system time, average clock), GPU, memory pressure and app memory, temperatures, disk and power, with history graphs, metric detail pages and widgets in the panel. Click the CPU row for the session's lowest and highest temperature, package power, clock and fan speed.
- **Monitor window.** A window of its own, like Activity Monitor, with Overview, Processes, Processor, Network, History and Diagnostics. Processes is one sortable, searchable table of every app with CPU, memory, GPU and estimated energy. History charts the last 30 days. Control-Shift-Escape opens it from any app. It reads only the section on screen, and nothing while it is closed.
- **CSV log and export.** Settings › Monitor writes one row a second to a file you choose, and saves the history for a range you pick as a CSV.
- **Network.** Live rates in MB/s or Mbps, session totals, the per app list, each interface's local IP address, an optional public IP lookup, AWDL and AirDrop activity when the Wi-Fi driver publishes it, and a built in speed test.
- **Connected devices and world clocks.** A count of connected USB peripherals, and the time in up to 12 cities you choose.
- **Alerts.** Optional notifications for sustained CPU load, CPU and GPU temperature, CPU package power, GPU power, memory pressure, low disk space, low battery, VRAM temperature, CPU or GPU throttling and AWDL activity. Any alert can wait until its reading has stayed over the limit for 10 to 60 seconds.

### AMD Ryzen: power, fans and sensors

All AMD pages live in the **AMD Ryzen** section of Settings: Dashboard, Fans & Cooling, AMD Ryzen Power, AMD Overclocking, Sensors and Hardware Validation. They need the two AMD kexts. The [glossary](docs/GLOSSARY.md) explains the terms below.

- **Telemetry.** Package and per-core temperatures, CCD temperatures, power against the PPT limit, and per-core clocks. The SMU per-core telemetry is in the Monitor's Processor section.
- **Fan curves.** Curves are evaluated inside `AMDRyzenCPUPowerManagement.kext` every 500 ms, with smoothing, hysteresis, ramp limits and an emergency guard (85 °C or more sends the fan to at least PWM 200). They keep running with the app closed and are put back at launch and after the kext reconnects. The editor has four curve slots, a live sensor marker and explicit Apply and Revert, and a curve can follow the GPU temperature. Turning curves off hands the fans to the BIOS but keeps which fan follows which curve.
- **Fan read-back.** Fan speed and duty cycle come from the board's Super I/O chip (Nuvoton NCT6106D, NCT6116D, NCT6122D/NCT6126D, NCT6775F, NCT6776D/F, NCT6779D, NCT6791D to NCT6799D, NCT6701D and the NCT668X series; ITE IT8665E, IT8686E, IT8688E and IT8689E). Fan headers can be named or hidden. Chip details: [docs/SUPERIO.md](docs/SUPERIO.md).
- **Power presets.** Eco, Balance, Performance and Extreme carry the PPT/TDC/EDC and Tctl limits for your CPU's class, with deep idle, boost and EPP. Each card shows the values that apply on your CPU. A preset the kext does not fully apply is not saved as the one in use, and the reason is shown.
- **Auto EPP.** Moves between Eco, Balance and Performance by your idle and load thresholds. Options: an adaptive power limit that trims PPT above a target temperature, an idle clock limit (kext 3.41.0 or later), and a battery mode on Macs with an internal battery.
- **Custom profiles.** Your own combination of every lever, exported to JSON, imported back, or imported from a ZenTune backup. A profile can include **Limit clock speed at idle**, so an idle cap works without Auto EPP.
- **Deep idle (CC6), EPP and SMU controls.** Deep idle switches live, no restart. EPP goes through the CPPC MSRs or, on CPUs that publish CPPC only through ACPI (such as Ryzen 5000 desktop), through PCC. PPT/TDC/EDC (or STAPM/fast/slow on APUs), cHTC, PBO scalar, OC mode, Curve Optimizer and a boost ceiling use the command set of your CPU's family. A control your CPU does not accept says so.
- **Gaming Mode.** One click applies the Extreme preset and keeps the display awake. If the preset cannot be applied, Gaming Mode stays off and says why.
- **Hardware Validation.** Lists every power control your CPU accepts, the deep idle state, which path EPP takes, what the driver found in ACPI, whether another driver attaches to the AMD SMU, and whether GPUSensors.kext found a supported card. **Copy Validation Report** gives a report to attach to bug reports: processor name and CPUID, macOS build, CCD temperatures, per-core clocks, CPPC and EPP, and the CCD scheduler's state. Building it sends nothing to the processor.
- **Apps with Intel-only code.** Also in Hardware Validation: **Scan Apps** looks for apps whose bundled Intel code can fail or crash on AMD processors (the Intel MKL processor check, used by noise suppression in some call apps, and the Intel compiler's memory routines), and links the known fixes. It only reads files; it never patches or re-signs another app.

<p align="center">
  <img src="docs/assets/readme/settings-fans.png" width="720" alt="Fans & Cooling settings with the curve editor, a live sensor marker and the fans assigned to each curve">
</p>

#### What protects the processor from heat

The chip's own limit comes first: AMD rates these processors for 90 °C at the package, and the firmware pulls the clocks back on its own as it gets close. On top of that sits your cHTC limit in AMD Overclocking, which tells the SMU the temperature it should hold, 95 °C at most.

The kext adds two guards the chip does not cover. In CPPC mode it moves EPP to Power Save when the package reaches 95 °C and back when it has dropped to 85 °C, so the cores stop boosting as hard. In OC mode, which is used for an overclock but just as often for an undervolt with fixed clocks, it lowers the fixed clock 200 MHz at a time while the package stays over your cHTC limit, or 90 °C when you set none, and never below 2000 MHz. The voltage is not touched, so an undervolt keeps working, and your own clocks come back once the package has stayed 10 °C under the limit for a second. Setting a clock yourself in the app ends the throttle, and your value is the one that runs.

The kext used to refuse power changes while the package was above 75 °C. That was backwards: a lower PPT, a lower cHTC or a Curve Optimizer offset is exactly how you take heat out of the chip, so those writes now go through at any temperature.

#### One CCD per app (optional)

`AMDCCDScheduler.kext` keeps the threads of each app on one CCD while that CCD has a free physical core, so they share its L3 cache instead of crossing the Infinity Fabric. When the CCD is full, the app spreads to the other one as before. On a Ryzen 9 5900XT a Node worker pool ran 12 to 18% faster depending on the boot, and an all-core zstd job ran at the same speed. It does not choose which CCD an app gets. Two more rules come with 0.4.0 and are off until you switch them on: starting threads on the best cores by the firmware's ranking (`debug.ccd_rank`), and letting an app leave a busy CCD after a rest (`debug.ccd_rest`). They have not been measured on a real machine yet.

It hooks only the kernels it was checked against, byte for byte: macOS 14.8.9, 15.8.2/15.8.3 and 26.7.2/26.7.3. On any other kernel it stays off and says why. So far it has been booted on one 5900XT with macOS 26.7.3. Its state and counters are in **Settings › AMD Ryzen Power › CCD Scheduler**. How it works and every measurement: [docs/CCD_SCHEDULER.md](docs/CCD_SCHEDULER.md).

### AMD Radeon RX 6000 graphics

For the Radeon RX 6800, 6800 XT and 6900 XT on an OpenCore Mac (an RX 6950 XT should work too, but has not been run). macOS ships a working driver for these cards but leaves part of their video engine unused; these parts fill the gaps without replacing any Apple driver. They come in the disk image's **GPU RX 6000** folder, with their own installer. NVIDIA cards and NullMoth are not supported or tested. The decoders were tested only with Apple's GPU firmware, so the installer shows a warning when NootRX is loaded.

- **Hardware video decoding.** Safari, Chrome and Firefox play AV1 and VP9 on the GPU, YouTube in 4K60 included, with HDR colour information. Video keeps playing through a system sleep. Optional decoders handle MPEG-2, VC-1 and MPEG-4 (macOS 15.8.2, 15.8.3 and 26.7.2 to 26.7.4) and JPEG / Motion JPEG (macOS 26.7.3). VP9 in WebM and Matroska can decode on the GPU in DaVinci Resolve with an optional library.
- **Hardware encoding.** HEVC and H.264 encoding keep the video engine's clocks up, so OBS records 4K60 without repeated frames. The encoding fix also corrects 10-bit HEVC (Main10), decodes Continuity Camera and FaceTime video on the GPU, fixes outgoing FaceTime video on MacPro7,1 and iMacPro1,1 board IDs, and has an optional low-latency H.264 mode for call apps (off by default).
- **GPU sensors.** With GPUSensors.kext: edge, memory and VR temperatures, voltages, throttling, video and fabric clocks and the PCIe link, which Apple's driver reads and keeps hidden.
- **GPU control.** With GPUSensors.kext, on the RX 6800 XT and RX 6900 XT: power limit, a five-point fan curve (zero RPM can be switched off, so the fan always spins, but not forced on), minimum and maximum GFX clock, GFX undervolt, an Overclock section (off by default), and named profiles. Every range comes from the card itself, and everything goes back to stock when RyzenStatus quits, stops answering or the Mac sleeps. Memory clock and fast timings are not offered because the macOS driver cannot apply them. Changes need your administrator password until restart; **Allow changes after restart too** brings remembered settings back after a reboot. Every control and limit: [docs/GPU_CONTROL.md](docs/GPU_CONTROL.md).

Every part runs only on the macOS builds it was checked against and stays off on any other one. What each needs, what was run on which card, and how to build it: [GPU/README.md](GPU/README.md).

### Sound, media and Now Playing

- **Volume mixer.** A volume slider for each app, with boost past 100 percent. Each app also gets a pan control, an effect chain of any installed Audio Unit effects, and a level meter. The output row shows its volume in decibels. Audio from processes that belong to no app shares one "Other / System audio" row. No audio driver needed.
- **Per app output.** Send music to the speakers and a call to your headset at the same time.
- **Output switcher and audio priority.** Cycle between chosen outputs with one shortcut, rank your devices so the best one connected is used, and lower the volume when headphones disconnect. Monitor speakers controlled over DDC are supported.
- **Microphone tools.** Pin your preferred input, and mute every microphone with a click or shortcut. Mic Mute checks that every input really reached zero, and an option lets call apps unmute.
- **Music app blocker.** Stops the Music app from launching on a media key or headphone connection, and opens the player you prefer instead.
- **Every player.** On macOS 15.4 and later, TIDAL, browsers, video players and every other app that publishes what it plays show up with title, artist, position, cover and controls.
- **Now Playing.** A floating player, live animated Apple Music covers, synced lyrics and song credits, transport controls with global media hotkeys, and a menu bar item with the track and a progress bar.

### Dynamic Island and companion

- **Dynamic Island.** An optional island at the top of the screen with music, controls and everyday tools: Now Playing with lyrics, queue and a live equalizer, timers, downloads, notifications, calendar events with a Join button for Zoom, Teams and Google Meet links, gestures, accessory notices, and live CPU, GPU and memory cards. Swipe sideways to move between pages. Off by default.
- **No notch needed.** On displays without a notch, it sits in the menu bar and opens below it. The closed island can be drawn as tinted glass instead of black.
- **Watch any window.** Turn any part of any window into a live activity, with an alert when it changes or finishes.
- **A companion.** Name it, watch it reach ten levels, and dress it from a shop of accessories and themed sets with chain reactions and combos. It follows your AMD hardware: the fan companion spins at your CPU fan's real speed.
- **AI agents, opt in.** Tokens, plan limits and work in progress for Claude Code, Codex, OpenCode, GitHub Copilot and Cursor, read from their local history files. Off by default.

<p align="center">
  <img src="docs/assets/readme/settings-companion.png" width="410" alt="Dynamic Island companion settings with its live preview and the style gallery">
  <img src="docs/assets/readme/settings-island-content.png" width="410" alt="Dynamic Island content settings with the section list, the Timer options and a live preview">
</p>

### Windows and the Dock

- **App switcher.** A richer ⌘Tab with live window thumbnails, minimized windows included, and more than one window per app. It steps aside while a game holds the display in full screen.
- **Window layout.** Snap the active window to halves, thirds, sixths, corners, center or another display, each with its own shortcut, or hold chosen modifiers and drag anywhere to move or resize a window.
- **Dock Preview and Dock clicks.** Hover a Dock icon to see that app's windows. Click the active app's icon to minimize its windows or cycle through them.
- **Maximize, quit on close, quit protection, Spaces order.** The green button fills the screen without a new Space; chosen apps quit with their last window; ⌘Q and ⌘W can need a second press or a hold; and Spaces keep a fixed order.

### Keyboard and mouse

- **Command Bar.** One field that finds and runs everything the app does, from a global shortcut. It also calculates and converts units as you type, shows emoji as a grid with its own shortcut, and lets you drag found files to another app.
- **Text snippets.** Type a short trigger anywhere and it becomes your text, with date, time and clipboard variables.
- **Super Key.** Turn Caps Lock into an extra modifier.
- **Mouse extras.** Smooth scrolling, separate scroll direction, Back and Forward side buttons, programmable mouse buttons, three finger middle click, focus follows mouse, acceleration off, and a click debounce for worn mice.
- **Key debounce.** Filters the double letters a worn keyboard produces.

### Clipboard, files and links

- **Clipboard history.** Text, images and files, with pinned favorites, search, your own descriptions, skipped apps, editing and optional clearing. The card layout is a row of cards along the bottom of the screen.
- **Paste as plain text**, **Finder cut and paste** and a **rename** shortcut.
- **New File in Finder.** Right-click in a folder to create a text, Word, Excel, PowerPoint or any other document you add, from a blank one or from your own template.
- **Shelf.** Park files, text and links mid drag (press Shift during a drag to open it), then drop them later.
- **Clean URL.** Strips tracking parameters from copied links, with every rule listed and switchable by site.
- **Disk image installer.** Opening a downloaded `.dmg` offers to install the app inside and tidy the download away.

### Everyday tools

- **File Transcription.** Drop audio or video files, or a folder, and get a transcript as Markdown, plain text or SRT subtitles. Speech recognition runs on your Mac with the Parakeet model, in 25 European languages. The model is downloaded only when you ask and can be removed.
- **Screenshots and recording.** Capture on a frozen picture, then annotate, crop, redact and pin. Record the screen, a window, an area, or sound only, then trim and export. Copy text or QR codes from anything on screen, recognized offline.
- **Quick panel, toggles and radial menu.** A floating palette of favorite tools, one-click system actions (dark mode, empty the Trash, eject disks, lock the screen and more), and a wheel of actions around the pointer.
- **Image and video converter.** Saved profiles, resizing, renaming, watermarks, video compression and GIFs, all locally.
- **Scratchpad.** A floating pad for short-lived text with Markdown preview and a task list. It saves as you type.
- **Cleaner and uninstaller.** Sweep app leftovers, caches, logs and forgotten screenshots by hand or on a schedule, and remove apps with all their files, including Homebrew casks. The uninstaller shows each app's size and when it was last used.
- **WhatsApp Downloads.** Finds files WhatsApp saved to your folders and organizes or removes the ones you confirm.
- **Homebrew, MacPorts and app updates.** Search, install, update and remove packages without a terminal, and find updates for the apps you have.
- **Kill Process and Port Manager.** End whole process trees, and see which apps listen on which TCP and UDP ports.
- **Camera preview, color picker, wallpaper gallery and Cleaning Mode**, which locks the keyboard and blacks out every display while you clean.

### Energy and display

- **Keep awake.** For a timer, until a chosen time, until you say stop, or automatically with an external display or power connection.
- **Displays.** Brightness and on/off for each display from the panel, hardware control on external screens when available, your own names for monitors, extra brightness on XDR displays, and dimming for virtual displays.
- **Bluetooth.** Turn Bluetooth off when the Mac sleeps. On a Hackintosh with a slow or missing Bluetooth controller, **Use Bluetooth** in Settings › General stops the app's own Bluetooth queries.

## Coming in the next release

These are in open pull requests and are **not** in the current release yet:

- Hardware Validation checks for the USB port map, the audio path and sleep and wake, reading only what macOS already uses.
- Zen 4 desktop (Ryzen 7000) power table values in the app, clocks for each CCD, and the 3D V-Cache CCD named on two-CCD X3D processors.
- AMD kexts 3.43.0: on Nuvoton NCT6799D boards, fan channels the board does not wire are no longer listed, and the CPU kext also publishes the `TCAD` and `PCPT` SMC keys.
- Interface text with consistent capitalization in English and wording in Spanish.
- AMD kexts 3.44.0: motherboard voltages from the Super I/O chip in Settings › Sensors, with a menu of 112 AMD boards that names each rail and applies the board's dividers. MSI boards with the Nuvoton NCT6687D get fan speeds (read-only) and voltages.

## Private by default

RyzenStatus has no backend, no account, no analytics and no tracking. The network is used only by things you can see or switch on: update checks, the speed test, the optional public IP lookup, lyrics and animated covers, Homebrew and MacPorts actions you start, the transcription model download, travel time for calendar events, and feedback you choose to send through GitHub. The AI agents section and calendar events only read data already on your Mac. The full list is in the [privacy notes](docs/PRIVACY.md).

## Kernel extension boot arguments

By default, any local process may read telemetry from the kext, while hardware **writes** (fan curves, EPP, presets, P-States, SMU power limits and OC, and Curve Optimizer) need `root`. You can set these in your OpenCore `boot-args`:

- **`-amdcppcactive`**: starts CPPC autonomous mode at boot, before the app runs. Without it, the app switches autonomous mode on itself when it applies an energy preference.
- **`amdcstate=1`**: forbids deep idle (CC6). Without it, deep idle is switched live from **Settings › AMD Ryzen Power › Advanced Power Controls**, and the app puts your choice back whenever the kext loads.
- **`-amdnoidle`**: leaves the idle loop to macOS (`hlt` only), for troubleshooting. Deep idle is then unavailable.
- **`-amdpnopchk`**: lets RyzenStatus write without running as `root`. **Any** local process can then issue privileged hardware writes through the kext, so use it only on a trusted single-user machine.
- **`amdpp1ratio=<percent>`**: on Zen 1 and Zen 2, sets the P1 state as a percentage of P0 (80 by default).
- **`-amdoff`**: keeps the CPU kext from starting (kext 3.42.0), a way out if a kext update stops the Mac from booting.
- **`-amdpdbg`**: verbose driver logging, for troubleshooting.
- **`-ccdoff`**, **`ccdmode=0`**: keep `AMDCCDScheduler.kext` from loading, or load it switched off.
- **`ccdrank=1`**, **`ccdrest=1000`**: switch on its two optional rules from the start (0.4.0, both off by default).
- **`-vcnhevc10`**, **`vcnfloor=N`**, **`vcnjpegpool=<MiB>`**: GPU options for 10-bit HEVC, the video clock floor on cards outside Navi 21 and Navi 23, and the JPEG decoder's buffer pool (8 to 128 MiB, default 48). See [GPU/README.md](GPU/README.md).

## Build it yourself

```sh
git clone https://github.com/DrogaBox/ryzenstatus-utils.git
cd ryzenstatus-utils
./build.sh            # compile, generate the icon, assemble the signed bundle
./build.sh --install  # the same, then install into Applications and launch
```

Xcode Command Line Tools are the only requirement. The [contributing guide](CONTRIBUTING.md) covers the layout and conventions. Official builds come only from the maintainer: the GPL covers the source, while the RyzenStatus name, icon and look are covered by [TRADEMARKS.md](TRADEMARKS.md), so forks need their own identity.

## Uninstall

To remove RyzenStatus completely, including its settings, login item and permissions:

```sh
./Tools/uninstall.sh
```

The script lives in this repository: run it from a clone, or download `Tools/uninstall.sh` on its own. The Radeon RX 6000 parts are removed with their own installer, from the **GPU RX 6000** folder of the disk image. The AMD kexts stay in your EFI until you take them out of `EFI/OC/Kexts` and `config.plist`.

## When something misbehaves

The [troubleshooting guide](docs/TROUBLESHOOTING.md) covers the common cases: the app blocked on first launch, a permission that will not stick, the AMD controls, and the GPU parts. For a bug report, attach the report from **Copy Validation Report** in Settings › AMD Ryzen › Hardware Validation if it is about the AMD pages.

## Documentation

- [Privacy](docs/PRIVACY.md), what does and does not leave your Mac
- [Permissions](docs/PERMISSIONS.md), every macOS permission in plain words
- [Troubleshooting](docs/TROUBLESHOOTING.md), the common fixes
- [Installing and updating the AMD kexts](docs/KEXTS.md), adding or replacing the pair in your EFI safely
- [Glossary](docs/GLOSSARY.md), the AMD terms used in the app (PPT, EPP, CC6, SMU and others)
- [Super I/O fan chips](docs/SUPERIO.md), which chips are read and how
- [GPU control](docs/GPU_CONTROL.md), every control, range and limit for RX 6000 cards
- [AMD Radeon RX 6000](GPU/README.md), the video, sensor and GPU control parts
- [One CCD per app](docs/CCD_SCHEDULER.md), how the CCD scheduler works and what it measured
- [Share server](docs/SHARING_SERVER.md), for developers: the self-hosted server that development builds can share captures through
- [Contributing](CONTRIBUTING.md), build, layout and conventions
- [Support](SUPPORT.md), where to get help
- [Security](SECURITY.md), how to report a vulnerability

## Community

Bug reports, feature ideas and translations are all welcome, starting from the [contributing guide](CONTRIBUTING.md).

RyzenStatus is free and open source. If it is useful to you, a star helps other people find it.

## License

[GPL 3.0 or later](LICENSE), copyright 2026 RyzenStatus. The license covers the source code; the RyzenStatus name, logo and look are covered separately in [TRADEMARKS.md](TRADEMARKS.md).

Three folders keep their own license, and every file outside them is GPL 3.0 or later:

| Folder | License |
|---|---|
| [`SMCAMDProcessor_Source/`](SMCAMDProcessor_Source) | BSD 3-Clause, see [its LICENSE](SMCAMDProcessor_Source/LICENSE) |
| [`GPU/`](GPU) | MIT, see [GPU/LICENSE](GPU/LICENSE). [GPU/NOTICE.md](GPU/NOTICE.md) lists what others wrote, including Lilu's BSD 3-Clause license, which goes with every kext built there |
| [`Resources/FinderNewFileTemplates/`](Resources/FinderNewFileTemplates) | MIT, see [its LICENSE](Resources/FinderNewFileTemplates/LICENSE-MenuWish.txt). The blank documents come from [MenuWish](https://github.com/Goonwb/MenuWish) |

<p align="center">
  <sub>Made by DrogaBox</sub><br>
  <sub>RyzenStatus is a fork of <a href="https://github.com/vorssaint/vorssaint-utils">Vorssaint</a>, also released under the GPL 3.0 or later. Thanks to its authors for the foundation this app builds on.</sub>
</p>
