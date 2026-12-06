// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Combine
import Foundation
import IOKit.kext

/// Runs `IntelOnlyCodeScanner` on demand, off the main thread. A full scan
/// reads thousands of files, so it starts only from the Scan button: never at
/// launch, never on a timer. The last result stays until the next scan.
@MainActor
final class IntelOnlyCodeScan: ObservableObject {
    static let shared = IntelOnlyCodeScan()

    enum State: Equatable {
        case idle
        case scanning(checkedFiles: Int)
        case finished(IntelOnlyCodeScanner.Result)
    }

    @Published private(set) var state: State = .idle
    /// Whether IntelMKLFixup.kext was loaded when the last scan finished.
    @Published private(set) var fixupLoaded = false

    /// IntelMKLFixup's bundle identifier, as its Xcode project sets it.
    nonisolated static let fixupBundleID = "com.github.whatdahopper.IntelMKLFixup"
    static let fixupURL = URL(string: "https://github.com/Carnations-Botanica/IntelMKLFixup")!
    static let friendlyAMDURL = URL(string: "https://github.com/JonathanFerraz/FriendlyAMD")!

    private var task: Task<Void, Never>?

    var isScanning: Bool {
        if case .scanning = state { return true }
        return false
    }

    func start() {
        guard !isScanning else { return }
        // A cancelled scan puts the previous list back rather than an empty page.
        let previous: IntelOnlyCodeScanner.Result?
        if case .finished(let result) = state { previous = result } else { previous = nil }
        state = .scanning(checkedFiles: 0)
        let roots = IntelOnlyCodeScanner.defaultRoots()
        task = Task.detached(priority: .utility) { [weak self] in
            let result = IntelOnlyCodeScanner.scan(roots: roots, progress: { checked in
                Task { @MainActor [weak self] in
                    guard let self, case .scanning = self.state else { return }
                    self.state = .scanning(checkedFiles: checked)
                }
            }, isCancelled: { Task.isCancelled })
            let loaded = Self.isFixupLoaded()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.task = nil
                if let result {
                    self.fixupLoaded = loaded
                    self.state = .finished(result)
                } else {
                    self.state = previous.map(State.finished) ?? .idle
                }
            }
        }
    }

    func cancel() {
        task?.cancel()
    }

    nonisolated static func isFixupLoaded() -> Bool {
        let ids = [fixupBundleID] as CFArray
        guard let info = KextManagerCopyLoadedKextInfo(ids, nil)?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        return info[fixupBundleID] != nil
    }
}
