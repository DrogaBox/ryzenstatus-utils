// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Vorssaint
// Copyright (C) 2026 RyzenStatus

import AppKit
import FinderSync
import Carbon
import Security

extension FeatureStrings {
    static func finderNewFile(_ language: AppLanguage) -> FinderNewFileStrings {
        FinderNewFileStrings.localized(language.rawValue)
    }
}

/// No watcher or polling is needed: Finder invokes the feature on demand.
enum FinderNewFileService {
    private static var replayGuard = FinderNewFileReplayGuard()
    private static let io = FinderNewFileIO()
    // Main-thread state: don't accept a queued Finder action while permissions
    // or the app itself are being removed.
    private static var tearingDown = false
    private static var quitting = false
    private static var destinationPanel: NSOpenPanel?
    private static var endedOldExtensions = false

    static var enabled: Bool {
        !tearingDown && AppFeature.finderNewFile.isAvailable
            && UserDefaults.standard.bool(forKey: DefaultsKey.finderNewFileEnabled)
    }

    static var items: [FinderNewFileItem] {
        FinderNewFileItem.items(UserDefaults.standard.string(forKey: DefaultsKey.finderNewFileItems) ?? "")
    }

    static func syncWithPreferences() {
        let enabled = Self.enabled
        publish(enabled: enabled)
        // Once per launch: an update opens the app again.
        guard enabled, !endedOldExtensions else { return }
        endedOldExtensions = true
        DispatchQueue.global(qos: .utility).async { FinderNewFileOldExtension.end() }
    }

    static func suspend() {
        publish(enabled: false)
    }

    static func beginSystemTeardown() {
        tearingDown = true
        io.suspend()
        suspend()
    }

    static func endSystemTeardown() {
        tearingDown = false
        io.resume()
        syncWithPreferences()
    }

    /// Called on the teardown worker after admission has stopped. A file
    /// write already in progress may finish before permissions/data are removed.
    static func waitForPendingIO() { io.waitUntilIdle() }

    // Normal quit differs from a permission reset: accepted requests keep
    // their generation and finish, but new work cannot enter. Do not hide
    // the persisted menu: the extension can launch the host again later.
    /// Whether a file or a template is still being written.
    static func beginTermination() -> Bool {
        quitting = true
        cancelDestinationPanel()
        return !io.isIdle
    }

    /// What `beginTermination` found under way.
    static var pendingIO: DispatchGroup { io.pending }

    static var acceptsTemplateEdits: Bool { io.ticket != nil }
    static var acceptsNewWork: Bool { !quitting && acceptsTemplateEdits }

    static func removeTemplate(_ template: FinderNewFileItem.Template) {
        io.enqueue { FinderNewFileTemplateStore.remove(template) }
    }

    static func importTemplate(_ source: URL,
                               completion: @escaping (Result<FinderNewFileItem.Template, Error>) -> Void) {
        guard acceptsNewWork, let ticket = io.ticket else {
            completion(.failure(CocoaError(.userCancelled)))
            return
        }
        io.enqueue({
            Result { () throws -> FinderNewFileItem.Template in
                guard io.isCurrent(ticket) else { throw CocoaError(.userCancelled) }
                return try FinderNewFileTemplateStore.importFile(source)
            }
        }, completion: { result in
            guard io.isCurrent(ticket) else {
                if case .success(let template) = result { removeTemplate(template) }
                completion(.failure(CocoaError(.userCancelled)))
                return
            }
            completion(result)
        })
    }

    /// Finder Sync enablement is a PlugInKit user election, not a TCC grant.
    /// Only an explicit Clear all permissions/uninstall may change it.
    static func clearExtensionPermission() -> Bool {
        #if DEBUG
        let id = "com.ryzenstatus.utils.dev.finder-new-file"
        #else
        let id = "com.ryzenstatus.utils.finder-new-file"
        #endif
        // Use the exact identifier and verify the system election, rather
        // than relying on a potentially stale FinderSync enablement query.
        let ignored = FinderNewFileExtensionElection.ensureIgnored(identifier: id) { arguments in
            let result = Shell.run("/usr/bin/pluginkit", arguments)
            if result.status != 0 {
                NSLog("RyzenStatus Finder extension reset failed (%d): %@", result.status, result.output)
            }
            return result
        }
        NSLog("RyzenStatus Finder extension reset for %@: %@", id, ignored ? "confirmed" : "unconfirmed")
        return ignored
    }

