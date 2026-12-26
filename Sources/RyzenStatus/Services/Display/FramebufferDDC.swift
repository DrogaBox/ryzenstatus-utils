// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation
import IOKit
import IOKit.graphics
import IOKit.i2c

/// One monitor's own controls on a Mac with a Radeon, where the graphics
/// driver publishes an I2C interface for each output.
///
/// The driver holds the display's lock during a transfer, so everything here
/// keeps a transfer short: a question and its answer go separately, and the
/// wait between them happens on this side, with no lock held.
///
/// Work queue only. Only brightness and contrast exist here, to read and to
/// set, and no message leaves unless `isOn` says so at that moment.
final class FramebufferDDC {
    enum Control: UInt8, CaseIterable {
        case brightness = 0x10
        case contrast = 0x12

        /// The least that is ever sent, of the monitor's own `maximum`. With
        /// no contrast some monitors show a black picture, their own menu
        /// included, and keep it after they are switched off.
        func lowest(of maximum: UInt16) -> UInt16 {
            switch self {
            case .brightness: return 0
            case .contrast: return UInt16((Int(BrightnessSupport.sanitizedMaximum(maximum)) + 9) / 10)
            }
        }

        /// The same as a share of the maximum, which is what a slider has.
        static let lowestContrast = 0.1
    }

    /// Where a slider for a contrast can go. A monitor that was set lower in
    /// its own menu shows as it is, and is not raised until someone moves it.
    static func contrastRange(showing contrast: Double) -> ClosedRange<Double> {
        min(Control.lowestContrast, max(contrast, 0))...1
    }

    enum Answer: Equatable {
        case value(current: UInt16, maximum: UInt16)
        /// The monitor answered that it has no such control.
        case unsupported
        /// Nothing that makes sense came back.
        case silent
        /// Another app has the interface, or the monitor is off. Neither says
        /// anything about the monitor, and both are worth another try later.
        case busy, asleep
        case gone

        var isWorthAnotherTry: Bool { self == .busy || self == .asleep }
    }

    private let bus: any FramebufferBus
    private let traffic: FramebufferTraffic
    private let isOn: () -> Bool

    init(bus: any FramebufferBus, traffic: FramebufferTraffic = .shared, isOn: @escaping () -> Bool) {
        self.bus = bus
        self.traffic = traffic
        self.isOn = isOn
    }

    /// The wait for each try's answer, in microseconds. The first is what the
    /// standard asks for; a monitor that sent nothing useful gets longer.
    static let answerPauses: [UInt32] = [50_000, 100_000, 200_000]
    static let writeTries = 2

    /// Asks for one control. `isCurrent` is read before every try.
    func read(_ control: Control, while isCurrent: () -> Bool = { true }) -> Answer {
        for pause in Self.answerPauses {
            guard isCurrent() else { return .silent }
            let answer = ask(control, pause: pause)
            if answer != .silent { return answer }
        }
        return .silent
    }

    /// Sets one control of a monitor that goes up to `maximum`, and answers
    /// whether the message went through. Whoever asks, a value under the lowest
    /// one leaves as the lowest one.
    func write(_ control: Control, _ value: UInt16, of maximum: UInt16, while isCurrent: () -> Bool = { true }) -> Bool {
        let value = max(value, control.lowest(of: maximum))
        for _ in 0..<Self.writeTries {
            guard isCurrent(), isOn() else { return false }
            let refusal = traffic.exchange {
                // Both can have changed while this waited for its turn.
                guard isCurrent(), isOn() else { return .gone }
                return withBus { Self.failure(traffic.transfer { bus.send(Self.setting(control, value)) }) }
            }
            guard let refusal else { return true }
            guard refusal == .silent else { return false }
        }
        return false
    }

