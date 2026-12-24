#!/bin/zsh
# installer_state.sh - what the rows of "RyzenStatus GPU" offer for made-up check answers: a
# part that is newer than this package's is fine and offers nothing to install, whatever else
# the answer says, and an older one is offered as before. It compiles the model at the top of
# installer/main.swift (up to ConfirmAction) with the cases below into a temporary folder and
# runs it; no window opens and nothing of this Mac is read.
#
#   tests/installer_state.sh      exit 0 when every case is as expected
emulate -L zsh
setopt no_unset
ROOT=${0:A:h:h}
WORK=$(mktemp -d -t installer_state) || exit 1
trap '/bin/rm -rf "$WORK"' EXIT
sed '/^enum ConfirmAction/,$d' "$ROOT/installer/main.swift" > "$WORK/model.swift"
cat > "$WORK/main.swift" <<'SWIFT'
import Foundation
enum Engine { static let fakeDir: String? = nil }
var failed = 0
func expect(_ name: String, _ got: String, _ want: String) {
    print(got == want ? "  ok    \(name)" : "  FAIL  \(name): \(got), expected \(want)")
    if got != want { failed += 1 }
}
func efi(_ entry: String, _ kext: String) -> String {
    #"{"id":"disk1s1","name":"EFI","media":"x","mounted":\#(kext != "unknown"),"mountPoint":"","openCore":"yes","entry":"\#(entry)","kext":"\#(kext)"}"#
}
func read<T: Decodable>(_ json: String) -> T { try! JSONDecoder().decode(T.self, from: Data(json.utf8)) }
// button and state in one line: the title, whether it can be pressed, and "newer" when it stays
func line(_ title: String, _ offers: Bool, _ newer: Bool) -> String {
    title + (offers ? ", enabled" : ", disabled") + (newer ? ", newer" : "")
}
func loader(_ newer: String?, _ entry: String, _ kext: String, _ result: String, pending: Bool = false) -> String {
    let n = newer.map { #""newer":"\#($0)","# } ?? ""
    let c: LoaderCheck = read(#"{"canInstall":true,"version":"1.1.4",\#(n)"running":"loaded 1.1.5","accepted":"yes","acceptedDetail":"","result":"\#(result)","pendingReboot":\#(pending),"efis":[\#(efi(entry, kext))],"checks":[]}"#)
    return line(c.installTitle, c.offersInstall, c.keepsNewer)
}
func sensors(_ newer: String, _ entry: String, _ kext: String, running: String = "0.11.0") -> String {
    let c: SensorsCheck = read(#"{"canInstall":true,"version":"0.10.1","newer":"\#(newer)","running":"loaded \#(running), active","result":"working: x","tools":"newer","toolsOnly":false,"efis":[\#(efi(entry, kext))],"checks":[]}"#)
    return line(c.installTitle, c.offersInstall, c.keepsNewer) + (OptionalSuggestion(encoder: nil, sensors: c).sensors ? ", ticked" : "")
}
func encoder(_ service: String, _ newer: String, _ entry: String, _ kext: String, loaded: String, runs: String = "running") -> String {
    let c: EncoderCheck = read(#"{"canInstall":true,"version":"1.5.5","installed":"\#(service)","service":"\#(runs)","newer":"\#(newer)","kext":"\#(loaded)","pendingReboot":false,"efis":[\#(efi(entry, kext))],"checks":[]}"#)
    return line(c.installTitle, c.offersInstall, c.keepsNewer) + (OptionalSuggestion(encoder: c, sensors: nil).encoder ? ", ticked" : "")
}
func decoders(_ installed: String, _ pending: String) -> Bool {
    let c: DecodersCheck = read(#"{"canInstall":true,"installed":"\#(installed)","pending":"\#(pending)","overridable":false,"repairable":false,"validated":true,"macos":"","checks":[]}"#)
    return c.keepsNewer
}

print("the loader")
expect("newer on the EFI", loader("1.1.5", "ok", "newer", "working: x"), "Installed, disabled, newer")
expect("newer, the EFI not mounted", loader("1.1.5", "unknown", "unknown", "working: x"), "Installed, disabled, newer")
expect("newer, made for other plug-ins", loader("1.1.5", "ok", "newer", "VCNVTLoader 1.1.5 is newer"), "Installed, disabled, newer")
expect("newer, starts at the next boot", loader("1.1.5", "ok", "newer", "installed on x", pending: true), "Installed, disabled, newer")
expect("newer, its entry switched off", loader("1.1.5", "differs", "newer", "working: x"), "Repair, enabled")
expect("this build", loader("", "ok", "current", "working: x"), "Installed, disabled")
expect("an older one", loader("", "ok", "outdated", "working: x"), "Update, enabled")
expect("an answer from before \"newer\"", loader(nil, "ok", "outdated", "working: x"), "Update, enabled")

print("GPU sensors")
expect("newer on the EFI", sensors("0.11.0", "ok", "newer"), "Installed, disabled, newer")
expect("newer, the EFI not mounted", sensors("0.11.0", "unknown", "unknown"), "Installed, disabled, newer")
expect("newer, without its entry", sensors("0.11.0", "none", "newer"), "Repair, enabled")
expect("an older one", sensors("", "ok", "outdated", running: "0.9.0"), "Update, enabled, ticked")

print("the encoding fix")
expect("both newer, the EFI not mounted", encoder("newer", "1.5.7", "unknown", "unknown", loaded: "loaded 1.5.7, active"), "Installed, disabled, newer")
expect("both newer, on the EFI", encoder("newer", "1.5.7", "yes", "newer", loaded: "loaded 1.5.7, active"), "Installed, disabled, newer")
expect("newer, an older one runs until the reboot", encoder("newer", "1.5.7", "yes", "newer", loaded: "loaded 1.5.4, active"), "Installed, disabled, newer")
expect("a newer kext with an old entry", encoder("newer", "1.5.7", "old", "newer", loaded: "loaded 1.5.7, active"), "Repair, enabled, newer, ticked")
expect("a newer service, an older kext", encoder("newer", "", "yes", "outdated", loaded: "loaded 1.5.4, active"), "Update, enabled, newer, ticked")
expect("an older service, a newer kext", encoder("outdated", "1.5.7", "yes", "newer", loaded: "loaded 1.5.7, active"), "Update, enabled, newer, ticked")
expect("a newer service that is stopped", encoder("newer", "1.5.7", "yes", "newer", loaded: "loaded 1.5.7, active", runs: "stopped"), "Reinstall, enabled, newer")
expect("a newer service, no kext", encoder("newer", "", "no", "missing", loaded: "not loaded"), "Reinstall, enabled, newer")
expect("both of this package", encoder("current", "", "yes", "current", loaded: "loaded 1.5.5, active"), "Reinstall, enabled")
expect("both older", encoder("outdated", "", "yes", "outdated", loaded: "loaded 1.5.4, active"), "Update, enabled, ticked")

print("the decoders")
expect("newer plug-ins", "\(decoders("newer", "none"))", "true")
expect("newer ones taken off in this boot", "\(decoders("newer", "remove"))", "false")
expect("older ones", "\(decoders("outdated", "none"))", "false")

print("the plan in plain words")
let plan = PlanResult(output: """
Plan:
  check the entry of VCNJpeg.kext on the EFI: the version on this Mac (1.0.4) is newer than this package's and stays
  skip decoders: the plug-ins installed are newer than this package's and stay
  skip loader kext: the one on this Mac (1.1.5) is newer than this package's and stays
  skip encoder: already installed and running; what is newer than this package's stays
  skip sensors: this version is on the EFI already; it loads at the next boot
""", exitCode: 0, withEncoder: true, withSensors: true, withJpeg: true, withLegacy: false)
expect("steps", plan.plainSteps.joined(separator: "|"), "Check the JPEG decoder's entry in config.plist (the newer version stays)")
expect("kept", plan.plainKept.joined(separator: "|"),
       "GPU video decoders: newer than this package, kept|Decoder loader: newer than this package, kept|Encoding fix: newer than this package, kept|GPU sensors: installed, loads at the next restart")
exit(failed == 0 ? 0 : 1)
SWIFT
xcrun swiftc -target x86_64-apple-macos14.0 "$WORK/model.swift" "$WORK/main.swift" -o "$WORK/state" || exit 1
"$WORK/state"
