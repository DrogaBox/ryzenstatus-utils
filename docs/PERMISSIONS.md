# Permissions

RyzenStatus asks for a macOS permission only when a feature actually needs it, and every one of them is optional. Skip a permission and the feature that leans on it simply stays off or runs in a lighter mode, while the rest of the app carries on as normal. The first run walks you through each grant, and **Settings › Features › Permissions** lists every permission with the features that use it, any time later. It also tells you when a permission you granted is no longer needed by anything.

You can review or change every grant in System Settings, under Privacy and Security, and reset them whenever you like. The [troubleshooting guide](TROUBLESHOOTING.md) shows how.

| Permission | Optional | Powers |
|---|---|---|
| Accessibility | Yes | Scroll direction, Window Layout, the app and window switcher, Dock Preview, Dock click to minimize, middle click, paste as plain text, Finder cut and paste, quit on close, radial menu key actions |
| Input Monitoring | Yes | The switcher's ⌘Tab, snippets and Finder cut and paste, only if it was switched off |
| Screen Recording | Yes | Window titles and thumbnails in the switcher and Dock Preview, screenshots, copy text from screen, screen recordings |
| System Audio Recording | Yes | Per app volume, pan, effects, level meters and output routing in the mixer |
| Microphone | Yes | Screen recordings with microphone audio |
| Camera | Yes | The camera preview mirror |
| Notifications | Yes | Keep awake, battery, Monitor and update alerts |
| Calendars | Yes | Upcoming events in the Dynamic Island |
| Location | Yes | "Time to leave" before a calendar event with a place |
| Bluetooth | Yes | Accessory notices in the Dynamic Island and Bluetooth sleep |
| Files and folders | Yes | The WhatsApp Downloads organizer, the cleaner's forgotten screenshots sweep and New File in Finder, in Downloads, Documents, Desktop and other volumes |
| Full Disk Access | Yes | A deeper uninstaller scan and Repair permissions |
| Administrator (one time) | Yes | Password free closed lid toggling |
| Administrator (until restart) | Yes | Allow GPU Changes: the power limit, fan curve and clock on the GPU control page |
| Automation | Yes | Now Playing from Music and Spotify, Finder cut and paste, moving leftovers to the Trash, emptying the Trash, restarting, shutting down or logging out from the command bar and Homebrew Terminal handoff |

## Accessibility

**Why it comes up.** macOS keeps control of keyboard and pointer input, along with the ability to read other apps' windows, behind the Accessibility permission.

**What uses it.**

- **Scroll direction inverter**, which flips the mouse wheel.
- **Window Layout**, which moves or resizes windows when you use a layout action, shortcut or optional trackpad or mouse gesture.
- **App and window switcher**, which captures the switcher hotkey and reads the window list.
- **Dock Preview**, which reads Dock items and brings windows forward for a temporary peek.
- **Dock click to minimize**, which spots clicks on the Dock icon of the active app and minimizes or restores its windows.
- **Middle click**, which turns a three finger press on the trackpad into a middle click.
- **Paste as plain text**, which presses ⌘V for you after stripping the formatting.
- **Finder cut and paste**, which steps in on ⌘X and ⌘V while Finder is in front.
- **Quit on close**, which spots when an app's last window goes away.
- **Radial menu**, for wheel actions that press a key combo or a media key
  for you and for the optional side button trigger; opening apps, files and
  links with the keyboard shortcut alone needs nothing.

**If you say no.** These features stay off. RyzenStatus sees the moment you grant the permission and brings them to life with no relaunch.

**Optional.** Yes. macOS shows its prompt the first time a feature needs it, and you can also grant it later in System Settings, under Privacy and Security, Accessibility.

## Input Monitoring

**Why it comes up.** macOS keeps a list of the apps that may receive the keys you press. Accessibility is enough while RyzenStatus is not decided on in that list, so the app never asks for this one. If RyzenStatus appears there switched off, macOS stops handing it the keyboard.

**What uses it.** The features that watch the keyboard: the app and window switcher, for ⌘Tab, text snippets, and Finder cut and paste.

**If you say no.** ⌘Tab goes on opening the macOS switcher, and the switcher's page in Settings says why, with a button that opens the list. Snippets do not expand, and ⌘X and ⌘V in Finder do what macOS does.

