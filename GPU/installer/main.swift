import SwiftUI
import AppKit
import IOKit

// MARK: - Model

struct CheckItem: Identifiable, Decodable {
    let id: String
    let label: String
    let status: String   // ok | warn | fail
    let detail: String
}

struct DecodersCheck: Decodable {
    let canInstall: Bool
    let installed: String    // none | current | newer | outdated (what the running system has)
    /// From the install record of this boot: these plug-ins are in the next boot's snapshot
    /// ("install"), or ours are gone from it ("remove"), and the running system keeps what
    /// it started with until the reboot. none | install | remove.
    let pending: String?
    let overridable: Bool
    let repairable: Bool
    let validated: Bool
    let macos: String
    let checks: [CheckItem]
}

struct EFIInfo: Decodable, Identifiable {
    let id: String
    let name: String
    let media: String
    let mounted: Bool
    let mountPoint: String
    let openCore: String
    let entry: String
    let kext: String
}

struct LoaderCheck: Decodable {
    let canInstall: Bool
    let version: String
    /// The version of a kext on this Mac that is newer than this package's, or empty.
    let newer: String?
    let running: String
    let accepted: String
    let acceptedDetail: String
    let result: String
    /// The right kext is on the EFI and the next boot starts it: nothing to install.
    let pendingReboot: Bool?
    let efis: [EFIInfo]
    let checks: [CheckItem]
}

struct EncoderCheck: Decodable {
    let canInstall: Bool
    let version: String
    let installed: String    // none | current | newer | outdated
    let service: String
    /// The version of a kext on this Mac that is newer than this package's, or empty.
    let newer: String?
    let kext: String
    /// The package's kext waits on an EFI (a mounted one, or from the install record of this
    /// boot one that is not mounted now) and another one, or none, runs.
    let pendingReboot: Bool?
    let efis: [EFIInfo]
    let checks: [CheckItem]
}

struct SensorsCheck: Decodable {
    let canInstall: Bool
    let version: String
    /// The version of a kext on this Mac that is newer than this package's, or empty.
    let newer: String?
    let running: String
    let result: String
    /// gpucontrol and gpusensors in /usr/local/bin: current | missing | outdated | blocked.
    let tools: String?
    /// The kext needs nothing, only those commands: the row offers just them.
    let toolsOnly: Bool?
    /// At least one of them in /usr/local/bin is ours (signed with our identifier), so
    /// Remove can take it even when the kext is gone.
    let toolsInstalled: Bool?
    /// This version is on the EFI and the next boot loads it (an older one, or none, runs
    /// now): nothing to install.
    let pendingReboot: Bool?
    /// What the record of this boot session says waits for the restart: "install",
    /// "remove" (the kext was taken off the EFI here and still runs until the reboot) or
    /// "none". Absent from a check that predates it.
    let pending: String?
    let efis: [EFIInfo]
    let checks: [CheckItem]
}

// What the rows offer. A part of this Mac that is newer than this package's stays: its row says
// so and offers nothing to install, because an install would only have an older one to put in.
// (The scripts keep it too; going back is an option of theirs for the Terminal.)
// GPU/tests/installer_state.sh checks these.

extension Array where Element == EFIInfo {
    /// A newer kext on a mounted EFI whose config.plist does not start it as it should: an
    /// install repairs that entry and leaves the kext.
    func newerNeedsEntry(fine: String, repairable: [String]? = nil) -> Bool {
        contains { $0.kext == "newer" && $0.entry != fine && (repairable?.contains($0.entry) ?? true) }
    }
}

extension DecodersCheck {
    var keepsNewer: Bool { installed == "newer" && pending != "remove" }
}

extension LoaderCheck {
    var needsEntry: Bool { efis.newerNeedsEntry(fine: "ok") }
    var keepsNewer: Bool { newer?.isEmpty == false && !needsEntry }
    /// The EFI copy is this build's and it runs, it starts at the next boot, or it is newer:
    /// nothing to update.
    var upToDate: Bool {
        (efis.contains { $0.kext == "current" } && result.hasPrefix("working:")) || pendingReboot == true || keepsNewer
    }
    var onEfi: Bool { efis.contains { $0.kext != "none" && $0.kext != "unknown" } }
    var installTitle: String { upToDate ? "Installed" : (needsEntry ? "Repair" : (onEfi ? "Update" : "Install")) }
    var offersInstall: Bool { canInstall && !upToDate }
}

extension SensorsCheck {
    var needsEntry: Bool { efis.newerNeedsEntry(fine: "ok") }
    var keepsNewer: Bool { newer?.isEmpty == false && !needsEntry }
    /// As the loader's.
    var upToDate: Bool {
        (efis.contains { $0.kext == "current" } && result.hasPrefix("working:")) || pendingReboot == true || keepsNewer
    }
    var onEfi: Bool { efis.contains { $0.kext != "none" && $0.kext != "unknown" } }
    var installTitle: String {
        if toolsOnly == true { return tools == "outdated" ? "Update tools" : "Install tools" }
        return upToDate ? "Installed" : (needsEntry ? "Repair" : (onEfi ? "Update" : "Install"))
    }
    var offersInstall: Bool { toolsOnly == true || (canInstall && !upToDate) }
}

extension EncoderCheck {
    /// An entry with other settings is not repaired: the install refuses it and says why.
    var needsEntry: Bool { efis.newerNeedsEntry(fine: "yes", repairable: ["old", "no"]) }
    var keepsNewer: Bool { installed == "newer" || newer?.isEmpty == false }
    private var hasKext: Bool {
        kext.hasPrefix("loaded") || pendingReboot == true
            || efis.contains { ["current", "newer", "outdated"].contains($0.kext) }
    }
    /// The newer service runs and the kext needs nothing.
    private var settled: Bool {
        installed == "newer" && service == "running" && hasKext && !needsEntry
            && !OptionalSuggestion(encoder: self, sensors: nil).encoder
    }
    var installTitle: String {
        if needsEntry && installed != "outdated" { return "Repair" }
        switch installed {
        case "outdated": return "Update"
        case "current":  return "Reinstall"
        case "newer":    return settled ? "Installed" : (OptionalSuggestion(encoder: self, sensors: nil).encoder ? "Update" : "Reinstall")
        default:         return "Install"
        }
    }
    var offersInstall: Bool { canInstall && !settled }
}

enum ComponentID: String, CaseIterable, Identifiable {
    case decoders, loader, encoder, sensors
    var id: String { rawValue }
}

struct PlanResult: Identifiable {
    let id = UUID()
    let output: String
    let exitCode: Int32
    let withEncoder: Bool
    let withSensors: Bool
    let withJpeg: Bool
    let withLegacy: Bool
    // install.sh plan ends with this line when every part asked for is in place.
    var nothingToDo: Bool {
        exitCode == 0 && output.split(separator: "\n").contains { $0.hasPrefix("Nothing to install") }
    }
    var canInstall: Bool { exitCode == 0 && !nothingToDo }
    /// The plan's only step copies gpucontrol and gpusensors: nothing to reboot for.
    var onlyTools: Bool {
        var steps: [Substring] = []
        var inPlan = false
        for line in output.split(separator: "\n") {
            if line == "Plan:" { inPlan = true; continue }
            if inPlan, line.hasPrefix("  "), !line.hasPrefix("  skip ") { steps.append(line) }
        }
        return steps.count == 1 && steps[0].hasPrefix("  copy gpucontrol and gpusensors")
    }

    /// The decoders this install puts in, in plain words.
    var decoderList: String {
        var names = ["AV1", "VP9"]
        if withLegacy { names += ["MPEG-2", "VC-1", "MPEG-4"] }
        if withJpeg { names.append("JPEG") }
        return names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// The plan's steps in plain words, one per part, in the order install.sh runs them.
    var plainSteps: [String] {
        var out: [String] = []
        var inPlan = false
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            if line == "Plan:" { inPlan = true; continue }
            guard inPlan, line.hasPrefix("  "), !line.hasPrefix("  skip ") else { continue }
            let step = line.trimmingCharacters(in: .whitespaces)
            if step.hasPrefix("put VCNVTLoader.kext") { out.append("Install the decoder loader") }
            else if step.hasPrefix("install the decoder plug-ins") { out.append("Install the GPU video decoders (\(decoderList))") }
            else if step.hasPrefix("install the encoding fix") { out.append("Install the encoding fix") }
            else if step.hasPrefix("put GPUSensors.kext") { out.append("Install GPU sensors") }
            else if step.hasPrefix("put VCNJpeg.kext") { out.append("Install the JPEG decoder") }
            else if step.hasPrefix("check the entry of VCNJpeg.kext") { out.append("Check the JPEG decoder's entry in config.plist (the newer version stays)") }
            else if step.hasPrefix("copy gpucontrol and gpusensors") { out.append("Update the GPU sensors' Terminal commands") }
            else if !step.hasPrefix("EFI partition") { out.append(step) }
        }
        return out
    }

