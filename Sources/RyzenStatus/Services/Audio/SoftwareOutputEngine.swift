// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import CoreAudio
import Foundation

/// Plays one output at the level chosen for it: a tap on everything the other
/// apps send to that output, which mutes them there, and a private aggregate
/// device that plays it back scaled. Nothing runs until something plays.
///
/// Left out of the tap: this app, which would hear itself, the apps an engine
/// of their own plays, and the daemons that play the whole system's sound.
@available(macOS 14.4, *)
final class SoftwareOutputEngine: SoftwareOutputPath {
    private let uid: String
    private let level: AtomicFloatBox
    private let io = MixerTapIO()
    /// Guards the tap, which a new list of processes can reach while the
    /// engine is let go.
    private let lock = NSLock()
    private var tap = AudioObjectID(0)
    private var description: CATapDescription?
    private var aggregate = AudioObjectID(0)
    private var ioProc: AudioDeviceIOProcID?
    private var configuration: MixerTapConfiguration?
    /// Raised when the tap would not take a new list of processes.
    private let staleList = AtomicFloatBox(0)

    var gain: Float {
        get { level.value }
        set { level.value = min(max(newValue, 0), 1) }
    }
    var callbacks: UInt64 { io.callbacks }
    var isWaiting: Bool { io.isWaiting }
    var requiresRebuild: Bool { staleList.value != 0 || configuration?.requiresRebuild ?? true }