**Optional.** Yes. The keys are compared in memory with your shortcuts and snippet triggers. They are never saved or sent anywhere.

## Screen Recording

**Why it comes up.** On macOS, reading other windows' titles and grabbing their thumbnails counts as screen recording, as does capturing video of the screen.

**What uses it.** The window switcher and Dock Preview, for live thumbnails and window titles; screenshots and copy text from screen, to capture the area you select; and the Screen Recorder.

**If you say no.** The switcher still works and falls back to app icons instead of live thumbnails and titles. Dock Preview, screenshots, copy text from screen, and screen recordings stay unavailable. The previews stay in memory, and the text recognition runs offline on a temporary capture that is deleted right after. Only the screenshots and recordings you take are saved, in the folder you choose, and nothing on your screen is sent anywhere.

**Optional.** Yes.

## System Audio Recording

**Why it comes up.** macOS gates app audio taps behind the System Audio Recording permission.

**What uses it.** The Volume Mixer, when you lower, boost, pan or route an app to a specific output device, run an app through Audio Unit effects, or show its level meter.

**If you say no.** Apps keep using normal system audio. The mixer cannot apply per app volume or output routing until the permission is granted.

**Optional.** Yes. Audio is processed in memory for the mixer and is never recorded to disk or sent anywhere.

## Microphone

**Why it comes up.** macOS asks for permission before any app can access the microphone.

**What uses it.** The Screen Recorder, when you choose to record microphone audio along with your screen.

**If you say no.** Screen recordings will be captured as video-only without microphone audio. You can enable it anytime from System Settings under Privacy and Security, Microphone.

**Optional.** Yes. Microphone audio is saved directly into the local recording file and is never uploaded or sent anywhere.

## Camera

**Why it comes up.** macOS asks before any app can show the camera image.

**What uses it.** Camera preview, the floating mirror you can open before joining a call. The camera runs only while the preview window is on screen and stops the moment it closes.

**If you say no.** The preview window explains the state and offers the System Settings shortcut. Everything else in the app carries on as normal.

**Optional.** Yes. The image goes straight to the preview window. Nothing is recorded and nothing leaves your Mac.

## Notifications

**Why it comes up.** So the app can post the odd alert when something you set up actually happens.

**What uses it.**

- **Keep awake**, with a note when a keep awake timer finishes.
- **Battery**, with the battery protection alerts.
- **Monitor**, with optional alerts for the conditions you turn on.
- **Updates**, with a one time note when a new version shows up, and only while automatic update checks are on.

**If you say no.** RyzenStatus runs without a peep, and the same information is still right there in the panel and in Settings.

**Optional.** Yes.

## Calendars

**Why it comes up.** macOS asks before any app can read your calendar events.

**What uses it.** The calendar section of the Dynamic Island, which shows your upcoming events from the calendars you pick.

**If you say no.** The island simply shows no events. Everything else carries on as normal.

**Optional.** Yes. Events are read on your Mac and never leave it.

## Location

**Why it comes up.** macOS asks before any app can read where the Mac is.

**What uses it.** The Dynamic Island's **Time to leave** option. Before a timed calendar event that has a place (not an online meeting), it asks Apple Maps for the travel time from where you are, by car, on foot or by public transport, and tells you when to set off. It asks only for events starting within the next three hours.

**If you say no.** The island shows no travel time. Everything else carries on as normal.

**Optional.** Yes, and the option is off until you turn it on. Your location is not stored. The travel time request goes to Apple, as with any app that uses Apple Maps directions; the [privacy notes](PRIVACY.md) list it.

## Files and folders

**Why it comes up.** macOS asks before an app reads the Downloads, Documents or Desktop folders, or removable and network volumes.

**What uses it.** The **WhatsApp Downloads** organizer, which reviews, moves or trashes only the WhatsApp files you confirm, into a folder you choose; the cleaner, which looks for forgotten screenshots in the folder where you save them; and **New File in Finder**, which writes the document you pick in the folder you are looking at.

**If you say no.** Those folders are not scanned and New File says it could not create the document there. The rest of the cleaner keeps working.

**Optional.** Yes. Nothing leaves your Mac.

## Bluetooth