    /// The parts the plan keeps as they are, because they are installed and current.
    var plainKept: [String] {
        let names = ["decoders": "GPU video decoders", "loader kext": "Decoder loader", "encoder": "Encoding fix",
                     "sensors": "GPU sensors", "jpeg": "JPEG decoder",
                     "gpucontrol and gpusensors": "GPU sensors' Terminal commands"]
        var out: [String] = []
        for raw in output.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("skip "), let colon = line.firstIndex(of: ":") else { continue }
            let part = String(line[line.index(line.startIndex, offsetBy: 5)..<colon])
            let why = line[colon...]
            guard let name = names[part] else { continue }
            if why.contains("next boot") { out.append("\(name): installed, loads at the next restart") }
            else if why.contains("newer than this package") { out.append("\(name): newer than this package, kept") }
            else if why.contains("already") { out.append("\(name): already up to date") }
            else if why.contains("left as they are") { out.append("\(name): kept, the decoder loader on this Mac is newer") }
        }
        return out
    }

    /// What stops the install, by part, in plain words (the full reasons are in Details).
    var plainBlocks: [String] {
        let names = ["decoders": "The GPU video decoders", "loader": "The decoder loader", "encoder": "The encoding fix",
                     "sensors": "GPU sensors", "jpeg": "The JPEG decoder", "EFI partition": "The startup disk (EFI)"]
        var out: [String] = []
        var inBlocks = false
        for raw in output.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("Nothing was installed.") { inBlocks = true; continue }
            if line == "Also:" { break }
            guard inBlocks, line.hasPrefix("  "), !line.hasPrefix("    "), let colon = line.firstIndex(of: ":") else { continue }
            let part = line.trimmingCharacters(in: .whitespaces).prefix { $0 != ":" }
            if let name = names[String(part)] {
                out.append(part == "EFI partition" ? "\(name): it is not clear which one to use"
                                                   : "\(name) can't be installed on this Mac")
            } else {
                out.append(String(line[..<colon]).trimmingCharacters(in: .whitespaces))
            }
        }
        return out
    }
}

/// The two optional groups of decoders the guided install can keep: the JPEG decoder (its
/// plug-in, or its kext running) and the MPEG-2, VC-1 and MPEG-4 plug-ins. A box starts
/// ticked when its part is on this Mac, so an update keeps what is there.
struct OptionalDecoders: Equatable {
    let jpeg: Bool
    let legacy: Bool

    static let pluginFolder = "/System/Library/Video/Plug-Ins/"
    static let legacyBundles = ["MPEG2VCNDecoder.bundle", "VC1VCNDecoder.bundle", "MPEG4VCNDecoder.bundle"]

    static func look() -> OptionalDecoders {
        if let fake = Engine.fakeDir {
            let s = (try? String(contentsOfFile: fake + "/installed", encoding: .utf8)) ?? ""
            return OptionalDecoders(jpeg: s.contains("jpeg"), legacy: s.contains("legacy"))
        }
        let fm = FileManager.default
        let legacy = legacyBundles.contains { fm.fileExists(atPath: pluginFolder + $0) }
        let jpeg = fm.fileExists(atPath: pluginFolder + "JPEGVCNDecoder.bundle") || jpegKextRuns()
        return OptionalDecoders(jpeg: jpeg, legacy: legacy)
    }

    /// The JPEG kext publishes its state on IOResources while it runs.
    static func jpegKextRuns() -> Bool {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IOService:/IOResources")
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        return IORegistryEntryCreateCFProperty(entry, "VCNJpeg" as CFString, kCFAllocatorDefault, 0) != nil
    }
}

/// Which optional parts the guided install offers ticked: the ones already installed in an
/// older version than this app carries, and the GPU sensors when their kext is current but
/// gpucontrol and gpusensors are missing from /usr/local/bin or older (toolsOnly). A part that
/// is not installed stays unticked (it is optional), and one that is up to date has nothing
/// to install.
struct OptionalSuggestion: Equatable {
    let encoder: Bool
    let sensors: Bool

    init(encoder: EncoderCheck?, sensors: SensorsCheck?) {
        if let enc = encoder {
            let kextOlder = Self.loadedVersion(enc.kext).map { Self.isOlder($0, than: enc.version) } ?? false
            // A mounted EFI holds another build of the kext, or an old entry for it: the
            // next boot loads that one (encoder.sh check offers the update, install.sh does it).
            let efiOlder = enc.efis.contains { $0.kext == "outdated" || $0.entry == "old" }
            // The package's kext, or a newer one, is on a mounted EFI with its entry: an older one runs only
            // until the next boot, so it is no reason to update.
            let efiCurrent = enc.efis.contains { ["current", "newer"].contains($0.kext) && $0.entry == "yes" } || enc.pendingReboot == true
            self.encoder = enc.installed == "outdated" || (kextOlder && !efiCurrent) || efiOlder
        } else {
            self.encoder = false
        }
        if let sns = sensors, sns.toolsOnly == true {
            self.sensors = true
        } else if let sns = sensors, sns.pendingReboot == true {
            // this version is on the EFI already; the older one runs until the next boot
            self.sensors = false
        } else if let sns = sensors, let running = Self.loadedVersion(sns.running) {
            self.sensors = Self.isOlder(running, than: sns.version)
        } else {
            self.sensors = false
        }
    }

    /// "1.2.3" out of "loaded 1.2.3, active: ..." (the "running"/"kext" fields of the checks).
    static func loadedVersion(_ line: String) -> String? {
        guard line.hasPrefix("loaded ") else { return nil }
        let rest = line.dropFirst("loaded ".count)
        let version = rest.prefix { $0.isNumber || $0 == "." }
        return version.isEmpty ? nil : String(version)
    }

    /// Dotted version numbers compared number by number ("0.7.2" < "0.8.0" < "0.10.0").
    static func isOlder(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").compactMap { Int($0) }
        let y = b.split(separator: ".").compactMap { Int($0) }
        guard !x.isEmpty, !y.isEmpty else { return false }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r }
        }
        return false
    }
}

enum ConfirmAction: Identifiable {
    case installDecoders(force: Bool)
    case repairDecoders
    case removeDecoders
    case installLoader
    case removeLoader
    case installEncoder
    case removeEncoder
    case installSensors
    case installSensorsTools
    case removeSensors
    case removeSensorsTools
    case removeAll
    case reboot

    var id: String {
        switch self {
        case .installDecoders(let force): return "installDecoders-\(force)"
        case .repairDecoders: return "repairDecoders"
        case .removeDecoders: return "removeDecoders"
        case .installLoader:  return "installLoader"
        case .removeLoader:   return "removeLoader"
        case .installEncoder: return "installEncoder"
        case .removeEncoder:  return "removeEncoder"
        case .installSensors: return "installSensors"
        case .installSensorsTools: return "installSensorsTools"
        case .removeSensors:  return "removeSensors"
        case .removeSensorsTools: return "removeSensorsTools"
        case .removeAll:      return "removeAll"
        case .reboot:         return "reboot"
        }
    }
}

enum Phase: Equatable {
    case idle
    case checking
    /// A step is running. privileged: the step asks for the administrator password, which is
    /// worth saying before it happens; building the plan runs as the user and asks for nothing.
    case running(String, privileged: Bool)
    case done(String)
    case failed(String)
    /// The administrator password prompt (or a restart) was cancelled: nothing changed,
    /// and nothing failed.
    case cancelled(String)
}

/// What a run with administrator privileges came to.
enum PrivilegedResult {
    case finished(ok: Bool, output: String)
    case cancelled
}

// MARK: - Engine bridge

