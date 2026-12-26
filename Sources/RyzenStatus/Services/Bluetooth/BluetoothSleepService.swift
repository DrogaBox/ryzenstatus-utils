// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import IOKit

/// Switches Bluetooth off while the Mac sleeps, so a closed laptop in a bag
/// stops grabbing the headphones the user is listening to elsewhere.
///
/// Unlike the plain sleep-and-wake toggle, the restore is honest: the state
/// found before sleep is remembered, so Bluetooth the user had already turned
/// off is never switched back on for them. The memory is a preference rather
/// than a variable, so a Mac shut down while asleep still gets its Bluetooth
/// back on the next launch instead of staying dark.
///
/// Nothing runs while the feature is off: no observers, no polling, no cost.
final class BluetoothSleepService {
    static let shared = BluetoothSleepService()

    /// A Bluetooth controller is soldered in or it is not; the answer cannot
    /// change while the Mac is running, so resolve it once.
    static let isSupported: Bool = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOBluetoothHCIController"))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }()

    private var observers: [NSObjectProtocol] = []

    private let wakeRestore = BluetoothWakeRestore(
        isOn: { BluetoothSleepService.isPoweredOn },
        turnOn: { BluetoothSleepService.setPowered(true) },
        settled: { UserDefaults.standard.set(false, forKey: DefaultsKey.bluetoothSleepRestorePending) },
        schedule: { DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: $0) })

    private init() {}

    func syncWithPreferences() {
        guard Self.isSupported else { return }
        // A restore still owed here means an earlier run switched Bluetooth
        // off and never saw the wake, because the Mac was shut down (or the
        // app quit) while it slept. The debt is paid before anything else,
        // and paid even when the feature has since been switched off, so
        // nothing RyzenStatus took away is ever kept.
        restoreIfOwed()
        if AppFeature.bluetoothSleep.isAvailable, BluetoothUsage.isAllowed(),
           UserDefaults.standard.bool(forKey: DefaultsKey.bluetoothSleepEnabled) {
            start()
        } else {
            stop()
        }
    }

    private func start() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.macWillSleep()
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.restoreIfOwed()
            },
        ]
    }

    func stop() {
        guard !observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }

    private func macWillSleep() {
        wakeRestore.cancel()
        let defaults = UserDefaults.standard
        let restoresOnWake = defaults.bool(forKey: DefaultsKey.bluetoothSleepRestoreOnWake)
        let plan = BluetoothSleepSupport.sleepPlan(isPoweredOn: Self.isPoweredOn == true,
                                                   restoresOnWake: restoresOnWake)
        defaults.set(BluetoothSleepSupport.owesRestoreAfterSleep(
            plan: plan, owedBefore: defaults.bool(forKey: DefaultsKey.bluetoothSleepRestorePending),
            restoresOnWake: restoresOnWake), forKey: DefaultsKey.bluetoothSleepRestorePending)
        if plan.powersOff { Self.setPowered(false) }
    }

    /// Reading the controller's power loads IOBluetooth; only a debt needs it.
    private func restoreIfOwed() {
        wakeRestore.start(ifOwed: UserDefaults.standard.bool(forKey: DefaultsKey.bluetoothSleepRestorePending))
    }

    // MARK: Controller power

    private typealias PowerGet = @convention(c) () -> Int32
    private typealias PowerSet = @convention(c) (Int32) -> Void

    /// Whether there is a controller to ask at this moment. Without it, a
    /// controller that is still coming back from sleep reads as switched off.
    private static let controllerAnswers: PowerGet? = {
        guard let handle = dlopen(frameworkPath, RTLD_LAZY),
              let symbol = dlsym(handle, "IOBluetoothPreferencesAvailable") else { return nil }
        return unsafeBitCast(symbol, to: PowerGet.self)
    }()

    private static let frameworkPath = "/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth"

    /// The Bluetooth controller's power switch, the same pair the menu bar
    /// item uses. Resolved once and guarded: without it the feature simply
    /// does nothing rather than pretending to work.
    private static let controllerPower: (get: PowerGet, set: PowerSet)? = {
        guard let handle = dlopen(frameworkPath, RTLD_LAZY),
              let getSymbol = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
              let setSymbol = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState")
        else { return nil }
        return (unsafeBitCast(getSymbol, to: PowerGet.self),
                unsafeBitCast(setSymbol, to: PowerSet.self))
    }()

    private static var isPoweredOn: Bool? {
        guard let controllerPower, controllerAnswers.map({ $0() != 0 }) ?? true else { return nil }
        switch controllerPower.get() {
        case 0: return false
        case 1: return true
        default: return nil
        }
    }

    private static func setPowered(_ on: Bool) {
        controllerPower?.set(on ? 1 : 0)
    }
}