**Why it comes up.** macOS asks before an app can talk to the Bluetooth controller.

**What uses it.** Accessory notices in the Dynamic Island, such as headphones connecting, and Bluetooth sleep, which turns Bluetooth off while the Mac sleeps. On a Hackintosh whose Bluetooth controller answers slowly, turn off **Use Bluetooth** in Settings › General and the app stops its own Bluetooth queries.

**If you say no.** Those notices and Bluetooth sleep stay off.

**Optional.** Yes. Nothing leaves your Mac.

## Full Disk Access

**Why it comes up.** The uninstaller hunts down the files an app leaves behind, like caches, preferences and logs. Some of those spots are protected by macOS and only open up with Full Disk Access.

**What uses it.** The uninstaller, for a deeper scan.

**If you say no.** The uninstaller still works and scans the places it can reach. It just might not surface files tucked away in protected folders.

**Optional.** Yes. There is no pop up for Full Disk Access. You add RyzenStatus in System Settings, under Privacy and Security, Full Disk Access, and RyzenStatus opens that pane for you when the feature calls for it.

## Administrator, one time and optional

**Why it comes up.** Keeping the Mac awake with the lid shut relies on `pmset disablesleep`, which needs administrator rights. So it does not have to ask for your password every time you flip closed lid mode, RyzenStatus can install a tightly scoped `sudoers` rule that allows only that single command.

**What uses it.** Closed lid keep awake.

**If you say no.** Closed lid mode still works. macOS just asks for your administrator password each time you turn it on or off.

**Optional.** Yes, and it is a one time choice. The rule is limited to `pmset disablesleep` and nothing else, and it goes away on its own when you uninstall RyzenStatus or reset things from Settings under Advanced.

## Administrator, until restart and optional

**Why it comes up.** With the GPU sensors kext on an AMD Radeon RX 6000 card, the GPU control page can change the power limit, the fan curve with zero RPM, minimum and maximum clocks, voltage (undervolt), overclock, and profiles. Those changes reach the card's driver, so they are opened only when you click Allow GPU Changes and type your administrator password. With Allow changes after restart too, asking for your password once lets remembered settings come back after a restart as well. NVIDIA cards and NullMoth are not supported or tested.

**What uses it.** The GPU control page in Settings and its row in the menu bar panel.

**If you say no.** The page still shows the card's readings and settings, but changes nothing.

**Optional.** Yes. Changes stay open until the Mac restarts or you close them again, unless Allow changes after restart too is enabled. RyzenStatus never asks for the password on its own.

## Administrator, only for that moment

A few actions ask for your password when you start them, use it for that one command and keep nothing:

- **Kill Process**, when the process belongs to the system or to another user.
- **Updates**, when RyzenStatus sits in a folder your account cannot write to, or a first try could not replace it.
- **One CCD per app**, on Ryzen processors with two or more CCDs and the scheduler kext loaded. The change lasts until the Mac restarts.

**If you say no.** That action does not happen and nothing else changes.

## Automation

**Why it comes up.** A few features ask another app, Music, Spotify, Kaset, Finder, System Events or Terminal, to answer or do something for you, and macOS guards that with an Automation prompt the first time it happens.

**What uses it.**

- **Now Playing**, which asks Music, Spotify or Kaset for the current song, its position and artwork. Since macOS 15.4 this is the only way an app can read them.
- **Finder cut and paste**, which reads the current Finder selection and the destination folder, then moves the files.
- **Uninstaller**, which moves leftover files to the Trash.
- **Empty the Trash** in Quick Toggles, which asks Finder to empty it. The other quick toggles, dark mode included, need no permission.
- **Command bar**, which asks System Events to restart, shut down or log out, after you confirm.
- **Homebrew manager**, which can open Terminal with the exact Homebrew install or setup command when the app should not collect a password itself.

**If you say no.** Now Playing shows nothing for that player, and those Finder or Terminal handoff steps will not go through. You can switch Automation back on in System Settings, under Privacy and Security, Automation.

**Optional.** Yes.

## Resetting permissions

To clear what you have granted and start over, follow the reset steps in the [troubleshooting guide](TROUBLESHOOTING.md#resetting-permissions), or use Settings under Advanced, which clears every permission, the login item and the closed lid rule while leaving the app in place.
