// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit
import IOKit.i2c

/// Brightness and contrast in the monitor itself, through a Radeon. Every
/// monitor here is made up: no interface is opened and nothing is sent.
enum FramebufferDDCTests {
    static func run(_ suite: TestSuite) {
        bytes(suite)
        reading(suite)
        order(suite)
        patience(suite)
        writing(suite)
        lowestContrast(suite)
        quitting(suite)
        refusals(suite)
        traffic(suite)
        requests(suite)
        matching(suite)
        preference(suite)
        sliderCaptions(suite)
    }

    /// What crosses the wire and how long is waited, in the order it happens.
    private enum Event: Equatable {
        case open(Int), send(Int, [UInt8]), receive(Int, Int), close(Int), pause(UInt32)
    }

    private final class Wire {
        var events: [Event] = []
        var clock: UInt64 = 1_000_000
        var onPause: () -> Void = {}
        lazy var traffic = FramebufferTraffic(now: { [unowned self] in clock }, pause: { [unowned self] in
            events.append(.pause($0))
            clock += UInt64($0)
            onPause()
        })
        var sent: [[UInt8]] { events.compactMap { if case .send(_, let bytes) = $0 { bytes } else { nil } } }
        var opens: Int { events.filter { if case .open = $0 { true } else { false } }.count }
    }

    private final class Monitor: FramebufferBus {
        let number: Int
        let wire: Wire
        var replies: [[UInt8]] = []
        var openResult = kIOReturnSuccess
        var sendResults: [IOReturn] = []
        var receiveResult = kIOReturnSuccess
        var transferTime: UInt64 = 1_000
        var isOpen = false
        var misuse = false

        init(_ number: Int, on wire: Wire) {
            self.number = number
            self.wire = wire
        }

        func open() -> IOReturn {
            wire.events.append(.open(number))
            misuse = misuse || isOpen
            isOpen = openResult == kIOReturnSuccess
            return openResult
        }

        func send(_ bytes: [UInt8]) -> IOReturn {
            wire.events.append(.send(number, bytes))
            misuse = misuse || !isOpen
            wire.clock += transferTime
            return sendResults.isEmpty ? kIOReturnSuccess : sendResults.removeFirst()
        }

        func receive(_ bytes: inout [UInt8], count: Int) -> IOReturn {
            wire.events.append(.receive(number, count))
            misuse = misuse || !isOpen
            wire.clock += transferTime
            bytes = replies.isEmpty ? [UInt8](repeating: 0, count: count) : replies.removeFirst()
            return receiveResult
        }

        func close() {
            wire.events.append(.close(number))
            isOpen = false
        }
    }

    private static func reply(_ code: UInt8, current: UInt16, maximum: UInt16, result: UInt8 = 0) -> [UInt8] {
        var bytes: [UInt8] = [0x6E, 0x88, 0x02, result, code, 0,
                              UInt8(maximum >> 8), UInt8(maximum & 0xFF), UInt8(current >> 8), UInt8(current & 0xFF)]
        bytes.append(bytes.reduce(0x50) { $0 ^ $1 })
        return bytes
    }

    private static let null: [UInt8] = [0x6E, 0x80, 0xBE, 0, 0, 0, 0, 0, 0, 0, 0]
    private static let askBrightness: [UInt8] = [0x51, 0x82, 0x01, 0x10, 0xAC]
    private static let askContrast: [UInt8] = [0x51, 0x82, 0x01, 0x12, 0xAE]

    // MARK: - Messages