    private func ask(_ control: Control, pause: UInt32) -> Answer {
        let answer = traffic.exchange {
            guard isOn() else { return .gone }
            return withBus {
                if let refusal = Self.failure(traffic.transfer { bus.send(Self.question(control)) }) { return refusal }
                traffic.pause(pause)
                var reply: [UInt8] = []
                let result = traffic.transfer { bus.receive(&reply, count: BrightnessSupport.replyLength) }
                return Self.failure(result) ?? Self.reading(reply, of: control)
            }
        }
        return answer ?? .silent
    }

    /// The interface belongs to one app at a time, so it is open only for as
    /// long as one message or one question and its answer take.
    private func withBus(_ body: () -> Answer?) -> Answer? {
        if let refusal = Self.failure(bus.open()) { return refusal }
        defer { bus.close() }
        return body()
    }

    // MARK: - Rules

    /// What a refused transfer says about the monitor. Nil when it went through.
    static func failure(_ result: IOReturn) -> Answer? {
        switch result {
        case kIOReturnSuccess: return nil
        case kIOReturnBusy, kIOReturnExclusiveAccess: return .busy
        case kIOReturnOffline: return .asleep
        case kIOReturnUnsupported, kIOReturnNoDevice, kIOReturnNotAttached: return .gone
        default: return .silent
        }
    }

    /// The app's packets leave the source address out, because Apple silicon
    /// takes it apart from them. Here it is the first byte on the wire.
    static func question(_ control: Control) -> [UInt8] {
        [UInt8(BrightnessSupport.dataAddress)] + BrightnessSupport.readRequestPacket(code: control.rawValue)
    }

    static func setting(_ control: Control, _ value: UInt16) -> [UInt8] {
        [UInt8(BrightnessSupport.dataAddress)] + BrightnessSupport.writePacket(code: control.rawValue, value: value)
    }

    static func reading(_ reply: [UInt8], of control: Control) -> Answer {
        if let value = BrightnessSupport.parseReply(reply, code: control.rawValue) {
            return .value(current: value.current, maximum: value.maximum)
        }
        // A sound reply whose result byte is set is the monitor's own no.
        guard reply.count == BrightnessSupport.replyLength else { return .silent }
        var accepted = reply
        accepted[3] = 0
        accepted[accepted.count - 1] ^= reply[3]
        return BrightnessSupport.parseReply(accepted, code: control.rawValue) == nil ? .silent : .unsupported
    }

    /// A headset is a display too, and one of them spoils the identity it
    /// reports when it is sent DDC messages. Its maker's code is VLV.
    static func mayAsk(vendor: Int64?, product: Int64?) -> Bool {
        !(vendor == 0x5996 && product == 0x91A8)
    }

    /// Which interface each display is on, by display index. Only the exact
    /// registry path counts: two equal monitors differ in nothing else, and a
    /// guess would set the wrong one.
    static func assignment(displays: [(index: Int, identity: BrightnessSupport.DisplayIdentity)],
                           services: [BrightnessSupport.ServiceIdentity]) -> [Int: Int] {
        var assignment: [Int: Int] = [:]
        for display in displays where mayAsk(vendor: display.identity.vendorID, product: display.identity.productID) {
            guard let location = display.identity.ioDisplayLocation, !location.isEmpty else { continue }
            let matches = services.filter { $0.ioDisplayLocation == location }
            if matches.count == 1 { assignment[display.index] = matches[0].ordinal }
        }
        return assignment
    }
}

/// The one door to every monitor on this route. A card whose outputs were
/// spoken to at the same time, or without a pause, has been seen to hang, so
/// messages go one exchange at a time and 50 ms apart, whichever monitor they
/// are for.
final class FramebufferTraffic {
    static let shared = FramebufferTraffic()
    /// A transfer that takes this long keeps the pointer from moving. After
    /// one of those nothing more is sent until the app starts again.
    static let slowTransferMicroseconds: UInt64 = 500_000