final class Engine: ObservableObject {
    @Published var rootURL: URL? = nil
    @Published var decoders: DecodersCheck? = nil
    @Published var loader: LoaderCheck? = nil
    @Published var encoder: EncoderCheck? = nil
    @Published var sensors: SensorsCheck? = nil
    @Published var overallLine: String = ""
    @Published var leftovers: [String] = []
    @Published var phase: Phase = .idle
    @Published var lastOutput: String = ""
    @Published var lastActionTitle: String = ""
    @Published var needReboot = false
    @Published var planSheet: PlanResult? = nil
    /// True when the parts came inside this app (Contents/Resources/GPU), as in the DMG.
    /// Choosing a folder is then not offered: that is only for development builds.
    @Published var rootInBundle = false
    /// Set after every check that read all parts; the guided install takes it once.
    @Published var suggestion: OptionalSuggestion? = nil
    /// The optional decoders the person keeps (the JPEG and the MPEG-2, VC-1 and MPEG-4
    /// boxes). Checks, the guided install and the decoder and loader buttons all follow
    /// them, so a part that is kept is never called left over and an install keeps it.
    var withJpeg = false
    var withLegacy = false
    var optionalEnv: [String: String] {
        var env: [String: String] = [:]
        if withJpeg { env["VCNVT_JPEG_DECODER"] = "1" }
        if withLegacy { env["VCNVT_LEGACY_DECODERS"] = "1" }
        return env
    }
    /// For pictures and tests of the window only: a folder that stands in for this Mac,
    /// with check.sh's summary (summary.txt), the parts' JSON answers (<part>.json), and
    /// what install.sh plan reads with GPU_INSTALL_PLAN_FAKE (<part>.txt, amfi, efi).
    /// Nothing is ever run as root in this mode.
    static let fakeDir: String? = ProcessInfo.processInfo.environment["RYZENSTATUS_GPU_FAKE_DIR"]

    private static let rootDefaultsKey = "GPUToolsRoot"
    /// The folder the DMG build puts the parts in, inside Contents/Resources.
    static let bundledFolderName = "GPU"

    init() {
        if let bundled = Self.bundledRoot() {
            rootURL = bundled
            rootInBundle = true
        } else {
            rootURL = Self.findRootNearBundle()
        }
        let kept = OptionalDecoders.look()
        withJpeg = kept.jpeg
        withLegacy = kept.legacy
    }