    private static func bytes(_ suite: TestSuite) {
        suite.expect(FramebufferDDC.question(.brightness) == askBrightness && FramebufferDDC.question(.contrast) == askContrast,
                     "a question is the standard's own bytes, source address first")
        suite.expect(FramebufferDDC.setting(.brightness, 50) == [0x51, 0x84, 0x03, 0x10, 0x00, 0x32, 0x9A],
                     "and so is a setting")
        suite.expect(FramebufferDDC.setting(.contrast, 0x1234) == [0x51, 0x84, 0x03, 0x12, 0x12, 0x34, 0x8C],
                     "with the high byte first")
        for control in FramebufferDDC.Control.allCases {
            for message in [FramebufferDDC.question(control), FramebufferDDC.setting(control, 75)] {
                suite.expect(message.reduce(0x6E) { $0 ^ $1 } == 0, "the checksum covers the monitor's address")
            }
        }
        suite.expect(FramebufferDDC.Control.allCases.map(\.rawValue) == [0x10, 0x12],
                     "brightness and contrast are the only controls there are")
        // What an Apple silicon Mac sends has not moved by a byte.
        suite.expect(BrightnessSupport.readRequestPacket(code: 0x10) == [0x82, 0x01, 0x10, 0xAC]
                        && BrightnessSupport.writePacket(code: 0x10, value: 50) == [0x84, 0x03, 0x10, 0x00, 0x32, 0x9A],
                     "Apple silicon's packets are the same, without the source address")
    }

    private static func reading(_ suite: TestSuite) {
        let read = FramebufferDDC.reading
        suite.expect(read(reply(0x10, current: 40, maximum: 100), .brightness) == .value(current: 40, maximum: 100),
                     "a sound reply is read")
        suite.expect(read(null, .brightness) == .silent, "a null message says nothing")
        suite.expect(read([UInt8](repeating: 0, count: 11), .brightness) == .silent, "nor do zeroes")
        suite.expect(read([], .brightness) == .silent && read([0x6E, 0x88], .brightness) == .silent, "nor a cut reply")
        suite.expect(read(reply(0x12, current: 40, maximum: 100), .brightness) == .silent,
                     "the answer about another control is not this one's")
        var broken = reply(0x10, current: 40, maximum: 100)
        broken[9] ^= 1
        suite.expect(read(broken, .brightness) == .silent, "a bad checksum is not believed")
        suite.expect(read(reply(0x12, current: 0, maximum: 0, result: 1), .contrast) == .unsupported,
                     "a monitor can say it has no such control")
        var brokenNo = reply(0x12, current: 0, maximum: 0, result: 1)
        brokenNo[10] ^= 1
        suite.expect(read(brokenNo, .contrast) == .silent, "but only in a sound reply")
        suite.expect(read(reply(0x10, current: 0, maximum: 0, result: 1), .contrast) == .silent, "about that control")
    }

    // MARK: - Exchanges

    private static func order(_ suite: TestSuite) {
        let wire = Wire()
        let monitor = Monitor(1, on: wire)
        monitor.replies = [reply(0x10, current: 70, maximum: 100)]
        let ddc = FramebufferDDC(bus: monitor, traffic: wire.traffic, isOn: { true })
        suite.expect(ddc.read(.brightness) == .value(current: 70, maximum: 100), "a monitor that answers is read at once")
        suite.expect(wire.events == [.open(1), .send(1, askBrightness), .pause(50_000), .receive(1, 11), .close(1)],
                     "question, pause and answer are three steps, with the wait outside both transfers")
        suite.expect(!monitor.misuse, "and the interface is open for just that long")
    }

    private static func patience(_ suite: TestSuite) {
        let wire = Wire()
        let monitor = Monitor(1, on: wire)
        monitor.replies = [null, null, reply(0x10, current: 5, maximum: 100)]
        let ddc = FramebufferDDC(bus: monitor, traffic: wire.traffic, isOn: { true })
        suite.expect(ddc.read(.brightness) == .value(current: 5, maximum: 100), "a slow monitor gets three tries")
        let pauses = wire.events.compactMap { if case .pause(let time) = $0 { time } else { nil } }
        suite.expect(pauses == [50_000, 50_000, 100_000, 50_000, 200_000],
                     "each waits longer for the answer, and starts 50 ms after the last one ended")

        let mute = Wire()
        let silent = Monitor(1, on: mute)
        let asked = FramebufferDDC(bus: silent, traffic: mute.traffic, isOn: { true })
        suite.expect(asked.read(.brightness) == .silent && mute.sent == Array(repeating: askBrightness, count: 3),
                     "one that never answers is asked three times and no more")
        suite.expect(asked.read(.brightness, while: { false }) == .silent && mute.sent.count == 3,
                     "a question nobody waits for any more is not sent")

        let no = Wire()
        let plain = Monitor(1, on: no)
        plain.replies = [reply(0x12, current: 0, maximum: 0, result: 1)]
        suite.expect(FramebufferDDC(bus: plain, traffic: no.traffic, isOn: { true }).read(.contrast) == .unsupported
                        && no.sent.count == 1, "a no is an answer, and is not asked again")
    }