    private let lock = NSLock()
    private var lastEnd: UInt64?
    private(set) var isStopped = false
    private let now: () -> UInt64
    /// Waits out the given microseconds.
    let pause: (UInt32) -> Void

    init(now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds / 1_000 },
         pause: @escaping (UInt32) -> Void = { usleep($0) }) {
        self.now = now
        self.pause = pause
    }

    func exchange(_ body: () -> FramebufferDDC.Answer?) -> FramebufferDDC.Answer? {
        lock.withLock {
            let wait = BrightnessSupport.ddcCommandDelay(nowMicroseconds: now(), lastCommandEndMicroseconds: lastEnd)
            if wait > 0 { pause(wait) }
            guard !isStopped else { return .gone }
            defer { lastEnd = now() }
            return body()
        }
    }

    /// One transfer, inside an exchange.
    func transfer(_ body: () -> IOReturn) -> IOReturn {
        guard !isStopped else { return kIOReturnNoDevice }
        let start = now()
        let result = body()
        if now() >= start + Self.slowTransferMicroseconds { isStopped = true }
        return result
    }
}

/// The interface of one output. There is no address to give: a bus can only
/// reach the monitor's control address, 0x6E to send and 0x6F to receive.
protocol FramebufferBus: AnyObject {
    func open() -> IOReturn
    func send(_ bytes: [UInt8]) -> IOReturn
    func receive(_ bytes: inout [UInt8], count: Int) -> IOReturn
    func close()
}

/// The driver's own interface, found new each time it is opened: a monitor
/// that was plugged in again has another one.
final class IOKitFramebufferBus: FramebufferBus {
    private let framebuffer: io_service_t
    private var connection: IOI2CConnectRef?

    /// Takes over the caller's reference.
    init(framebuffer: io_service_t) { self.framebuffer = framebuffer }

    deinit {
        close()
        IOObjectRelease(framebuffer)
    }

    func open() -> IOReturn {
        var interface = io_service_t(IO_OBJECT_NULL)
        let found = IOFBCopyI2CInterfaceForBus(framebuffer, 0, &interface)
        guard found == kIOReturnSuccess else { return found }
        guard interface != IO_OBJECT_NULL else { return kIOReturnNoDevice }
        defer { IOObjectRelease(interface) }
        return IOI2CInterfaceOpen(interface, 0, &connection)
    }

    func send(_ bytes: [UInt8]) -> IOReturn {
        var bytes = bytes
        return bytes.withUnsafeMutableBytes { buffer in
            var request = Self.request(sending: buffer.count, receiving: 0)
            request.sendBuffer = vm_address_t(bitPattern: buffer.baseAddress)
            return perform(&request)
        }
    }

    func receive(_ bytes: inout [UInt8], count: Int) -> IOReturn {
        bytes = [UInt8](repeating: 0, count: count)
        return bytes.withUnsafeMutableBytes { buffer in
            var request = Self.request(sending: 0, receiving: buffer.count)
            request.replyBuffer = vm_address_t(bitPattern: buffer.baseAddress)
            return perform(&request)
        }
    }

    func close() {
        if let connection { IOI2CInterfaceClose(connection, 0) }
        connection = nil
    }

    /// The driver reports its own errors in the request, while the call that
    /// carried it says all went well.
    private func perform(_ request: inout IOI2CRequest) -> IOReturn {
        guard let connection else { return kIOReturnNotOpen }
        let called = IOI2CSendRequest(connection, 0, &request)
        return called == kIOReturnSuccess ? request.result : called
    }

    /// A plain send or a plain read, never both. With both, or with a reply
    /// delay, the driver would wait for the monitor with the display locked.
    static func request(sending: Int, receiving: Int) -> IOI2CRequest {
        var request = IOI2CRequest()
        let simple = IOOptionBits(kIOI2CSimpleTransactionType), none = IOOptionBits(kIOI2CNoTransactionType)
        request.sendTransactionType = sending > 0 ? simple : none
        request.replyTransactionType = receiving > 0 ? simple : none
        if sending > 0 { request.sendAddress = 0x6E }
        if receiving > 0 { request.replyAddress = 0x6F }
        request.sendBytes = UInt32(sending)
        request.replyBytes = UInt32(receiving)
        request.minReplyDelay = 0
        return request
    }
}