    private static func publish(enabled: Bool) {
        if !enabled {
            cancelDestinationPanel()
            // Someone who never used it gets no preferences file for it.
            guard FinderNewFileExchange.snapshot()?.enabled == true else { return }
        }
        let language = L10n.shared.language
        let strings = FeatureStrings.finderNewFile(language)
        let snapshot = FinderNewFileSnapshot(enabled: enabled, language: language.rawValue,
            entries: enabled ? items.filter(\.isEnabled).map { $0.menuItem(strings) } : [])
        do { try FinderNewFileExchange.publish(snapshot) }
        catch { NSLog("RyzenStatus Finder menu preferences could not be shared: %@", error.localizedDescription) }
    }

    /// Reports the system's enablement state, not whether Finder has launched the extension process.
    static var extensionEnabled: Bool { FIFinderSyncController.isExtensionEnabled }

    static func openExtensionSettings() {
        FIFinderSyncController.showExtensionManagementInterface()
    }

    /// Capture the OS sender synchronously, before leaving the Apple event.
    static func handleOpenURLs(_ urls: [URL]) {
        guard !quitting, enabled else { return }
        let requests = urls.compactMap { FinderNewFileRequest.decode($0) }
        guard !requests.isEmpty else { return }
        guard FinderNewFileSender.isEmbeddedExtension() else {
            NSLog("RyzenStatus Finder New File: rejected unauthenticated Apple event")
            return
        }
        // Register authenticated requests before a subsequent quit can close
        // admission. Only the small preflight runs in the Apple event callback.
        for request in requests { handle(request) }
    }

    private static func handle(_ request: FinderNewFileRequest) {
        guard !quitting, enabled, extensionEnabled,
              let item = items.first(where: { $0.id == request.itemID && $0.isEnabled }),
              replayGuard.accept(request), let ticket = io.ticket else { return }
        if let directory = request.directory {
            enqueueCreation(of: item, in: directory, ticket: ticket)
        } else {
            chooseDirectory(for: item, ticket: ticket)
        }
    }

    private static func cancelDestinationPanel() {
        let panel = destinationPanel
        destinationPanel = nil
        if panel?.isVisible == true { panel?.cancel(nil) }
    }

    private static func chooseDirectory(for item: FinderNewFileItem, ticket: UUID) {
        cancelDestinationPanel()
        let panel = NSOpenPanel()
        destinationPanel = panel
        let strings = FeatureStrings.finderNewFile(L10n.shared.language)
        panel.title = strings.title
        panel.prompt = strings.create
        panel.message = item.outputName
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        // The front Finder window may have changed since its toolbar was
        // clicked. Use its folder only as a suggestion for the user's choice.
        DispatchQueue.global(qos: .userInitiated).async {
            let suggestedPath = FinderBridge.insertionLocationPath(asking: false)
            FinderNewFileIO.onMain {
                guard destinationPanel === panel else { return }
                guard !quitting, io.isCurrent(ticket), enabled, extensionEnabled,
                      items.contains(item) else { cancelDestinationPanel(); return }
                if let suggestedPath {
                    panel.directoryURL = URL(fileURLWithPath: suggestedPath, isDirectory: true)
                }
                NSApp.activate(ignoringOtherApps: true)
                panel.begin { [weak panel] response in
                    guard let panel, destinationPanel === panel else { return }
                    destinationPanel = nil
                    guard response == .OK, let directory = panel.url, !quitting,
                          FinderNewFileRequest.isLocalDirectoryURL(directory) else { return }
                    enqueueCreation(of: item, in: directory, ticket: ticket)
                }
                panel.makeKeyAndOrderFront(nil)
            }
        }
    }