    private static func writing(_ suite: TestSuite) {
        let wire = Wire()
        let monitor = Monitor(1, on: wire)
        var allowed = false
        let ddc = FramebufferDDC(bus: monitor, traffic: wire.traffic, isOn: { allowed })
        suite.expect(!ddc.write(.brightness, 50, of: 100) && !ddc.write(.contrast, 50, of: 100) && wire.events.isEmpty,
                     "with the option off nothing is written, and no interface is even opened")
        allowed = true
        suite.expect(ddc.write(.brightness, 50, of: 100)
                        && wire.events == [.open(1), .send(1, FramebufferDDC.setting(.brightness, 50)), .close(1)],
                     "with it on a setting is one message")
        suite.expect(!ddc.write(.brightness, 60, of: 100, while: { false }) && wire.sent.count == 1,
                     "a setting that no longer counts is not sent")

        monitor.sendResults = [kIOReturnIOError]
        suite.expect(ddc.write(.contrast, 10, of: 100) && wire.sent.count == 3, "one that got lost is sent once more")
        monitor.sendResults = Array(repeating: kIOReturnIOError, count: 5)
        suite.expect(!ddc.write(.contrast, 10, of: 100) && wire.sent.count == 5, "and not a third time")
        wire.onPause = { allowed = false }
        suite.expect(!ddc.write(.contrast, 10, of: 100) && wire.sent.count == 5,
                     "switching the option off reaches a setting that is waiting for its turn")
        suite.expect(!monitor.misuse, "every message had the interface open")

        // Switched off between two tries of a question nobody answers.
        let late = Wire()
        let silent = Monitor(1, on: late)
        var on = true
        let asking = FramebufferDDC(bus: silent, traffic: late.traffic, isOn: { on })
        late.onPause = { on = false }
        suite.expect(asking.read(.contrast) == .gone && late.sent.count == 1 && late.opens == 1,
                     "switching the option off stops the questions too")
        suite.expect(asking.read(.brightness) == .gone && late.opens == 1, "and with it off not one is asked")
    }

    /// Some monitors go black without contrast, and remember it.
    private static func lowestContrast(_ suite: TestSuite) {
        for (maximum, lowest) in [(100, 10), (255, 26), (50, 5), (63, 7), (70, 7), (1, 1), (0, 10), (65_535, 6_554)] as [(UInt16, UInt16)] {
            let wire = Wire()
            let monitor = Monitor(1, on: wire)
            let ddc = FramebufferDDC(bus: monitor, traffic: wire.traffic, isOn: { true })
            for value in [0, lowest - 1, lowest, maximum] { _ = ddc.write(.contrast, value, of: maximum) }
            suite.expect(wire.sent == [lowest, lowest, lowest, max(maximum, lowest)].map { FramebufferDDC.setting(.contrast, $0) },
                         "contrast never goes under a tenth of \(maximum), whoever asks")
            suite.expect(ddc.write(.brightness, 0, of: maximum) && wire.sent.last == FramebufferDDC.setting(.brightness, 0),
                         "brightness still goes to its end")
        }
        suite.expect(BrightnessSupport.deviceValue(for: FramebufferDDC.Control.lowestContrast, maximum: 100) == 10,
                     "the lowest step of the slider is that tenth")
        suite.expect(FramebufferDDC.contrastRange(showing: 0.75) == 0.1...1 && FramebufferDDC.contrastRange(showing: 0.1) == 0.1...1,
                     "and it goes no lower")
        suite.expect(FramebufferDDC.contrastRange(showing: 0.04) == 0.04...1 && FramebufferDDC.contrastRange(showing: 0) == 0...1,
                     "a monitor that is lower already shows where it is")

        let dark = Wire()
        let monitor = Monitor(1, on: dark)
        monitor.replies = [reply(0x12, current: 4, maximum: 100)]
        let ddc = FramebufferDDC(bus: monitor, traffic: dark.traffic, isOn: { true })
        suite.expect(ddc.read(.contrast) == .value(current: 4, maximum: 100) && dark.sent == [askContrast],
                     "and reading it does not raise it")
    }

