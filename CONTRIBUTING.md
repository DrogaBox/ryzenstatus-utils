# Contributing to RyzenStatus

Thanks for the interest. This project aims to stay small, native and readable.

## License for contributions

Unless it is stated otherwise, contributions to this repository are accepted
under GPL-3.0-or-later.

## Getting started

```sh
git clone https://github.com/DrogaBox/ryzenstatus-utils.git
cd ryzenstatus-utils
./build.sh                         # build and assemble the bundle
./build/RyzenStatus --selftest       # quick health check (SELFTEST OK)
./build.sh --install               # install into /Applications and launch
```

You need macOS 14 or newer and the Xcode Command Line Tools; an AMD Ryzen CPU with the kexts loaded to try the AMD pages. The
build is a plain `swiftc` invocation, see `build.sh`, with no Xcode project and
no external dependencies, reproducible by design. `Package.swift` is there so
SwiftPM aware editors can index the code.

Hitting a build or permission snag while developing? See the
[troubleshooting guide](docs/TROUBLESHOOTING.md).

### Stable signing (optional)

By default `build.sh` signs ad hoc, and that code hash changes on every build,
so macOS asks again for Accessibility and Screen Recording after each rebuild.
Run this once

```sh
./Tools/setup-signing.sh
```

to create a free, self signed identity called `RyzenStatus Utils Signing` in a
dedicated keychain. `build.sh` then signs local builds with it and gives them a
constant designated requirement, so granted permissions stick across rebuilds.
It is a local convenience only and never shows up outside the keychain.

Official releases are built automatically by GitHub Actions CI without a paid Developer ID. Users must bypass Gatekeeper to open the app on the first launch.

## Project layout

| Folder | Role |
|---|---|
| `Sources/RyzenStatus/App` | App lifecycle and the menu bar status item |
| `Sources/RyzenStatus/Core` | Localization, permissions, UserDefaults keys |
| `Sources/RyzenStatus/Services` | All behavior, like energy, monitor, scroll and switcher |
| `Sources/RyzenStatus/UI` | SwiftUI views only, no business logic |
| `Sources/RyzenStatus/Support` | `--selftest` and `--sensors` diagnostics |
| `Tools` | Icon generator and DMG packaging |

A few conventions to keep in mind.

- **UI observes services, and services never import SwiftUI.** Keep that boundary.
- Singletons are exposed as `Type.shared` and publish state with Combine through
  `ObservableObject`, with no Observation macros, since the project builds with
  the Command Line Tools.
- Comments explain *why*, not *what*. Keep them rare and useful.
- No new dependencies without talking it over first in an issue.

## Strings and translations

Every user facing string is a field of a strings struct: the shared ones in
the `Strings` struct of `Core/Localization.swift`, and each feature's own in a
`Core/*Strings.swift` file. Adding a field forces **every** supported language
to provide it, and the compiler is the completeness check, so a translation can
never silently fall out of sync.

RyzenStatus ships fifteen languages today, namely English (US), Português (Brasil),
Türkçe, Русский, Español, Deutsch, Français, Italiano, 日本語, 한국어,
简体中文, 繁體中文（香港）, 繁體中文（台灣）, Slovenčina and Українська. The non
base translations of `Strings` live in `Core/Localizations/`. To add a language,
add a case to `AppLanguage`, a `static let` extension of `Strings` with every
field translated, and the new case in each feature's strings file.

## Sensors on new chips

Temperature mapping for AMD processors is read via `AMDRyzenCPUPowerManagement.kext` and `SMCAMDProcessor.kext`. CPU keys look like `TC0C` to `TCFC`. If a new AMD Zen architecture requires different telemetry logic, run this

```sh
./build/RyzenStatus --sensors
```

and open a PR with the dump and the adjusted prefixes.

## Reporting bugs and requesting features

You do not need to write code to help. Use the issue forms on the
[new issue](https://github.com/DrogaBox/ryzenstatus-utils/issues/new/choose) page.

- **Bug report.** Include your RyzenStatus version from Settings under About and
  your macOS version, plus clear steps to reproduce. The
  [troubleshooting guide](docs/TROUBLESHOOTING.md) explains what makes a report
  useful.
- **Feature request.** Describe the problem you are trying to solve rather than
  only a specific solution.

For general help and every support channel, see [support](SUPPORT.md).

## Pull requests

1. One topic per PR, with a clear description of the behavior before and after.
2. `./build.sh` must finish without warnings and `--selftest` must pass.
3. New user facing text must land in **every** supported language, since the
   build will not compile until it does.
4. Match the style of the file you are editing.

## Releases (maintainers)

```sh
git tag v2.1.0 && git push origin v2.1.0
```

The `release` workflow builds the app, packages the DMG and attaches it to a
GitHub release automatically.