    /// The parts inside this app: Contents/Resources/GPU, with install/ in it. Found from
    /// the bundle itself, so it works from the mounted DMG, from Applications, or from a
    /// translocated copy.
    static func bundledRoot() -> URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let dir = resources.appendingPathComponent(bundledFolderName, isDirectory: true)
        return isValidRoot(dir) ? dir : nil
    }

    static func isValidRoot(_ dir: URL) -> Bool {
        let fm = FileManager.default
        let dec = dir.appendingPathComponent("install/decoders.sh").path
        let chk = dir.appendingPathComponent("install/check.sh").path
        return fm.isExecutableFile(atPath: dec) && fm.fileExists(atPath: chk)
    }

    static func findRootNearBundle() -> URL? {
        var dir = Bundle.main.bundleURL.deletingLastPathComponent()
        for _ in 0..<6 {
            if isValidRoot(dir) { return dir }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        if isValidRoot(cwd) { return cwd }
        if let saved = UserDefaults.standard.string(forKey: rootDefaultsKey) {
            let url = URL(fileURLWithPath: saved)
            if isValidRoot(url) { return url }
        }
        return nil
    }

    func chooseRootFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose the GPU tools folder"
        panel.message = "Select the folder that contains install/ (for example, the GPU folder of the repository)."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            if Self.isValidRoot(url) {
                UserDefaults.standard.set(url.path, forKey: Self.rootDefaultsKey)
                rootURL = url
                recheck()
            } else {
                phase = .failed("That folder does not contain install/decoders.sh and install/check.sh.")
            }
        }
    }

    func recheck(preserveOutput: Bool = false) {
        guard let root = rootURL else {
            phase = .failed("Select the GPU tools folder to check this Mac.")
            return
        }
        // After an action the footer keeps what the action came to: the check runs to
        // refresh the rows, and leaving the phase at `.checking` kept the window (and
        // its buttons) in the middle of a check that had already finished.
        let phaseBefore = phase
        phase = .checking
        if !preserveOutput {
            lastOutput = ""
            lastActionTitle = ""
        }
        DispatchQueue.global().async {
            // One look at this Mac: check.sh runs each part's check once, prints the summary
            // and writes each part's JSON answer, from that same look, into a folder of ours.
            let fm = FileManager.default
            let dir = fm.temporaryDirectory
                .appendingPathComponent("gpu-check-\(UUID().uuidString)", isDirectory: true)
            var sumOut = ""
            var answers: [String: Data] = [:]
            if let fake = Self.fakeDir {
                sumOut = (try? String(contentsOfFile: fake + "/summary.txt", encoding: .utf8)) ?? ""
                for part in Self.checkParts {
                    answers[part] = try? Data(contentsOf: URL(fileURLWithPath: fake + "/\(part).json"))
                }
            } else if (try? fm.createDirectory(at: dir, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])) != nil {
                sumOut = self.runUser(root: root, script: "install/check.sh", args: ["--json-dir", dir.path],
                                      env: self.optionalEnv)
                for part in Self.checkParts {
                    answers[part] = try? Data(contentsOf: dir.appendingPathComponent("\(part).json"))
                }
                try? fm.removeItem(at: dir)
            }

            let decoder = JSONDecoder()
            let dec = answers["decoders"].flatMap { try? decoder.decode(DecodersCheck.self, from: $0) }
            let ldr = answers["loader"].flatMap { try? decoder.decode(LoaderCheck.self, from: $0) }
            let enc = answers["encoder"].flatMap { try? decoder.decode(EncoderCheck.self, from: $0) }
            let sns = answers["sensors"].flatMap { try? decoder.decode(SensorsCheck.self, from: $0) }
            let (overall, left) = Self.parseCheckSummary(sumOut)

            DispatchQueue.main.async {
                self.decoders = dec
                self.loader = ldr
                self.encoder = enc
                self.sensors = sns
                self.overallLine = overall
                self.leftovers = left
                if dec == nil || ldr == nil || enc == nil || sns == nil {
                    self.phase = .failed(self.rootInBundle
                        ? "Could not read one or more check results."
                        : "Could not read one or more check results from install/.")
                } else {
                    self.suggestion = OptionalSuggestion(encoder: enc, sensors: sns)
                    self.phase = preserveOutput ? phaseBefore : .idle
                }
            }
        }
    }

    /// The parts whose JSON answers check.sh --json-dir writes, as <part>.json.
    static let checkParts = ["decoders", "loader", "encoder", "sensors"]

    private static func parseCheckSummary(_ output: String) -> (String, [String]) {
        var overall = ""
        var leftovers: [String] = []
        var inLeftovers = false
        for raw in output.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("Overall:") {
                inLeftovers = false
                overall = line
            } else if line == "Leftovers:" {
                inLeftovers = true
            } else if inLeftovers && line.hasPrefix("  - ") {
                leftovers.append(String(line.dropFirst(4)))
            } else if inLeftovers && line.trimmingCharacters(in: .whitespaces).isEmpty {
                inLeftovers = false
            }
        }
        return (overall, leftovers)
    }

    func planInstall(withEncoder: Bool, withSensors: Bool, withJpeg: Bool, withLegacy: Bool) {
        guard let root = rootURL else {
            phase = .failed("GPU tools folder is not selected.")
            return
        }
        phase = .running("Building install plan", privileged: false)
        var args = ["plan"]
        if withEncoder { args.append("--with-encoder") }
        if withSensors { args.append("--with-sensors") }
        if withJpeg { args.append("--with-jpeg") }
        if withLegacy { args.append("--with-legacy-decoders") }
        var env: [String: String] = [:]
        if let fake = Self.fakeDir { env["GPU_INSTALL_PLAN_FAKE"] = fake }

        DispatchQueue.global().async {
            let (code, output) = self.runUserStatus(root: root, script: "install/install.sh", args: args, env: env)
            DispatchQueue.main.async {
                self.phase = .idle
                let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
                self.planSheet = PlanResult(
                    output: trimmed.isEmpty ? "No output from install/install.sh plan (exit \(code))." : trimmed,
                    exitCode: code,
                    withEncoder: withEncoder,
                    withSensors: withSensors,
                    withJpeg: withJpeg,
                    withLegacy: withLegacy
                )
            }
        }
    }

    func runAction(title: String, script: String, args: [String], setsReboot: Bool, doneMessage: String) {
        guard let root = rootURL else {
            phase = .failed("GPU tools folder is not selected.")
            return
        }
        if Self.fakeDir != nil {
            phase = .failed("This window shows a made-up Mac (RYZENSTATUS_GPU_FAKE_DIR): nothing is installed.")
            return
        }
        phase = .running(title, privileged: true)
        lastActionTitle = title
        lastOutput = ""
        let inner = Self.stagedCommand(root: root, script: script, args: args)
        // The decoders and the loader take the kept optional decoders from these.
        let exports = optionalEnv.keys.sorted().map { "export \($0)=1; " }.joined()

        DispatchQueue.global().async {
            let result = self.runPrivileged(exports + inner)
            DispatchQueue.main.async {
                switch result {
                case .cancelled:
                    // The password prompt was cancelled: the script never ran.
                    self.lastOutput = ""
                    self.lastActionTitle = ""
                    self.phase = .cancelled("\(title): cancelled. Nothing was changed.")
                case .finished(let ok, let output):
                    self.lastOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
                    if ok {
                        if setsReboot { self.needReboot = true }
                        self.phase = .done(doneMessage)
                    } else {
                        self.phase = .failed("\(title) failed.")
                    }
                    self.recheck(preserveOutput: true)
                }
            }
        }
    }

    /// Restarts through System Events. When that does not happen the window says why,
    /// instead of nothing: no permission to control System Events (Automation), or another
    /// app or the person cancelled it.
    func reboot() {
        var e: NSDictionary?
        guard let s = NSAppleScript(source: "tell application \"System Events\" to restart") else {
            phase = .failed("Could not restart this Mac. Restart it from the Apple menu.")
            return
        }
        s.executeAndReturnError(&e)
        guard let e else { return }
        let number = (e[NSAppleScript.errorNumber] as? NSNumber)?.intValue
        let message = (e[NSAppleScript.errorMessage] as? String) ?? "no reason given"
        switch number {
        case -128:
            phase = .cancelled("The restart was cancelled. Restart from the Apple menu when you are ready.")
        case -1743:
            phase = .failed("RyzenStatus GPU is not allowed to control System Events, so it could not restart this Mac. Restart it from the Apple menu, or allow it in System Settings > Privacy & Security > Automation.")
        default:
            phase = .failed("Could not restart this Mac (\(message)). Restart it from the Apple menu.")
        }
    }

    private func runUser(root: URL, script: String, args: [String], env: [String: String] = [:]) -> String {
        runUserStatus(root: root, script: script, args: args, env: env).1
    }

    private func runUserStatus(root: URL, script: String, args: [String],
                               env extra: [String: String] = [:]) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let scriptPath = root.appendingPathComponent(script).path
        p.arguments = [scriptPath] + args
        var env = ProcessInfo.processInfo.environment
        for key in ["VCNVT_JPEG_DECODER", "VCNVT_LEGACY_DECODERS", "GPU_INSTALL_PLAN_FAKE"] { env.removeValue(forKey: key) }
        env.merge(extra) { $1 }
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (1, error.localizedDescription) }
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: d, encoding: .utf8) ?? "")
    }

    static func shq(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Copies the parts into a root-only folder, checks every copied file against the
    /// package's SHA256SUMS, and runs the copy. The app bundle belongs to the user, so
    /// root must not run a script from it.
    ///
    /// The SHA256SUMS file itself is pinned by the build: Tools/make-dmg.sh
    /// passes GPU_PAYLOAD_SUMS_SHA256 to build.sh, which writes InstallerPin.swift.
    /// A development build has no pin and says so instead of checking one.
    static func stagedCommand(root: URL, script: String, args: [String]) -> String {
        let argStr = args.map { Self.shq($0) }.joined(separator: " ")
        let pin = InstallerPin.payloadSumsSHA256
        let pinCheck: String
        if pin.isEmpty {
            pinCheck = "echo 'the parts have no pinned SHA256SUMS (development build); the list is not pinned'"
        } else {
            pinCheck = "actual=$(/usr/bin/shasum -a 256 SHA256SUMS | /usr/bin/awk '{print $1}') || exit 1; "
                + "[ \"$actual\" = \(Self.shq(pin)) ] || { echo 'SHA256SUMS is not the pinned list'; exit 1; }"
        }
        let lines = [
            "stage=$(/usr/bin/mktemp -d /private/tmp/ryzenstatus-gpu.XXXXXX) || exit 1",
            "trap '/bin/rm -rf \"$stage\"' EXIT HUP INT TERM",
            "/usr/bin/ditto --norsrc --noextattr \(Self.shq(root.path)) \"$stage/GPU\" || exit 1",
            "/usr/sbin/chown -R root:wheel \"$stage/GPU\" || exit 1",
            "/bin/chmod -R go-w \"$stage/GPU\" || exit 1",
            "/bin/chmod -R -N \"$stage/GPU\" 2>/dev/null || exit 1",
            "cd \"$stage/GPU\" || exit 1",
            "[ -f SHA256SUMS ] && [ ! -L SHA256SUMS ] || { echo 'the parts have no SHA256SUMS'; exit 1; }",
            pinCheck,
            "/usr/bin/shasum -a 256 -c -s SHA256SUMS || exit 1",
            "listed=$(/usr/bin/awk '{ sub(/^[0-9a-f]+  /, \"\"); print }' SHA256SUMS | LC_ALL=C /usr/bin/sort) || exit 1",
            "present=$(/usr/bin/find . -type f ! -path ./SHA256SUMS -print | LC_ALL=C /usr/bin/sort) || exit 1",
            "[ \"$listed\" = \"$present\" ] || { echo 'SHA256SUMS does not list exactly the files of the parts'; exit 1; }",
            "[ -z $(/usr/bin/find . -type l -print -quit) ] || { echo 'the parts hold a link'; exit 1; }",
            "export GPU_APP_ROOT=\(Self.shq(root.path))",
            "/bin/zsh -f \"$stage/GPU/\(script)\"\(argStr.isEmpty ? "" : " " + argStr) 2>&1",
        ]
        return "/bin/zsh -f -c \(Self.shq(lines.joined(separator: "; ")))"
    }

    static func asq(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func runPrivileged(_ inner: String) -> PrivilegedResult {
        let wrapped = "\(inner); rc=$?; printf '\\n__DROGABOX_EXIT=%d\\n' \"$rc\"; exit 0"
        let src = "do shell script \"\(Self.asq(wrapped))\" with administrator privileges"
        let s = NSAppleScript(source: src)
        var err: NSDictionary?
        let r = s?.executeAndReturnError(&err)
        if let err = err {
            // -128 is "User canceled": the password prompt was dismissed and nothing ran.
            if (err[NSAppleScript.errorNumber] as? NSNumber)?.intValue == -128 {
                return .cancelled
            }
            let m = (err[NSAppleScript.errorMessage] as? String)
                ?? "Authorization failed."
            return .finished(ok: false, output: m)
        }
        let raw = (r?.stringValue ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.isEmpty == true {
            lines.removeLast()
        }
        var exitCode: Int? = nil
        if let last = lines.last, last.hasPrefix("__DROGABOX_EXIT=") {
            exitCode = Int(last.dropFirst("__DROGABOX_EXIT=".count))
            lines.removeLast()
            if lines.last?.isEmpty == true {
                lines.removeLast()
            }
        }
        let cleaned = lines.joined(separator: "\n")
        return .finished(ok: exitCode == 0, output: cleaned)
    }
}

// MARK: - UI helpers

struct StatusDot: View {
    let status: String
    var body: some View {
        let (name, color): (String, Color) = {
            switch status {
            case "ok":   return ("checkmark.circle.fill", .green)
            case "warn": return ("exclamationmark.triangle.fill", .orange)
            case "update": return ("arrow.down.circle.fill", .blue)
            default:     return ("xmark.octagon.fill", .red)
            }
        }()
        Image(systemName: name)
            .foregroundStyle(color)
            .font(.system(size: 15, weight: .semibold))
            // The row it belongs to says the status in words (statusWord).
            .accessibilityHidden(true)
    }

    /// The status as VoiceOver reads it, in place of the symbol.
    static func statusWord(_ status: String) -> String {
        switch status {
        case "ok":   return "OK"
        case "warn": return "Warning"
        case "update": return "Update ready"
        default:     return "Problem"
        }
    }
}

struct CheckRow: View {
    let c: CheckItem
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            StatusDot(status: c.status).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.label).font(.system(size: 12, weight: .semibold))
                Text(c.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(c.label): \(StatusDot.statusWord(c.status))")
        .accessibilityValue(c.detail)
    }
}

struct ComponentSection<Content: View>: View {
    let title: String
    let subtitle: String
    let badgeStatus: String
    @Binding var isExpanded: Bool
    let installTitle: String
    let installTint: Color
    let installDisabled: Bool
    let removeDisabled: Bool
    let onInstall: () -> Void
    let onRemove: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    StatusDot(status: badgeStatus)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 13, weight: .semibold))
                        Text(subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                // One element for VoiceOver: the part, its status in words, and whether
                // its checks are shown; activating it shows or hides them, like a click.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(title), \(StatusDot.statusWord(badgeStatus)). \(subtitle)")
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isExpanded.toggle()
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Button("Remove", role: .destructive, action: onRemove)
                        .controlSize(.small)
                        .disabled(removeDisabled)
                    Button(action: onInstall) {
                        Text(installTitle).frame(minWidth: 56)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(installTint)
                    .controlSize(.small)
                    .disabled(installDisabled)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            }

            if isExpanded {
                Divider().padding(.leading, 14)
                VStack(spacing: 0) {
                    content()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
        }
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

// MARK: - ContentView

struct ContentView: View {
    @StateObject var engine = Engine()
    @State private var confirm: ConfirmAction? = nil
    @State private var expanded: Set<ComponentID> = []
    @State private var withEncoder = false
    @State private var withSensors = false
    /// The optional decoders: ticked when they are on this Mac (Engine.withJpeg/withLegacy).
    @State private var withJpeg = false
    @State private var withLegacy = false
    /// The first complete check ticks the optional parts that are installed in an older
    /// version (OptionalSuggestion); after that the boxes are the user's.
    @State private var suggestionTaken = false

    var busy: Bool {
        switch engine.phase {
        case .checking, .running: return true
        default: return false
        }
    }

    private func binding(for id: ComponentID) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { open in
                if open { expanded.insert(id) } else { expanded.remove(id) }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if engine.rootURL == nil {
                missingRootView
            } else {
                mainScrollView
            }
            Divider()
            footer
            credit
        }
        // A minimum, not a fixed size: the window can grow when the text does.
        .frame(minWidth: 600, idealWidth: 600, minHeight: 740, idealHeight: 740)
        .onAppear {
            withJpeg = engine.withJpeg
            withLegacy = engine.withLegacy
            if engine.rootURL != nil {
                engine.recheck()
            }
        }
        .onReceive(engine.$suggestion) { suggestion in
            guard let suggestion, !suggestionTaken else { return }
            suggestionTaken = true
            withEncoder = suggestion.encoder
            withSensors = suggestion.sensors
        }
        .alert(item: $confirm) { action in alert(for: action) }
        .sheet(item: $engine.planSheet) { plan in
            PlanSheetView(plan: plan, bundled: engine.rootInBundle) {
                engine.planSheet = nil
            } onInstall: {
                engine.planSheet = nil
                var flags: [String] = []
                if plan.withEncoder { flags.append("--with-encoder") }
                if plan.withSensors { flags.append("--with-sensors") }
                if plan.withJpeg { flags.append("--with-jpeg") }
                if plan.withLegacy { flags.append("--with-legacy-decoders") }
                engine.runAction(
                    title: "Install what this Mac needs",
                    script: "install/install.sh",
                    args: flags,
                    setsReboot: !plan.onlyTools,
                    doneMessage: plan.onlyTools ? "Installed. No restart needed." : "Installed. Restart your Mac once to finish."
                )
            }
        }
    }

    var missingRootView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "folder.badge.questionmark")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text("GPU tools folder not found")
                .font(.system(size: 15, weight: .semibold))
            Text("Choose the GPU tools folder (the one that contains install/) so the app can run checks and installers.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            Button("Choose Folder…") {
                engine.chooseRootFolder()
            }
            .buttonStyle(.borderedProminent)
            Spacer()
        }
        .padding(24)
    }

    var mainScrollView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if engine.decoders != nil && engine.loader != nil && !engine.needReboot {
                    overallBanner
                }
                if !engine.leftovers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        banner(icon: "info.circle", color: .secondary,
                               text: "Some files from earlier versions are still on this Mac.")
                        DisclosureGroup("Details") {
                            Text(engine.leftovers.map { "• " + $0 }.joined(separator: "\n"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .font(.system(size: 11))
                        .padding(.horizontal, 10)
                    }
                }

                if engine.decoders == nil {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking this Mac…").foregroundStyle(.secondary)
                    }
                    // Read as one: "Checking this Mac…", not a wordless "busy".
                    .accessibilityElement(children: .combine)
                    .padding(.vertical, 12)
                } else {
                    quickInstallCard
                    decodersSection
                    loaderSection
                    encoderSection
                    sensorsSection
                }

                phaseBanner
                if !engine.lastOutput.isEmpty {
                    outputBox
                }
            }
            .padding(16)
        }
    }

    // MARK: - Sections

    var quickInstallCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Guided install").font(.system(size: 13, weight: .semibold))
                    Text("Checks what this Mac needs and installs it in the right order.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    engine.planInstall(withEncoder: withEncoder, withSensors: withSensors,
                                       withJpeg: withJpeg, withLegacy: withLegacy)
                } label: {
                    Text("Install what this Mac needs").bold()
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
            }
            HStack(spacing: 16) {
                Toggle("Encoding fix", isOn: $withEncoder)
                    .toggleStyle(.checkbox)
                    .help("Full-speed HEVC/H.264 in the GPU's video engine")
                Toggle("GPU sensors", isOn: $withSensors)
                    .toggleStyle(.checkbox)
                    .help("Temperatures, clocks and fan speed in RyzenStatus")
                Toggle("JPEG", isOn: $withJpeg)
                    .toggleStyle(.checkbox)
                    .help("JPEG and Motion JPEG video decoded by the GPU (macOS 26.7.3)")
                Toggle("MPEG-2, VC-1 and MPEG-4", isOn: $withLegacy)
                    .toggleStyle(.checkbox)
                    .help("Older video formats decoded by the GPU, in place of Apple's decoders")
            }
            .onChange(of: withJpeg) { _, on in
                guard engine.withJpeg != on else { return }
                engine.withJpeg = on
                engine.recheck()
            }
            .onChange(of: withLegacy) { _, on in
                guard engine.withLegacy != on else { return }
                engine.withLegacy = on
                engine.recheck()
            }
            .font(.system(size: 12))
            .disabled(busy)
        }
        .padding(14)
        .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    @ViewBuilder var decodersSection: some View {
        if let dec = engine.decoders {
            let pendingInstall = dec.pending == "install"
            let pendingRemove = dec.pending == "remove"
            // What the next boot has: plug-ins removed in this boot count as none.
            let installed = pendingRemove ? "none" : dec.installed
            // Waits only for the loader that the guided install puts in.
            let waitsForLoader = !dec.canInstall && decoderBlockers.isEmpty
            let status: String = {
                if pendingInstall { return "ok" }
                if dec.repairable { return "warn" }
                if installed == "current" || dec.keepsNewer { return "ok" }
                if dec.canInstall || waitsForLoader { return "update" }
                return dec.overridable ? "warn" : "fail"
            }()
            let subtitle: String = {
                if pendingInstall { return "Installed — starts after the next restart" }
                if pendingRemove { return "Removed — finished after the next restart" }
                if dec.repairable { return "Apple's own video decoders need a repair" }
                switch installed {
                case "current":  return "Installed and up to date"
                case "newer":    return "Installed — newer than this package"
                case "outdated":
                    return waitsForLoader ? "Update ready — click Install what this Mac needs" : "Update ready"
                default:
                    if dec.canInstall { return "Ready to install (needs a restart)" }
                    if waitsForLoader { return "Ready to install — click Install what this Mac needs" }
                    if dec.overridable { return "Not checked on this macOS version" }
                    return "Can't be installed on this Mac — open for details"
                }
            }()
            let installTitle: String = {
                if pendingInstall { return "Installed" }
                if dec.repairable { return "Repair" }
                if dec.keepsNewer { return "Installed" }
                if dec.overridable && !dec.canInstall { return "Install anyway" }
                switch installed {
                case "current":  return "Installed"
                case "outdated": return "Update"
                default:         return "Install"
                }
            }()
            let installTint: Color = !pendingInstall && !(dec.keepsNewer && !dec.repairable) && (dec.repairable || (dec.overridable && !dec.canInstall)) ? .orange : .accentColor
            let installDisabled = busy || pendingInstall
                || (!dec.repairable && (installed == "current" || dec.keepsNewer || (!dec.canInstall && !dec.overridable)))

            ComponentSection(
                title: "GPU video decoders",
                subtitle: subtitle,
                badgeStatus: status,
                isExpanded: binding(for: .decoders),
                installTitle: installTitle,
                installTint: installTint,
                installDisabled: installDisabled,
                removeDisabled: busy || (!pendingInstall && installed == "none"),
                onInstall: {
                    if dec.repairable {
                        confirm = .repairDecoders
                    } else {
                        confirm = .installDecoders(force: dec.overridable && !dec.canInstall)
                    }
                },
                onRemove: { confirm = .removeDecoders }
            ) {
                // A check the guided install's loader takes care of is part of the update.
                checkRows(dec.checks.map { loaderFixes($0)
                    ? CheckItem(id: $0.id, label: $0.label, status: "update", detail: $0.detail) : $0 })
            }
        }
    }

    @ViewBuilder var loaderSection: some View {
        if let ldr = engine.loader {
            let needed = ldr.checks.first(where: { $0.id == "loader-need" })?.detail.hasPrefix("yes:") ?? true
            let onEfi = ldr.onEfi
            let loaded = ldr.running.hasPrefix("loaded")
            let upToDate = ldr.upToDate
            let status: String = {
                if !needed { return "ok" }
                if upToDate { return "ok" }
                return ldr.canInstall ? "update" : "fail"
            }()
            let subtitle: String = {
                if !needed { return "Not needed on this Mac" }
                if ldr.pendingReboot == true { return "Installed — starts after the next restart" }
                if ldr.keepsNewer { return "Installed — newer than this package" }
                if upToDate { return "Installed and up to date" }
                if ldr.needsEntry { return "Its entry in config.plist needs a repair" }
                if onEfi || loaded { return "Update ready" }
                return ldr.canInstall ? "Needed on this Mac — ready to install" : "Can't be installed on this Mac — open for details"
            }()

            ComponentSection(
                title: "Decoder loader",
                subtitle: subtitle,
                badgeStatus: status,
                isExpanded: binding(for: .loader),
                installTitle: ldr.installTitle,
                installTint: .accentColor,
                installDisabled: busy || !ldr.offersInstall,
                removeDisabled: busy || (!onEfi && !loaded && ldr.pendingReboot != true),
                onInstall: { confirm = .installLoader },
                onRemove: { confirm = .removeLoader }
            ) {
                checkRows(ldr.checks)
            }
        }
    }

    @ViewBuilder var encoderSection: some View {
        if let enc = engine.encoder {
            let onEfi = enc.efis.contains(where: { $0.kext != "none" && $0.kext != "unknown" })
            let installedAny = enc.installed != "none" || enc.service == "running" || enc.kext.hasPrefix("loaded") || onEfi || enc.pendingReboot == true
            let status: String = {
                if (enc.installed == "current" || enc.installed == "newer") && enc.service == "running" { return "ok" }
                if enc.canInstall { return enc.checks.contains(where: { $0.status == "warn" }) ? "warn" : "ok" }
                return "fail"
            }()
            let subtitle: String = {
                if enc.installed == "none" && !installedAny { return "Optional — not installed" }
                if enc.needsEntry && enc.installed != "outdated" { return "Optional — its entry in config.plist needs a repair" }
                if engine.suggestion?.encoder == true || enc.installed == "outdated" { return "Optional — update ready" }
                if enc.pendingReboot == true { return "Optional — installed, starts after the next restart" }
                if enc.keepsNewer && enc.installed != "none" && enc.service == "running" { return "Optional — installed, newer than this package" }
                if enc.installed == "current" && enc.service == "running" { return "Optional — installed and up to date" }
                return "Optional — installed; open for details"
            }()

            ComponentSection(
                title: "Encoding fix",
                subtitle: subtitle,
                badgeStatus: status,
                isExpanded: binding(for: .encoder),
                installTitle: enc.installTitle,
                installTint: .accentColor,
                installDisabled: busy || !enc.offersInstall,
                removeDisabled: busy || !installedAny,
                onInstall: { confirm = .installEncoder },
                onRemove: { confirm = .removeEncoder }
            ) {
                checkRows(enc.checks)
            }
        }
    }

    @ViewBuilder var sensorsSection: some View {
        if let sns = engine.sensors {
            let onEfi = sns.onEfi
            let loaded = sns.running.hasPrefix("loaded")
            // Taken off the EFI in this boot session: the kext that still runs is not
            // installed any more, and the restart finishes the removal.
            let removed = sns.pending == "remove"
            // The kext needs nothing; gpucontrol and gpusensors in /usr/local/bin do.
            let toolsOnly = sns.toolsOnly == true
            // No kext to take off, but our gpucontrol or gpusensors is still there: Remove
            // takes just those.
            let kextThere = (onEfi || loaded || sns.pendingReboot == true) && !removed
            let toolsInstalled = sns.toolsInstalled == true
            let status: String = {
                if sns.result.hasPrefix("working:") || sns.result.hasPrefix("installed") { return "ok" }
                return sns.canInstall ? "warn" : "fail"
            }()

            ComponentSection(
                title: "GPU sensors",
                subtitle: {
                    if removed { return "Removed — goes away after the next restart" }
                    if !kextThere && !toolsInstalled { return "Optional — not installed" }
                    if sns.pendingReboot == true { return "Optional — installed, starts after the next restart" }
                    if sns.needsEntry { return "Optional — its entry in config.plist needs a repair" }
                    if sns.keepsNewer { return "Optional — installed, newer than this package" }
                    if toolsOnly || engine.suggestion?.sensors == true { return "Optional — update ready" }
                    if sns.upToDate { return "Optional — installed and up to date" }
                    return "Optional — installed; open for details"
                }(),
                badgeStatus: status,
                isExpanded: binding(for: .sensors),
                installTitle: sns.installTitle,
                installTint: .accentColor,
                installDisabled: busy || !sns.offersInstall,
                removeDisabled: busy || (!kextThere && !toolsInstalled),
                onInstall: { confirm = toolsOnly ? .installSensorsTools : .installSensors },
                onRemove: { confirm = kextThere ? .removeSensors : .removeSensorsTools }
            ) {
                checkRows(sns.checks)
            }
        }
    }

    @ViewBuilder
    private func checkRows(_ checks: [CheckItem]) -> some View {
        ForEach(checks) { c in
            CheckRow(c: c)
            if c.id != checks.last?.id {
                Divider().padding(.leading, 30)
            }
        }
    }

    // MARK: - Header, Banners, Output, Footer

    /// The workspace's icon has every size; NSApp.applicationIconImage only one of 128 pixels.
    private var appIcon: NSImage {
        let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        icon.size = NSSize(width: 70, height: 70)
        return icon
    }

    var header: some View {
        HStack(spacing: 14) {
            // The app's own icon. Its shape is 824 of the 1024 points of the picture.
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 70, height: 70)
                .frame(width: 56, height: 56)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("RyzenStatus GPU").font(.system(size: 18, weight: .bold))
                Text("AMD RX 6000 decoders, encoding fix & GPU sensors")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text(engine.decoders?.macos ?? "detecting macOS…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            // A folder is chosen only in a development build; the app from the DMG carries
            // its parts inside.
            if engine.rootURL != nil && !engine.rootInBundle {
                Button("Change Folder…") {
                    engine.chooseRootFolder()
                }
                .controlSize(.small)
                .disabled(busy)
            }
        }
        .padding(18)
    }

    /// A decoder check that fails only because the loader on the EFI lists other plug-ins
    /// (or none): the guided install puts the right loader in, so it is part of an update,
    /// not a problem.
    private func loaderFixes(_ c: CheckItem) -> Bool {
        c.status == "fail" && c.id == "loading" && (engine.loader?.canInstall ?? false)
            // a newer loader stays: it puts nothing right, unless it starts at the next boot
            && (engine.loader?.keepsNewer != true || engine.loader?.pendingReboot == true)
    }

    /// The decoders' failed checks that the person has to deal with. None when newer plug-ins
    /// stay: the checks are about the ones in this package.
    private var decoderBlockers: [CheckItem] {
        engine.decoders?.keepsNewer == true ? [] : (engine.decoders?.checks ?? []).filter { $0.status == "fail" && !loaderFixes($0) }
    }

    private var loaderUpToDate: Bool {
        guard let ldr = engine.loader else { return true }
        let needed = ldr.checks.first(where: { $0.id == "loader-need" })?.detail.hasPrefix("yes:") ?? true
        return !needed || ldr.upToDate
    }

    /// One line for the whole Mac, in plain words, with the next step.
    @ViewBuilder var overallBanner: some View {
        if let dec = engine.decoders {
            let blockers = decoderBlockers
            let installedSomething = dec.installed != "none"
                || (engine.loader.map { $0.running.hasPrefix("loaded") || $0.efis.contains { $0.kext != "none" && $0.kext != "unknown" } } ?? false)
            let optionalUpdate = engine.suggestion.map { $0.encoder || $0.sensors } ?? false
            let restartPending = dec.pending == "install" || engine.loader?.pendingReboot == true
            let decodersDone = dec.installed == "current" || dec.keepsNewer || dec.pending == "install"
            if !blockers.isEmpty {
                let lines = blockers.map { c -> String in
                    if c.id == "jpeg" { return "• The JPEG decoder doesn't work with this macOS version. Untick JPEG to go on." }
                    if c.id == "legacy" { return "• The MPEG-2, VC-1 and MPEG-4 decoders don't work with this macOS version. Untick them to go on." }
                    return "• " + c.label
                }
                banner(icon: "xmark.octagon.fill", color: .red,
                       text: "The GPU video decoders can't be installed on this Mac yet:\n" + lines.joined(separator: "\n")
                           + "\nOpen GPU video decoders below for details.")
            } else if decodersDone && loaderUpToDate && !optionalUpdate {
                if restartPending {
                    banner(icon: "arrow.clockwise.circle.fill", color: .blue, text: "Installed. Restart your Mac once to finish.")
                } else {
                    banner(icon: "checkmark.seal.fill", color: .green, text: "Everything is installed and up to date.")
                }
            } else if installedSomething {
                banner(icon: "arrow.down.circle.fill", color: .blue,
                       text: "An update is ready. Click Install what this Mac needs, then restart your Mac once.")
            } else {
                banner(icon: "arrow.down.circle.fill", color: .blue,
                       text: "Ready to install. Click Install what this Mac needs, then restart your Mac once.")
            }
        }
    }

    @ViewBuilder var phaseBanner: some View {
        switch engine.phase {
        case .running(let title, let privileged):
            // Only the steps that run as root ask for a password: the plan is built as the
            // user, and saying otherwise made the first moment of the window wrong.
            banner(icon: "gearshape.fill", color: .blue,
                   text: privileged ? "\(title)… enter your administrator password when asked."
                                   : "\(title)…")
        case .done(let msg):
            banner(icon: "checkmark.seal.fill", color: .green, text: msg)
        case .failed(let msg):
            banner(icon: "exclamationmark.triangle.fill", color: .red, text: msg)
        case .cancelled(let msg):
            banner(icon: "info.circle", color: .secondary, text: msg)
        default:
            EmptyView()
        }
    }

    func banner(icon: String, color: Color, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    var outputBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(engine.lastActionTitle.isEmpty ? "Script output" : "\(engine.lastActionTitle) output")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear log") {
                    engine.lastOutput = ""
                    engine.lastActionTitle = ""
                }
                .buttonStyle(.link)
                .font(.system(size: 11))
            }
            ScrollView {
                Text(engine.lastOutput)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(maxHeight: 160)
            .background(Color(NSColor.textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
        }
        .padding(.top, 4)
    }

    var footer: some View {
        HStack(spacing: 12) {
            Button {
                engine.recheck()
            } label: {
                Label("Re-check", systemImage: "arrow.clockwise")
            }
            .disabled(busy || engine.rootURL == nil)

            Button("Remove all", role: .destructive) {
                confirm = .removeAll
            }
            .disabled(busy || engine.rootURL == nil)

            Spacer()

            if engine.needReboot {
                Button { confirm = .reboot } label: {
                    Text("Restart Now").bold()
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
        .padding(14)
    }

    var credit: some View {
        HStack(spacing: 4) {
            Text("Made by").foregroundStyle(.secondary)
            Link("DrogaBox", destination: URL(string: "https://github.com/DrogaBox")!)
            Text("&").foregroundStyle(.secondary)
            Link("Izzy", destination: URL(string: "https://github.com/wh0ami7")!)
        }
        .font(.system(size: 11))
        .padding(.bottom, 10)
    }

    // MARK: - Alerts

    func alert(for action: ConfirmAction) -> Alert {
        switch action {
        case .installDecoders(let force):
            if force {
                return Alert(
                    title: Text("This macOS build is NOT validated"),
                    message: Text("The GPU driver of this macOS version has not been checked. Installing can freeze the screen or hang the GPU while playing video."),
                    primaryButton: .default(Text("I understand, install")) {
                        engine.runAction(
                            title: "Install decoder plug-ins (--force)",
                            script: "install/decoders.sh",
                            args: ["install", "--force"],
                            setsReboot: true,
                            doneMessage: "Decoder plug-ins installed. Reboot to load them."
                        )
                    },
                    secondaryButton: .cancel()
                )
            } else {
                return Alert(
                    title: Text("Install the decoder plug-ins?"),
                    message: Text("This copies the AV1 and VP9 plug-ins into the system volume and creates a new boot snapshot. You must reboot afterwards."),
                    primaryButton: .default(Text("Install")) {
                        engine.runAction(
                            title: "Install decoder plug-ins",
                            script: "install/decoders.sh",
                            args: ["install"],
                            setsReboot: true,
                            doneMessage: "Decoder plug-ins installed. Reboot to load them."
                        )
                    },
                    secondaryButton: .cancel()
                )
            }
        case .repairDecoders:
            return Alert(
                title: Text("Repair system video plug-ins?"),
                message: Text("Missing Apple plug-ins are copied back from Apple's original system snapshot, and the decoders are installed if this build is validated. You must reboot afterwards."),
                primaryButton: .default(Text("Repair")) {
                    engine.runAction(
                        title: "Repair decoder plug-ins",
                        script: "install/decoders.sh",
                        args: ["repair"],
                        setsReboot: true,
                        doneMessage: "Repaired. Reboot to finish."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeDecoders:
            return Alert(
                title: Text("Remove the decoder plug-ins?"),
                message: Text("Removes both decoder plug-ins from the system volume and creates a new boot snapshot. Reboot to apply."),
                primaryButton: .destructive(Text("Remove")) {
                    engine.runAction(
                        title: "Remove decoder plug-ins",
                        script: "install/decoders.sh",
                        args: ["uninstall"],
                        setsReboot: true,
                        doneMessage: "Decoder plug-ins removed. Reboot to apply."
                    )
                },
                secondaryButton: .cancel()
            )
        case .installLoader:
            return Alert(
                title: Text("Install VCNVTLoader.kext?"),
                message: Text("Copies VCNVTLoader.kext to your OpenCore EFI and adds its entry to config.plist (with a backup). Reboot to load it."),
                primaryButton: .default(Text("Install")) {
                    engine.runAction(
                        title: "Install loader kext",
                        script: "install/loader.sh",
                        args: ["install"],
                        setsReboot: true,
                        doneMessage: "Loader kext installed on EFI. Reboot to load it."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeLoader:
            return Alert(
                title: Text("Remove VCNVTLoader.kext?"),
                message: Text("Removes VCNVTLoader.kext and its config.plist entry from your OpenCore EFI. Reboot to apply."),
                primaryButton: .destructive(Text("Remove")) {
                    engine.runAction(
                        title: "Remove loader kext",
                        script: "install/loader.sh",
                        args: ["uninstall"],
                        setsReboot: true,
                        doneMessage: "Loader kext removed from EFI. Reboot to apply."
                    )
                },
                secondaryButton: .cancel()
            )
        case .installEncoder:
            return Alert(
                title: Text("Install the encoding fix?"),
                message: Text("Installs the LaunchDaemon service (works immediately) and VCNEncodeFloor.kext on your OpenCore EFI (requires reboot)."),
                primaryButton: .default(Text("Install")) {
                    engine.runAction(
                        title: "Install encoding fix",
                        script: "install/encoder.sh",
                        args: ["install", "--efi", "auto"],
                        setsReboot: true,
                        doneMessage: "Encoding fix installed. Reboot to load the kext."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeEncoder:
            return Alert(
                title: Text("Remove the encoding fix?"),
                message: Text("Removes the LaunchDaemon service and VCNEncodeFloor.kext from your OpenCore EFI. Reboot to unload the kext."),
                primaryButton: .destructive(Text("Remove")) {
                    engine.runAction(
                        title: "Remove encoding fix",
                        script: "install/encoder.sh",
                        args: ["uninstall", "--efi", "auto"],
                        setsReboot: true,
                        doneMessage: "Encoding fix removed. Reboot to finish."
                    )
                },
                secondaryButton: .cancel()
            )
        case .installSensors:
            return Alert(
                title: Text("Install GPUSensors.kext?"),
                message: Text("Copies GPUSensors.kext to your OpenCore EFI and adds its entry to config.plist (with a backup). Reboot to load it."),
                primaryButton: .default(Text("Install")) {
                    engine.runAction(
                        title: "Install GPU sensors",
                        script: "install/sensors.sh",
                        args: ["install"],
                        setsReboot: true,
                        doneMessage: "GPU sensors kext installed on EFI. Reboot to load it."
                    )
                },
                secondaryButton: .cancel()
            )
        case .installSensorsTools:
            return Alert(
                title: Text("Install gpucontrol and gpusensors?"),
                message: Text("Copies gpucontrol and gpusensors to /Library/PrivilegedHelperTools, owned by root, where RyzenStatus looks for them, and links them in /usr/local/bin when that folder is root's too. The GPU sensors kext stays as it is. No reboot needed."),
                primaryButton: .default(Text("Install")) {
                    engine.runAction(
                        title: "Install GPU tools",
                        script: "install/sensors.sh",
                        args: ["tools"],
                        setsReboot: false,
                        doneMessage: "gpucontrol and gpusensors are in /Library/PrivilegedHelperTools."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeSensors:
            return Alert(
                title: Text("Remove GPUSensors.kext?"),
                message: Text("Removes GPUSensors.kext and its config.plist entry from your OpenCore EFI. Reboot to apply."),
                primaryButton: .destructive(Text("Remove")) {
                    engine.runAction(
                        title: "Remove GPU sensors",
                        script: "install/sensors.sh",
                        args: ["uninstall"],
                        setsReboot: true,
                        doneMessage: "GPU sensors kext removed from EFI. Reboot to apply."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeSensorsTools:
            return Alert(
                title: Text("Remove gpucontrol and gpusensors?"),
                message: Text("GPUSensors.kext is not loaded and is not on a mounted EFI partition, so only these two commands are removed from /Library/PrivilegedHelperTools (and a link in /usr/local/bin). A program with one of those names that is not ours is left alone. No reboot needed."),
                primaryButton: .destructive(Text("Remove")) {
                    engine.runAction(
                        title: "Remove GPU tools",
                        script: "install/sensors.sh",
                        args: ["uninstall-tools"],
                        setsReboot: false,
                        doneMessage: "gpucontrol and gpusensors are removed from /Library/PrivilegedHelperTools."
                    )
                },
                secondaryButton: .cancel()
            )
        case .removeAll:
            return Alert(
                title: Text("Remove all GPU components?"),
                message: Text("Runs install/undo.sh --yes to remove every installed kext, the encoding fix service, the decoder plug-ins, and gpucontrol and gpusensors from /Library/PrivilegedHelperTools (and their link in /usr/local/bin). Reboot afterwards. Kept: the log /var/log/vcnencodefix.log and the config.plist backups next to config.plist on the EFI."),
                primaryButton: .destructive(Text("Remove all")) {
                    engine.runAction(
                        title: "Remove all components",
                        script: "install/undo.sh",
                        args: ["--yes"],
                        setsReboot: true,
                        doneMessage: "All installed components removed. Reboot to finish."
                    )
                },
                secondaryButton: .cancel()
            )
        case .reboot:
            return Alert(
                title: Text("Restart now?"),
                message: Text("Save your work first. Other apps will be asked to quit."),
                primaryButton: .default(Text("Restart")) { engine.reboot() },
                secondaryButton: .cancel(Text("Later"))
            )
        }
    }
}

// MARK: - Plan sheet

struct PlanSheetView: View {
    let plan: PlanResult
    /// The parts are inside the app: no script names in the words around the plan.
    let bundled: Bool
    let onCancel: () -> Void
    let onInstall: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: plan.exitCode == 0 ? "checklist" : "xmark.octagon.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(plan.exitCode == 0 ? Color.accentColor : Color.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(plan.nothingToDo ? "Nothing to install" : plan.exitCode == 0 ? "Install plan" : "Cannot install")
                        .font(.system(size: 15, weight: .bold))
                    Text(plan.nothingToDo
                         ? "Everything you asked for is already in place on this Mac."
                         : plan.exitCode == 0
                         ? (bundled ? "Review what will be installed, then click Install."
                                    : "Review what install/install.sh will do, then click Install.")
                         : (bundled ? "Nothing can be installed yet. The reasons are below."
                                    : "install/install.sh plan exited with status \(plan.exitCode). Nothing can be installed."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            // The plan in plain words; what install.sh printed is under Details.
            VStack(alignment: .leading, spacing: 6) {
                if plan.canInstall {
                    ForEach(Array(plan.plainSteps.enumerated()), id: \.offset) { i, step in
                        Label("\(i + 1). \(step)", systemImage: "arrow.down.circle")
                            .font(.system(size: 12))
                    }
                    ForEach(plan.plainKept, id: \.self) { kept in
                        Label(kept, systemImage: "checkmark.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Text(plan.onlyTools ? "No restart needed." : "When it finishes, restart your Mac once.")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.top, 4)
                } else if plan.nothingToDo {
                    ForEach(plan.plainKept, id: \.self) { kept in
                        Label(kept, systemImage: "checkmark.circle").font(.system(size: 12))
                    }
                } else {
                    ForEach(plan.plainBlocks, id: \.self) { block in
                        Label(block, systemImage: "xmark.octagon").font(.system(size: 12))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            DisclosureGroup("Details") {
                ScrollView {
                    Text(plan.output)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(minHeight: 120, maxHeight: 240)
                .background(Color(NSColor.textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1)
                )
            }
            .font(.system(size: 11))

            HStack {
                Spacer()
                Button(plan.canInstall ? "Cancel" : "Close", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                if plan.canInstall {
                    Button("Install", action: onInstall)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}

// MARK: - App

@main
enum Launcher {
    static func main() {
        // --print-payload: says where the parts inside this app are and exits, without
        // opening a window (Tools/make-dmg.sh runs it on the app it puts in the DMG).
        // Exit status 0 when Contents/Resources/GPU holds them, 1 when it does not.
        if CommandLine.arguments.dropFirst().contains("--print-payload") {
            if let root = Engine.bundledRoot() {
                print("bundled: \(root.path)")
                exit(0)
            }
            print("no parts inside this app: Contents/Resources/\(Engine.bundledFolderName)/install is missing")
            exit(1)
        }
        RyzenStatusGPUApp.main()
    }
}

/// The standard About window (icon, name and version come from Info.plist), signed by Tosh, DrogaBox's mascot.
enum AboutPanel {
    static func show() {
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()])
        NSApp.activate(ignoringOtherApps: true)
    }

    /// His name only: he is already on the icon above it.
    static func credits() -> NSAttributedString {
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        return NSAttributedString(string: "Carpintosh, Tosh for friends",
                                  attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                                               .foregroundColor: NSColor.secondaryLabelColor,
                                               .paragraphStyle: centered])
    }
}

struct RyzenStatusGPUApp: App {
    init() { NSApplication.shared.setActivationPolicy(.regular) }
    var body: some Scene {
        Window("RyzenStatus GPU", id: "main") {
            ContentView()
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .appInfo) { Button("About RyzenStatus GPU") { AboutPanel.show() } }
        }
    }
}