    /// A transfer that does not come back must not keep the app from quitting.
    private static func quitting(_ suite: TestSuite) {
        let queue = DispatchQueue(label: "test.monitor.queue")
        let ran = DispatchSemaphore(value: 0)
        suite.expect(BrightnessSupport.finish(on: queue, within: 5) { ran.signal() } && ran.wait(timeout: .now()) == .success,
                     "the pictures are put back before the app goes")
        let driver = DispatchSemaphore(value: 0)
        queue.async { driver.wait() }
        suite.expect(!BrightnessSupport.finish(on: queue, within: 0.05) {}, "a driver that never answers is not waited for")
        driver.signal()
    }

    private static func refusals(_ suite: TestSuite) {
        let cases: [(IOReturn, FramebufferDDC.Answer)] = [
            (kIOReturnBusy, .busy), (kIOReturnExclusiveAccess, .busy), (kIOReturnOffline, .asleep),
            (kIOReturnUnsupported, .gone), (kIOReturnNoDevice, .gone), (kIOReturnNotAttached, .gone),
        ]
        for (result, answer) in cases {
            for stage in 0..<3 {
                let wire = Wire()
                let monitor = Monitor(1, on: wire)
                switch stage {
                case 0: monitor.openResult = result
                case 1: monitor.sendResults = [result]
                default: monitor.receiveResult = result
                }
                let ddc = FramebufferDDC(bus: monitor, traffic: wire.traffic, isOn: { true })
                suite.expect(ddc.read(.brightness) == answer && wire.opens == 1 && !monitor.isOpen,
                             "\(answer) at step \(stage) is told apart from silence, and not insisted on")
                guard stage < 2 else { continue }
                if stage == 1 { monitor.sendResults = [result] }
                suite.expect(!ddc.write(.brightness, 10, of: 100) && wire.opens == 2 && !monitor.isOpen, "nor for a setting")
            }
        }
        let later: [FramebufferDDC.Answer] = [.busy, .asleep, .gone, .silent, .unsupported, .value(current: 1, maximum: 2)]
        suite.expect(later.filter(\.isWorthAnotherTry) == [.busy, .asleep],
                     "only a monitor that was off or in use is asked again by itself")
        suite.expect(FramebufferDDC.failure(kIOReturnSuccess) == nil && FramebufferDDC.failure(kIOReturnIOError) == .silent
                        && FramebufferDDC.failure(kIOReturnTimeout) == .silent, "any other error is a monitor that did not answer")
    }

    // MARK: - One at a time

    private static func traffic(_ suite: TestSuite) {
        let wire = Wire()
        let first = Monitor(1, on: wire), second = Monitor(2, on: wire)
        first.replies = [reply(0x10, current: 1, maximum: 100)]
        second.replies = [reply(0x10, current: 2, maximum: 100)]
        _ = FramebufferDDC(bus: first, traffic: wire.traffic, isOn: { true }).read(.brightness)
        _ = FramebufferDDC(bus: second, traffic: wire.traffic, isOn: { true }).read(.brightness)
        suite.expect(wire.events[5] == .pause(50_000) && wire.events[6] == .open(2),
                     "another monitor waits its 50 ms too: it is the same card")

        // Two threads, two monitors: whatever one is doing is finished first.
        let shared = Wire()
        let monitors = (1...2).map { Monitor($0, on: shared) }
        monitors.forEach { $0.replies = Array(repeating: null, count: 60) }
        // Made before the threads start: two that make a lazy value at the same
        // time can each get one of their own. The app's is made only once.
        let door = shared.traffic
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let ddc = FramebufferDDC(bus: monitors[index], traffic: door, isOn: { true })
            for _ in 0..<20 { _ = ddc.read(.brightness) }
        }
        var open: Int?
        var overlaps = 0
        for event in shared.events {
            switch event {
            case .open(let number):
                if open != nil { overlaps += 1 }
                open = number
            case .send(let number, _), .receive(let number, _): if open != number { overlaps += 1 }
            case .close: open = nil
            case .pause: break
            }
        }
        suite.expect(shared.sent.count == 120 && overlaps == 0, "two monitors are never spoken to at the same time")