    /// Any thread but the main one: the audio system can take its time.
    /// `onInvalidated` runs on a queue of its own when the output changed under
    /// the engine, which is silent from then on.
    init?(uid: String, gain: Float, onInvalidated: @escaping () -> Void) {
        self.uid = uid
        level = AtomicFloatBox(min(max(gain, 0), 1))
        guard let source = Self.source(of: uid), let own = Self.ownProcess() else { return nil }

        let claims = SoftwareOutputClaims.shared
        claims.setProcessors(SystemWideAudioProcessors.processorObjects(in: AppVolumeMixer.allAudioProcessObjects()))
        let left = claims.current
        // The Swift name of this initializer came with macOS 15, and an app that asks for it
        // does not open on macOS 14. The Objective-C one underneath is in both.
        let description = CATapDescription(__excludingProcesses: ([own] + left).map { NSNumber(value: $0) },
                                           andDeviceUID: uid, withStream: 0)
        // Muted for as long as the tap exists, and not only while it is read:
        // a break must be a silence, never the full level.
        description.muteBehavior = .muted
        description.isPrivate = true
        self.description = description
        var format = AudioStreamBasicDescription()
        guard AudioHardwareCreateProcessTap(description, &tap) == noErr, tap != 0,
              AppVolumeMixer.read(tap, kAudioTapPropertyFormat, &format),
              MixerTapFormat(format) == source.format else {
            stop()
            return nil
        }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "RyzenStatus Mixer",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: description.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
            kAudioAggregateDeviceTapAutoStartKey: true,
        ]
        // A list that changed since the tap was described is put right here.
        claims.follow(self, since: left) { [weak self] in self?.leaveOut([own] + $0, onFailure: onInvalidated) }
        guard AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate) == noErr, aggregate != 0,
              let sampleRate = TapGainEngine.nominalSampleRate(of: aggregate),
              let outputFormats = TapGainEngine.outputFormats(of: aggregate) else {
            stop()
            return nil
        }
        let outputChannels = AppVolumeMixer.outputStreamChannels(of: aggregate)
        guard outputChannels.reduce(0, +) == source.format.channels else {
            stop()
            return nil
        }
        let configuration = MixerTapConfiguration(tap: tap, aggregate: aggregate, objects: [], source: source,
                                                  format: source.format, sampleRate: sampleRate,
                                                  outputChannels: outputChannels, outputFormats: outputFormats,
                                                  onInvalidated: onInvalidated)
        self.configuration = configuration

        let level = self.level
        let io = self.io
        let ramp = SoftwareOutputRamp()
        let applied = MixerRender.AppliedGain()
        let channels = source.format.channels
        guard AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregate, nil, { now, input, _, output, _ in
            let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let outputs = UnsafeMutableAudioBufferListPointer(output)
            if io.beginCallback() {
                ramp.resume()
                applied.reset()
            }
            guard configuration.canRender,
                  let index = MixerRender.tapBufferIndex(in: inputs, tapChannels: channels) else {
                MixerRender.silence(outputs)
                ramp.reset()
                applied.reset()
                return
            }
            MixerRender.render(source: inputs[index], into: outputs,
                               gain: ramp.next(toward: level.value, hostTime: now.pointee.mHostTime),
                               rampingFrom: applied)
        }) == noErr else {
            ioProc = nil
            stop()
            return nil
        }
        guard configuration.start(), AudioDeviceStart(aggregate, ioProc) == noErr else {
            stop()
            return nil
        }
    }

    func rest(onFailure: @escaping () -> Void) {
        guard let ioProc, aggregate != 0 else { return }
        let aggregate = self.aggregate
        let uid = self.uid
        io.rest(unless: { !Self.playing(on: [uid]).isEmpty },
                stop: { AudioDeviceStop(aggregate, ioProc) },
                start: { AudioDeviceStart(aggregate, ioProc) == noErr },
                onFailure: onFailure)
    }

    /// The apps get their own sound back when the tap goes, which is last.
    func stop() {
        SoftwareOutputClaims.shared.unfollow(self)
        let tap = lock.withLock {
            defer { self.tap = 0 }
            return self.tap
        }
        let (aggregate, ioProc) = (self.aggregate, self.ioProc)
        guard tap != 0 || aggregate != 0 else { return }
        self.aggregate = 0
        self.ioProc = nil
        configuration?.stop()
        io.markStopped()
        TapGainEngine.teardownQueue.addOperation { [io] in
            io.finish()
            if let ioProc, aggregate != 0 {
                AudioDeviceStop(aggregate, ioProc)
                AudioDeviceDestroyIOProcID(aggregate, ioProc)
            }
            if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate) }
            if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
        }
    }

    deinit { stop() }

    /// Changes who the tap leaves out while it plays. A tap that will not have
    /// it is replaced, and is silent until then.
    private func leaveOut(_ objects: [AudioObjectID], onFailure: () -> Void) {
        let tap = lock.withLock { self.tap }
        guard let description, tap != 0 else { return }
        description.processes = objects
        var address = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyDescription,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = description
        let status = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0)
        }
        // A tap that stop() took in the meantime refuses too, and there is
        // nothing left to replace.
        guard status != noErr, lock.withLock({ self.tap == tap }) else { return }
        staleList.value = 1
        onFailure()
    }

    /// The one stream of the output, when it carries samples that can be
    /// scaled as they are.
    private static func source(of uid: String) -> MixerTapConfiguration.Source? {
        guard let device = AppVolumeMixer.deviceID(forUID: uid) else { return nil }
        let streams = AppVolumeMixer.outputStreams(device)
        guard streams.count == 1, let stream = streams.first else { return nil }
        var format = AudioStreamBasicDescription()
        guard AppVolumeMixer.read(stream, kAudioStreamPropertyVirtualFormat, &format),
              let format = MixerTapFormat(format) else { return nil }
        return MixerTapConfiguration.Source(device: device, stream: stream, format: format)
    }

    private static func ownProcess() -> AudioObjectID? {
        var pid = ProcessInfo.processInfo.processIdentifier
        var object = AudioObjectID(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &pid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                       UInt32(MemoryLayout<pid_t>.size), $0, &size, &object)
        }
        return status == noErr && object != 0 ? object : nil
    }

    /// Which of these outputs something its engine hears is playing on right now.
    static func playing(on uids: Set<String>) -> Set<String> {
        guard !uids.isEmpty else { return [] }
        let devices = Dictionary(uids.compactMap { uid in AppVolumeMixer.deviceID(forUID: uid).map { ($0, uid) } },
                                 uniquingKeysWith: { first, _ in first })
        let left = Set(SoftwareOutputClaims.shared.current + [ownProcess() ?? 0])
        var playing: Set<String> = []
        for object in AppVolumeMixer.allAudioProcessObjects()
        where !left.contains(object) && AppVolumeMixer.isPlaying([object]) {
            for device in AppVolumeMixer.objectList(object, kAudioProcessPropertyDevices,
                                                    scope: kAudioObjectPropertyScopeOutput) {
                if let uid = devices[device] { playing.insert(uid) }
            }
        }
        return playing
    }
}

/// The System Audio Recording permission. A tap without it is not refused, it
/// hears silence, and one that mutes its output would leave the Mac without a
/// sound; so this is asked before. macOS has no public call for it.
enum AudioCapturePermission {
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int32
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let service = "kTCCServiceAudioCapture" as CFString
    private static let framework = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY)

    /// Never asks. Without the call there is nothing to go by, and the tap is
    /// tried, as the app volumes do.
    static func state() -> SoftwareOutputVolume.Permission {
        guard let framework, let symbol = dlsym(framework, "TCCAccessPreflight") else { return .granted }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows macOS's own question, and answers on the main thread.
    static func ask(_ done: @escaping (Bool) -> Void) {
        guard let framework, let symbol = dlsym(framework, "TCCAccessRequest") else { return done(true) }
        unsafeBitCast(symbol, to: Request.self)(service, nil) { granted in
            DispatchQueue.main.async { done(granted) }
        }
    }
}