    private static func enqueueCreation(of item: FinderNewFileItem, in directory: URL, ticket: UUID) {
        // The immutable request and item travel together. Before starting
        // I/O, recheck the main-thread configuration: a waiting request must
        // not run after disablement, editing or a permission reset.
        io.enqueueCreation(in: directory, ticket: ticket, isConfigured: {
            enabled && extensionEnabled && items.contains(item)
        }) { directory in
            do {
                _ = try FinderNewFileCreator.create(item, in: directory,
                    templateDirectory: FinderNewFileTemplateStore.directory,
                    bundledTemplates: Bundle.main.resourceURL?.appendingPathComponent("FinderNewFileTemplates", isDirectory: true))
            } catch {
                // Do not open a new modal alert while AppKit is quitting.
                NSLog("RyzenStatus Finder New File: creation failed: %@", error.localizedDescription)
                FinderNewFileIO.onMain {
                    guard !quitting, io.isCurrent(ticket), enabled else { return }
                    showCreationError(error, directory: directory)
                }
            }
        }
    }

    private static func showCreationError(_ error: Error, directory: URL) {
        let strings = FeatureStrings.finderNewFile(L10n.shared.language)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = strings.error
        alert.informativeText = directory.path + "\n\n" + error.localizedDescription
        alert.addButton(withTitle: strings.cancel)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

}

/// Authenticate the sender while AppKit is still handling the Apple event.
/// A bundle identifier or a PID supplied in a URL is not proof of identity.
/// The read-only sender audit token is supplied by the OS, and the running
/// code must match the exact signed extension embedded in this installation.
/// This works with stable local, ad-hoc and Developer ID signatures alike.
enum FinderNewFileSender {
    static func isEmbeddedExtension() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let token = event.attributeDescriptor(forKeyword: AEKeyword(keySenderAuditTokenAttr))?.data,
              token.count == 32,
              let requirement = embeddedRequirement() else { return false }
        return isValid(kSecGuestAttributeAudit, token, requirement)
    }

    /// Only the extension inside this copy of the app meets it.
    static func embeddedRequirement() -> SecRequirement? {
        guard let plugIns = Bundle.main.builtInPlugInsURL else { return nil }
        let extensionURL = plugIns.appendingPathComponent("RyzenStatusNewFile.appex", isDirectory: true)
        let flags = SecCSFlags(rawValue: 0)
        var expected: SecStaticCode?
        guard SecStaticCodeCreateWithPath(extensionURL as CFURL, flags, &expected) == errSecSuccess,
              let expected,
              SecStaticCodeCheckValidity(expected, flags, nil) == errSecSuccess else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(expected, SecCSFlags(rawValue: kSecCSSigningInformation),
                                             &info) == errSecSuccess,
              let hash = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return nil }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(("cdhash H\"\(hex)\"" as CFString), flags,
                                             &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func isValid(_ attribute: CFString, _ value: Any, _ requirement: SecRequirement) -> Bool {
        let flags = SecCSFlags(rawValue: 0)
        var sender: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [attribute as String: value] as CFDictionary, flags,
                                             &sender) == errSecSuccess,
              let sender else { return false }
        return SecCodeCheckValidity(sender, flags, requirement) == errSecSuccess
    }
}

/// Finder keeps the extension it started, so after an update the menu still
/// comes from the copy that was replaced, and its requests are refused above.
/// Ending that one lets Finder start the new one.
enum FinderNewFileOldExtension {
    static let processName = "RyzenStatusNewFile"

    static func end() {
        guard let requirement = FinderNewFileSender.embeddedRequirement() else { return }
        for pid in old(among: running(named: processName), isCurrent: {
            FinderNewFileSender.isValid(kSecGuestAttributePid, $0, requirement)
        }) { kill(pid, SIGTERM) }
    }

    static func old(among pids: [pid_t], isCurrent: (pid_t) -> Bool) -> [pid_t] {
        pids.filter { $0 > 1 && !isCurrent($0) }
    }

    /// This user's processes of that name. An updated copy may no longer have a path to go by.
    static func running(named name: String) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: max(1, Int(proc_listallpids(nil, 0))) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        return pids.prefix(max(0, Int(count))).filter { pid in
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                  info.pbi_uid == getuid() else { return false }
            return withUnsafeBytes(of: info.pbi_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == name
        }
    }
}