// MARK: - Finding the monitors

extension FramebufferDDC {
    struct Monitor {
        let identity: BrightnessSupport.ServiceIdentity
        let registryEntryID: UInt64?
        let bus: any FramebufferBus
    }

    /// Whether this Mac's graphics publish framebuffers, which Apple silicon
    /// does not. DDC on such a Mac goes through them or not at all.
    static let framebuffersExist: Bool = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"))
        guard service != IO_OBJECT_NULL else { return false }
        IOObjectRelease(service)
        return true
    }()

    /// Whether one of them belongs to a Radeon. Other cards' drivers have not
    /// been tried, and their monitors stay on the dimmed picture.
    static let isOffered: Bool = {
        var found = false
        forEachFramebuffer { framebuffer in
            found = found || isRadeon(framebuffer)
            return false
        }
        return found
    }()

    /// The outputs with a monitor on them. Looks only at the registry.
    static func monitors() -> [Monitor] {
        var monitors: [Monitor] = []
        forEachFramebuffer { framebuffer in
            guard isRadeon(framebuffer), carriesSimpleMessages(framebuffer),
                  let location = displayPath(under: framebuffer) else { return false }
            var identity = BrightnessSupport.ServiceIdentity()
            identity.ioDisplayLocation = location
            identity.ordinal = monitors.count + 1
            var entryID: UInt64 = 0
            let hasID = IORegistryEntryGetRegistryEntryID(framebuffer, &entryID) == KERN_SUCCESS
            monitors.append(Monitor(identity: identity, registryEntryID: hasID ? entryID : nil,
                                    bus: IOKitFramebufferBus(framebuffer: framebuffer)))
            return true
        }
        return monitors
    }

    /// `body` answers whether it keeps the reference it was given.
    private static func forEachFramebuffer(_ body: (io_service_t) -> Bool) {
        var iterator = io_iterator_t()
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOFramebuffer"),
                                           &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        while case let framebuffer = IOIteratorNext(iterator), framebuffer != IO_OBJECT_NULL {
            if !body(framebuffer) { IOObjectRelease(framebuffer) }
        }
    }

    private static func isRadeon(_ framebuffer: io_service_t) -> Bool {
        let vendor = IORegistryEntrySearchCFProperty(
            framebuffer, kIOServicePlane, "vendor-id" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Data
        return vendor.map { $0.starts(with: [0x02, 0x10]) } ?? false
    }

    /// Read from the framebuffer, which follows the monitor plugged in now.
    /// The interface below it keeps what was true when the Mac started.
    private static func carriesSimpleMessages(_ framebuffer: io_service_t) -> Bool {
        let info = IORegistryEntryCreateCFProperty(framebuffer, kIOFBI2CInterfaceInfoKey as CFString,
                                                   kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]]
        let types = (info?.first?[kIOI2CTransactionTypesKey] as? NSNumber)?.uint32Value ?? 0
        return types & (1 << UInt32(kIOI2CSimpleTransactionType)) != 0
    }

    /// The registry path of the monitor on a framebuffer, which is what
    /// CoreGraphics gives as the display's location.
    private static func displayPath(under framebuffer: io_service_t) -> String? {
        var iterator = io_iterator_t()
        guard IORegistryEntryCreateIterator(framebuffer, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
            defer { IOObjectRelease(entry) }
            if IOObjectConformsTo(entry, "IODisplay") != 0 {
                return IORegistryEntryCopyPath(entry, kIOServicePlane)?.takeRetainedValue() as String?
            }
        }
        return nil
    }
}