        let slow = Wire()
        let stuck = Monitor(1, on: slow)
        stuck.transferTime = FramebufferTraffic.slowTransferMicroseconds
        stuck.replies = [reply(0x10, current: 1, maximum: 100)]
        let ddc = FramebufferDDC(bus: stuck, traffic: slow.traffic, isOn: { true })
        suite.expect(ddc.read(.brightness) == .gone && slow.sent.count == 1 && !stuck.isOpen && slow.traffic.isStopped,
                     "a transfer that holds the screen up is the last one")
        let events = slow.events.count
        suite.expect(ddc.read(.contrast) == .gone && !ddc.write(.brightness, 1, of: 100)
                        && slow.events.dropFirst(events).allSatisfy { $0 == .pause(50_000) },
                     "for every monitor, until the app starts again")
        let quick = Wire()
        let fine = Monitor(1, on: quick)
        fine.transferTime = FramebufferTraffic.slowTransferMicroseconds - 1
        fine.replies = [reply(0x10, current: 1, maximum: 100)]
        suite.expect(FramebufferDDC(bus: fine, traffic: quick.traffic, isOn: { true }).read(.brightness)
                        == .value(current: 1, maximum: 100) && !quick.traffic.isStopped, "a merely slow one is not")
    }

    private static func requests(_ suite: TestSuite) {
        let simple = IOOptionBits(kIOI2CSimpleTransactionType), none = IOOptionBits(kIOI2CNoTransactionType)
        let send = IOKitFramebufferBus.request(sending: 5, receiving: 0)
        suite.expect(send.sendTransactionType == simple && send.replyTransactionType == none
                        && send.sendAddress == 0x6E && send.sendBytes == 5 && send.replyBytes == 0,
                     "a send is only a send, to the monitor's control address")
        let receive = IOKitFramebufferBus.request(sending: 0, receiving: 11)
        suite.expect(receive.sendTransactionType == none && receive.replyTransactionType == simple
                        && receive.replyAddress == 0x6F && receive.replyBytes == 11 && receive.sendBytes == 0
                        && receive.sendAddress == 0,
                     "a read is only a read, from the same place")
        suite.expect(send.minReplyDelay == 0 && receive.minReplyDelay == 0, "the driver is never asked to wait with the display locked")
    }

    // MARK: - Finding the monitor

    private static func matching(_ suite: TestSuite) {
        let root = "IOService:/AppleACPIPlatformExpert/PCI0@0/GFX0@0/ATY,Radeon/ATY,RadeonFramebuffer"
        func display(_ index: Int, _ location: String?, vendor: Int64 = 2513, product: Int64 = 32576)
            -> (index: Int, identity: BrightnessSupport.DisplayIdentity) {
            var identity = BrightnessSupport.DisplayIdentity()
            identity.vendorID = vendor
            identity.productID = product
            identity.serialNumber = 7
            identity.ioDisplayLocation = location
            return (index, identity)
        }
        func service(_ ordinal: Int, _ location: String) -> BrightnessSupport.ServiceIdentity {
            BrightnessSupport.ServiceIdentity(ioDisplayLocation: location, ordinal: ordinal)
        }
        let paths = (0...1).map { "\(root)@\($0)/display0/AppleDisplay" }
        let services = [service(1, paths[0]), service(2, paths[1])]
        suite.expect(FramebufferDDC.assignment(displays: [display(4, paths[1]), display(5, paths[0])], services: services)
                        == [4: 2, 5: 1], "two equal monitors are told apart by their output")
        suite.expect(FramebufferDDC.assignment(displays: [display(0, nil), display(1, ""), display(2, "\(root)@3/display0/AppleDisplay")],
                                               services: services).isEmpty, "a display with no path, or another one, gets none")
        suite.expect(FramebufferDDC.assignment(displays: [display(0, nil)], services: [services[0]]).isEmpty,
                     "even when only one is left: it could be another card's")
        suite.expect(FramebufferDDC.assignment(displays: [display(0, paths[0])],
                                               services: [services[0], service(3, paths[0])]).isEmpty, "nor is one of two picked")
        suite.expect(FramebufferDDC.assignment(displays: [display(0, paths[0], vendor: 0x5996, product: 0x91A8)],
                                               services: services).isEmpty, "a headset that DDC harms is left alone")
        suite.expect(FramebufferDDC.mayAsk(vendor: 0x5996, product: 1) && FramebufferDDC.mayAsk(vendor: nil, product: nil),
                     "only that one")
    }

    private static func preference(_ suite: TestSuite) {
        suite.expect(Defaults.registeredDefaults[DefaultsKey.monitorControlEnabled] as? Bool == false,
                     "the option is off until someone turns it on")
        suite.expect(!SettingsBackupSupport.exportKeys().contains(DefaultsKey.monitorControlEnabled),
                     "and a backup does not turn it on in another Mac")
        for language in AppLanguage.allCases {
            let strings = MonitorControlStrings.localized(language)
            suite.expect(!strings.toggle.isEmpty && !strings.contrast.isEmpty && strings.caption.contains("DDC/CI")
                            && (language == .enUS || strings.toggle != MonitorControlStrings.localized(.enUS).toggle),
                         "\(language.rawValue): the option explains itself")
        }
    }

    /// Under each display in Settings: whether its slider moves light or only
    /// darkens the picture. It follows the route, so it changes with the option.
    private static func sliderCaptions(_ suite: TestSuite) {
        func monitor(_ method: BrightnessDisplay.Method?, active: Bool = true) -> BrightnessDisplay {
            BrightnessDisplay(id: 7, name: "Monitor", isBuiltIn: false, method: method, isActive: active,
                              brightness: 1, readable: true)
        }
        var seen = Set<String>()
        for language in AppLanguage.allCases {
            let strings = MonitorControlStrings.localized(language)
            let texts = [strings.movesLight, strings.darkensPicture, strings.movesLightThenDarkens]
            suite.expect(Set(texts).count == 3 && texts.allSatisfy { !$0.isEmpty }
                            && (language == .enUS || Set(texts).isDisjoint(with: englishCaptions)),
                         "\(language.rawValue): the three captions tell the sliders apart")
            suite.expect(strings.slider(of: monitor(.software), darkensFurther: false) == strings.darkensPicture
                            && strings.slider(of: monitor(.ddc), darkensFurther: false) == strings.movesLight,
                         "\(language.rawValue): the caption changes when the monitor itself is adjusted")
            seen.formUnion(texts)
        }
        let strings = MonitorControlStrings.localized(.enUS)
        suite.expect(strings.slider(of: monitor(.system), darkensFurther: false) == strings.movesLight,
                     "a panel macOS adjusts moves its own light")
        suite.expect(strings.slider(of: monitor(.ddc), darkensFurther: true) == strings.movesLightThenDarkens,
                     "a slider that goes on below the lowest light says so")
        suite.expect(strings.slider(of: monitor(.software), darkensFurther: true) == strings.darkensPicture,
                     "but never promises light that does not move")
        suite.expect(strings.slider(of: monitor(nil), darkensFurther: false) == nil
                        && strings.slider(of: monitor(.ddc, active: false), darkensFurther: false) == nil,
                     "no slider, no caption")
        suite.expect(seen.count >= 3 * (AppLanguage.allCases.count - 1), "each language has words of its own (\(seen.count))")
    }

    private static let englishCaptions: Set<String> = {
        let strings = MonitorControlStrings.localized(.enUS)
        return [strings.movesLight, strings.darkensPicture, strings.movesLightThenDarkens]
    }()
}
