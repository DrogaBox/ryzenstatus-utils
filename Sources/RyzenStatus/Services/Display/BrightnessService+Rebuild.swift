// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import AppKit
import CoreAudio
import IOKit.graphics
import ObjectiveC.runtime

/// Finding out what each display can do. On the work queue.
extension BrightnessService {
    func rebuild(generation: Int, previousDisplays: [BrightnessDisplay],
                         screenNames: [CGDirectDisplayID: String]) {
        confirmedZeroUnmutes = confirmedZeroUnmutes.filter { Self.speakerEndpointIsConnected($0.value.entryID) }
        ignoredNativeMutes = ignoredNativeMutes.filter { Self.speakerEndpointIsConnected($0.value.entryID) }
        observedNativeUnmutes = observedNativeUnmutes.filter { Self.speakerEndpointIsConnected($0.value.entryID) }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &count)
        let onlineIDs = Array(ids.prefix(Int(count)))
        let fingerprints = Dictionary(uniqueKeysWithValues: onlineIDs.compactMap { id in
            Self.restorationDisplayFingerprint(id).map { (id, $0) }
        })

        let seenTopology = Set(onlineIDs)
        let topology = Self.topology(online: seenTopology)
        let activeTopology = topology.active
        var built: [BrightnessDisplay] = []
        var newRoutes: [CGDirectDisplayID: Route] = [:]
        var ddcCandidates: [(index: Int, identity: BrightnessSupport.DisplayIdentity)] = []
        let probesAudio = wantsMonitorVolume
        var externalDisplays: [(index: Int, identity: BrightnessSupport.DisplayIdentity, isVirtual: Bool)] = []
        var newAudioRoutes: [CGDirectDisplayID: AudioRoute] = [:]
        var externalNames: [(id: UInt32, name: String)] = []
        var virtualIndices = Set<Int>()
        var virtualIDs = Set<CGDirectDisplayID>()
        var systemResponses: [CGDirectDisplayID: Bool] = [:]

        for id in onlineIDs {
            let info = Self.displayInfoDictionary(id)
            let isVirtual = info?["kCGDisplayIsVirtualDevice"] as? Bool ?? false
            // Read before the guard below, so the snapshot the panel decides
            // from covers every online display, exactly like the live reading
            // it replaces.
            if isVirtual { virtualIDs.insert(id) }
            let isActive = activeTopology.contains(id)
            // A display mirroring another keeps its own row, unlike AirPlay
            // ones: the picture is shared, the backlight is not. Skipping
            // mirrors took a MacBook panel mirroring a monitor off every
            // Displays surface.
            let routeSearch = BrightnessSupport.routeSearch(
                isVirtual: isVirtual,
                isAirPlay: info?["kCGDisplayIsAirPlay"] as? Bool ?? false,
                isActive: isActive)
            if routeSearch == .unlisted { continue }
            let isBuiltIn = CGDisplayIsBuiltin(id) != 0
            let name = Self.displayName(id, info: info, screenNames: screenNames)
            let externalIdentity = isBuiltIn ? nil : Self.displayIdentity(id, info: info)
            if let externalIdentity {
                externalDisplays.append((built.count, externalIdentity, isVirtual))
                // A virtual display has no monitor speaker for its name to
                // route volume keys to.
                if probesAudio, !isVirtual { externalNames.append((id, name)) }
            }

            if !isActive {
                stateLock.lock()
                let level = rememberedLevel(for: id) ?? 1.0
                stateLock.unlock()
                built.append(BrightnessDisplay(id: id, name: name, isBuiltIn: isBuiltIn,
                                               method: nil, isActive: false,
                                               brightness: level, readable: false))
                continue
            }

            // A panel that is asleep answers a reading it cannot honour, and
            // it has been measured answering zero for a display sitting at a
            // third of its range. Taking that as the truth is what leaves a
            // later key press stepping up from nothing.
            let asleep = CGDisplayIsAsleep(id) != 0
            var level: Float = -1
            if let read = BrightnessBridge.getBrightness,
               read(id, &level) == 0, level >= 0, level <= 1 {
                // The system pipeline answers for this display (built-in
                // panel or an Apple external display). A reading taken while
                // the panel sleeps is kept out of the remembered level: it
                // has been measured answering zero for a display sitting at a
                // third of its range, and a later key press would step up
                // from that nothing.
                stateLock.lock()
                let remembered = rememberedLevel(for: id)
                stateLock.unlock()
                let trusted = asleep ? (remembered ?? Double(level)) : Double(level)
                built.append(BrightnessDisplay(id: id, name: name, isBuiltIn: isBuiltIn,
                                               method: .system, isActive: true,
                                               brightness: trusted, readable: !asleep))
                newRoutes[id] = Route(method: .system, service: nil, maximum: 100,
                                      chipAddress: BrightnessSupport.chipAddress)
                if !isBuiltIn { systemResponses[id] = true }
                if !asleep {
                    stateLock.lock()
                    levelKnownAt[id] = Date()
                    stateLock.unlock()
                }
                continue
            }
            guard let externalIdentity else { continue }
            if routeSearch == .systemThenSoftware {
                virtualIndices.insert(built.count)
                // Placeholder; the software pass below fills brightness.
                built.append(BrightnessDisplay(id: id, name: name, isBuiltIn: false,
                                               method: .software, isActive: true,
                                               brightness: 1, readable: false,
                                               isVirtual: true))
                continue
            }
            systemResponses[id] = false
            ddcCandidates.append((built.count, externalIdentity))
            // Placeholder; the DDC pass below fills brightness and route.
            built.append(BrightnessDisplay(id: id, name: name, isBuiltIn: false,
                                           method: .ddc, isActive: true,
                                           brightness: 0.5, readable: false))
        }

        let drawableIDs = BrightnessSupport.drawableDisplayIDs(
            onlineDisplayIDs: seenTopology, activeDisplayIDs: activeTopology,
            virtualDisplayIDs: virtualIDs)

        stateLock.lock()
        let disabledSnapshots = managedDisabledDisplays
        // Still the previous rebuild's set at this point: what was not in it
        // just arrived, or returned from a connection gap.
        let previousTopology = knownTopology
        let topologyChanged = seenTopology != knownTopology
            || activeTopology != knownActiveTopology
            || topology.mirrorSources != knownMirrorSources
        let discoveryIsCurrent = generation == rebuildGeneration
        let canPublishDiscovery = discoveryIsCurrent && topologyChanged
        if discoveryIsCurrent {
            if topologyChanged {
                invalidateSpeakerRoutes()
                recheckedWriteOnlyPaths = []
                ddcRetryAttempts = [:]
                serviceDiscoveryRetries = .init()
                silentMonitors = []
                monitorsWithoutContrast = []
            }
            // The power control only becomes safe when it sees the new active
            // set. Brightness routes remain untouched until probing finishes.
            recordDiscoveredTopology(online: seenTopology, active: activeTopology,
                                     mirrorSources: topology.mirrorSources,
                                     fingerprints: fingerprints)
        }
        stateLock.unlock()

        let offline = disabledSnapshots.filter { !seenTopology.contains($0.key) }
        built.append(contentsOf: offline.values)
        let nameKeys = BrightnessSupport.renameableDisplays(
            fingerprints, offline: offline.compactMapValues(\.restorationFingerprint))

        if canPublishDiscovery {
            let previousByID = Dictionary(uniqueKeysWithValues: previousDisplays.map { ($0.id, $0) })
            let discovered = built.map { display -> BrightnessDisplay in
                guard display.isActive,
                      let previous = previousByID[display.id], previous.isActive else {
                    var pending = display
                    if pending.isActive { pending.method = nil }
                    return pending
                }
                return BrightnessDisplay(id: display.id, name: display.name,
                                         isBuiltIn: display.isBuiltIn,
                                         method: previous.method, isActive: true,
                                         brightness: previous.brightness,
                                         readable: previous.readable,
                                         canChooseDimming: previous.canChooseDimming,
                                         isVirtual: display.isVirtual,
                                         contrast: previous.contrast)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running, generation == self.rebuildGeneration else { return }
                self.publishDisplayNames(discovered, keys: nameKeys)
                if self.drawableDisplays != drawableIDs { self.drawableDisplays = drawableIDs }
            }
        }

        // DDC pass: walk the IORegistry once, score services against the
        // remaining displays and read each matched monitor's brightness.
        // Whatever ends up without a live DDC channel falls back to gamma
        // dimming, so every real display keeps a working slider.
        let speakerCandidates = probesAudio ? externalDisplays : []
        // A Mac whose graphics publish framebuffers has none of those services,
        // so the walk is for the others. Its monitors are looked for only once
        // someone asked for that.
        let framebuffers = FramebufferDDC.framebuffersExist
        let findsServices = framebuffers ? FramebufferDDC.isOffered && Self.controlsMonitors : BrightnessBridge.ddcAvailable
        let services: [ExternalService]
        if framebuffers {
            services = findsServices && !ddcCandidates.isEmpty ? Self.framebufferServices() : []
        } else {
            services = findsServices && (!ddcCandidates.isEmpty || speakerCandidates.contains { !$0.isVirtual })
                ? Self.externalServices() : []
        }
        var softwareIndices = Set(ddcCandidates.map(\.index)).union(virtualIndices)
        var forcedSoftwareIDs = Set<CGDirectDisplayID>()
        var extendedDimmingIDs = Set<CGDirectDisplayID>()
        var softwarePathKeys: [CGDirectDisplayID: String] = [:]
        var retryDelay: TimeInterval?
        // Candidates the pass found no service for. Without a note here they
        // fall to software dimming silently, which hid why one launch never
        // probed a monitor that answered on every launch after it.
        var unserved = services.isEmpty ? ddcCandidates : []
        if !ddcCandidates.isEmpty, !services.isEmpty {
            let assignment = framebuffers
                ? FramebufferDDC.assignment(displays: ddcCandidates, services: services.map(\.identity))
                : BrightnessSupport.brightnessServices(
                    displays: externalDisplays.filter { !$0.isVirtual }.map { ($0.index, $0.identity) },
                    candidates: Set(ddcCandidates.map(\.index)),
                    services: services.map(\.identity))
            for candidate in ddcCandidates {
                guard let ordinal = assignment[candidate.index],
                      let matched = services.first(where: { $0.identity.ordinal == ordinal }) else {
                    unserved.append(candidate)
                    continue
                }
                let id = built[candidate.index].id
                serviceDiscoveryRetries.found(id)
                let ioDisplayLocation = candidate.identity.ioDisplayLocation.flatMap {
                    $0.isEmpty ? nil : $0
                } ?? matched.identity.ioDisplayLocation
                let pathKey = BrightnessSupport.ddcPathKey(
                    displayFingerprint: Self.displayFingerprint(id),
                    ioDisplayLocation: ioDisplayLocation)
                if let pathKey, forcedSoftwarePaths().contains(pathKey) {
                    // Chosen by hand: leave the display in `softwareIndices`
                    // so it takes the gamma route below, and do not spend a
                    // probe on a channel whose answer was already rejected.
                    forcedSoftwareIDs.insert(id)
                    softwarePathKeys[id] = pathKey
                    continue
                }
                let writeOnlyPaths = writeOnlyDDCPaths()
                let rememberedWriteOnly = !BrightnessSupport.shouldProbeLuminance(
                    pathKey: pathKey, writeOnlyPaths: writeOnlyPaths,
                    probesAudio: probesAudio, recheckedPaths: recheckedWriteOnlyPaths)
                let probe: DDCProbe
                if framebuffers, let pathKey, silentMonitors.contains(pathKey) {
                    probe = .unavailable(retries: false)
                } else if rememberedWriteOnly {
                    probe = .writeOnly
                    Self.log.log("ddc cached display \(id): writeOnly")
                } else {
                    if let pathKey, writeOnlyPaths.contains(pathKey) {
                        recheckedWriteOnlyPaths.insert(pathKey)
                    }
                    probe = ddcProbe(BrightnessSupport.luminanceCode, for: id, service: matched.service,
                                     chip: matched.chipAddress, classifyingChannel: true)
                    Self.log.log("ddc probe display \(id): \(String(describing: probe), privacy: .public)")
                }
                let keepDim = stateLock.withLock {
                    BrightnessSupport.keepsSoftwareDimOnDiscovery(
                        previouslySoftware: routes[id]?.method == .software,
                        dimmed: dimmedDisplays.contains(id) && gammaBaselines[id]?.fingerprint == Self.displayFingerprint(id),
                        pending: pendingLevels[id]?.value)
                }
                if keepDim, probe != .dead, !probe.isUnavailable {
                    // Keep the current picture and expose the existing switch
                    // back to hardware now that the transport is available.
                    forcedSoftwareIDs.insert(id)
                    softwarePathKeys[id] = pathKey
                    continue
                }
                switch probe {
                case .replied(let current, let maximum):
                    forgetWriteOnlyDDCPath(pathKey)
                    if let pathKey {
                        ddcRepliedPaths.insert(pathKey)
                        ddcRetryAttempts[pathKey] = nil
                    }
                    let ceiling = BrightnessSupport.sanitizedMaximum(maximum)
                    let hardware = BrightnessSupport.normalized(current: current, maximum: ceiling)
                    let wantsExtendedDimming = pathKey.map {
                        extendedDimmingPaths().contains($0)
                    } ?? false
                    if wantsExtendedDimming { extendedDimmingIDs.insert(id) }
                    if wantsExtendedDimming { captureGammaBaselineIfNeeded(id) }
                    let extendsDimming = wantsExtendedDimming
                        && gammaBaselines[id]?.fingerprint == Self.displayFingerprint(id)
                    stateLock.lock()
                    let remembered = rememberedLevel(for: id)
                    stateLock.unlock()
                    var level = extendsDimming
                        ? BrightnessSupport.extendedDimmingLevel(
                            hardware: hardware, remembered: remembered,
                            pictureDimmed: dimmedDisplays.contains(id))
                        : hardware
                    if extendsDimming {
                        if !previousTopology.contains(id) {
                            level = BrightnessSupport.reconnectedDimLevel(level)
                        }
                        let picture = BrightnessSupport.extendedDimmingComponents(for: level).picture
                        if picture < 0.999 || dimmedDisplays.contains(id) {
                            _ = applySoftwareDim(id, value: picture)
                        }
                    }
                    built[candidate.index] = BrightnessDisplay(
                        id: id, name: built[candidate.index].name, isBuiltIn: false,
                        method: .ddc, isActive: true, brightness: level,
                        readable: true, canChooseDimming: pathKey != nil)
                    let contrast = monitorContrast(matched.service, path: pathKey)
                    built[candidate.index].contrast = contrast?.level
                    newRoutes[id] = Route(method: .ddc, service: matched.service,
                                          maximum: ceiling, ddcReadable: true,
                                          ddcPathKey: pathKey, extendedDimming: extendsDimming,
                                          lastDDCValue: current, chipAddress: matched.chipAddress,
                                          contrastMaximum: contrast?.maximum)
                    stateLock.lock()
                    levelKnownAt[id] = Date()
                    stateLock.unlock()
                    softwareIndices.remove(candidate.index)
                case .writeOnly:
                    if let pathKey, extendedDimmingPaths().contains(pathKey) {
                        extendedDimmingIDs.insert(id)
                    }
                    rememberWriteOnlyDDCPath(pathKey)
                    if !rememberedWriteOnly, let pathKey {
                        let attempt = (ddcRetryAttempts[pathKey] ?? 0) + 1
                        if let delay = BrightnessSupport.ddcRetryDelay(
                            attempt: attempt, probesAudio: probesAudio,
                            repliedThisSession: ddcRepliedPaths.contains(pathKey)) {
                            ddcRetryAttempts[pathKey] = attempt
                            recheckedWriteOnlyPaths.remove(pathKey)
                            retryDelay = min(retryDelay ?? delay, delay)
                            Self.log.log("ddc retry display \(id) attempt \(attempt) in \(delay)s")
                        }
                    }
                    // Reads fail on some monitors whose writes still work:
                    // keep the slider, seeded from this session's last value.
                    stateLock.lock()
                    let remembered = rememberedLevel(for: id) ?? 0.5
                    let seed = routes[id]?.extendedDimming == true
                        ? BrightnessSupport.extendedDimmingComponents(for: remembered).hardware
                        : remembered
                    stateLock.unlock()
                    built[candidate.index] = BrightnessDisplay(
                        id: id, name: built[candidate.index].name, isBuiltIn: false,
                        method: .ddc, isActive: true, brightness: seed,
                        readable: false, canChooseDimming: pathKey != nil)
                    newRoutes[id] = Route(method: .ddc, service: matched.service,
                                          maximum: 100, ddcPathKey: pathKey,
                                          chipAddress: matched.chipAddress)
                    softwareIndices.remove(candidate.index)
                case .dead:
                    forgetWriteOnlyDDCPath(pathKey)
                    // The channel rejects every write (typically an HDMI
                    // conversion in the path): dim in the video pipeline
                    // instead, which works on any connection.
                    break
                case .unavailable(let retries):
                    // Nothing is known about this monitor, so nothing is
                    // remembered as if it were: the picture is dimmed, and a
                    // monitor that was only busy or off is asked again.
                    guard let pathKey else { break }
                    guard retries else { silentMonitors.insert(pathKey); break }
                    let attempt = ddcRetryAttempts[pathKey] ?? 0
                    guard BrightnessSupport.ddcRetryDelays.indices.contains(attempt) else { break }
                    ddcRetryAttempts[pathKey] = attempt + 1
                    let delay = BrightnessSupport.ddcRetryDelays[attempt]
                    retryDelay = min(retryDelay ?? delay, delay)
                }
            }
        }
        if findsServices, !unserved.isEmpty {
            let ordinals = services.map { String($0.identity.ordinal) }.joined(separator: ",")
            for candidate in unserved {
                let id = built[candidate.index].id
                let delay = serviceDiscoveryRetries.missing(id, now: ProcessInfo.processInfo.systemUptime)
                if let delay { retryDelay = min(retryDelay ?? delay, delay) }
                let retry = delay.map { "retry in \($0)s" } ?? "no retry left"
                Self.log.log("ddc no service for display \(id): \(services.count) external service(s) [\(ordinals, privacy: .public)], \(ddcCandidates.count) candidate(s); \(retry, privacy: .public)")
            }
        }

        // Software route for everything left over: capture the display's
        // clean gamma curve and put back a dim this app applied itself
        // (reconfigurations and wake reset gamma behind our back).
        // A display that drops off for a moment, which is what a hub
        // renegotiating or a cable settling looks like, comes back needing
        // the same untouched curve it had before. Forgetting it here is what
        // would force a fresh reading from a screen that is still dimmed, so
        // curves are kept across the gap and only trimmed once far more have
        // piled up than any desk has monitors.
        if gammaBaselines.count > Self.rememberedGammaBaselines {
            gammaBaselines = gammaBaselines.filter { seenTopology.contains($0.key) }
        }
        for index in softwareIndices.sorted() {
            let id = built[index].id
            stateLock.lock()
            let remembered = rememberedLevel(for: id)
            let previousExtended = routes[id]?.extendedDimming == true
            let softwareLevel = previousExtended
                ? remembered.map { BrightnessSupport.extendedDimmingComponents(for: $0).picture }
                : remembered
            var value = BrightnessSupport.softwareDimToRestore(
                remembered: softwareLevel,
                appliedByApp: dimmedDisplays.contains(id))
            stateLock.unlock()
            captureGammaBaselineIfNeeded(id)
            guard gammaBaselines[id] != nil else { continue }
            // A display that was not here a moment ago may have been
            // replugged precisely to recover a black picture, so the saved
            // dim returns floored to a visible level.
            if !previousTopology.contains(id) {
                let floored = BrightnessSupport.reconnectedDimLevel(value)
                if floored != value {
                    Self.log.log("display \(id) returned dimmed to \(value); raising to \(floored)")
                    value = floored
                }
            }
            built[index] = BrightnessDisplay(
                id: id, name: built[index].name, isBuiltIn: false,
                method: .software, isActive: true, brightness: value, readable: true,
                canChooseDimming: softwarePathKeys[id] != nil, isVirtual: built[index].isVirtual)
            newRoutes[id] = Route(method: .software, service: nil, maximum: 100,
                                  ddcPathKey: softwarePathKeys[id],
                                  chipAddress: BrightnessSupport.chipAddress)
            if value < 0.999 || dimmedDisplays.contains(id) {
                _ = applySoftwareDim(id, value: value)
            }
        }
        // Speaker and luminance controls are independent VCP codes. Use the
        // same registry snapshot and paced queue for every brightness route.
        // Framebuffers carry brightness and contrast and nothing else.
        let speakerAssignment = BrightnessSupport.speakerServices(
            displays: speakerCandidates, services: framebuffers ? [] : services.map(\.identity))
        for candidate in speakerCandidates {
            let id = built[candidate.index].id
            guard built[candidate.index].isActive, CGDisplayIsAsleep(id) == 0,
                  let ordinal = speakerAssignment[candidate.index],
                  let matched = services.first(where: { $0.identity.ordinal == ordinal }),
                  let fingerprint = fingerprints[id],
                  let path = BrightnessSupport.ddcPathKey(displayFingerprint: fingerprint,
                                                          ioDisplayLocation: matched.identity.ioDisplayLocation) else { continue }
            let speakerKey = "audio:" + path
            guard let probed = probeAudio(for: id, service: matched.service, chip: matched.chipAddress,
                                          path: path, registryEntryID: matched.registryEntryID,
                                          names: externalNames) else {
                let attempt = (ddcRetryAttempts[speakerKey] ?? 0) + 1
                if let delay = BrightnessSupport.ddcRetryDelay(attempt: attempt, probesAudio: probesAudio,
                                                              repliedThisSession: ddcRepliedPaths.contains(speakerKey)) {
                    ddcRetryAttempts[speakerKey] = attempt
                    retryDelay = min(retryDelay ?? delay, delay)
                }
                continue
            }
            ddcRepliedPaths.insert(speakerKey)
            ddcRetryAttempts[speakerKey] = nil
            built[candidate.index].audio = probed.state
            newAudioRoutes[id] = AudioRoute(path: path, fingerprint: fingerprint, service: matched.service,
                                           registryEntryID: matched.registryEntryID, chipAddress: matched.chipAddress,
                                           hasNativeMute: probed.hasNativeMute,
                                           unmutesLeavingZero: probed.unmutesLeavingZero,
                                           blind: probed.blind, muteVersion: probed.muteVersion)
        }

        // A DDC or system route owns the picture again. A gamma curve left
        // from an earlier extended route would otherwise keep it dark.
        for id in Array(dimmedDisplays) where newRoutes[id]?.method != .software
            && newRoutes[id]?.extendedDimming != true {
            _ = applySoftwareDim(id, value: 1)
        }
        var resolved: [BrightnessDisplay] = []
        var supportsBrightnessOSD = false
        let stale: Bool
        stateLock.lock()
        stale = generation != rebuildGeneration
        if !stale {
            resolved = built.compactMap { display -> BrightnessDisplay? in
                if !display.isActive || newRoutes[display.id] != nil { return display }
                // Even without a brightness route, an active physical display is
                // useful in the generalized Displays surface when it can be
                // switched on or off.
                guard BrightnessSupport.keepsRowWithoutBrightness(
                    isVirtual: display.isVirtual, hasSpeaker: display.audio != nil,
                    canSwitchPower: DisplayConfigurationBridge.configureEnabled != nil) else { return nil }
                var display = display
                display.method = nil
                return display
            }
            for index in resolved.indices {
                let id = resolved[index].id
                resolved[index].brightness = BrightnessSupport.brightnessAfterRebuild(
                    probed: resolved[index].brightness,
                    pending: pendingLevels[id]?.value)
                resolved[index].contrast = resolved[index].contrast.map {
                    BrightnessSupport.brightnessAfterRebuild(probed: $0, pending: pendingContrast[id])
                }
            }
            supportsBrightnessOSD = resolved.contains { display in
                guard display.isActive, newRoutes[display.id] != nil else { return false }
                switch display.method {
                case .system:
                    return BrightnessBridge.setBrightness != nil
                case .ddc, .software:
                    return true
                case nil:
                    return false
                }
            }
            routes = newRoutes
            audioRoutes = newAudioRoutes
            audioDisplayNames = externalNames
            let connectedPaths = Set(newAudioRoutes.values.map(\.path))
            speakerLevelRevisions = speakerLevelRevisions.filter { connectedPaths.contains($0.key) }
            pendingSpeakerUnmutes = pendingSpeakerUnmutes.filter { connectedPaths.contains($0.key) }
            scannedAudio = probesAudio
            audioScanQueued = nil
            recordDiscoveredTopology(online: seenTopology, active: activeTopology,
                                     mirrorSources: topology.mirrorSources,
                                     fingerprints: fingerprints)
            rebuildingTopology = nil
            for display in resolved where display.method != nil {
                lastApplied[display.id] = RememberedLevel(
                    value: display.brightness,
                    fingerprint: Self.displayFingerprint(display.id))
            }
        }
        stateLock.unlock()
        guard !stale else { return }
        for display in resolved where display.isActive {
            let route = display.method.map { String(describing: $0) } ?? "none"
            Self.log.log("display \(display.id) [\(Self.displayFingerprint(display.id), privacy: .public)] route \(route, privacy: .public) level \(display.brightness)")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.acceptRebuildForPublication(
                generation: generation, online: seenTopology, fingerprints: fingerprints,
                systemResponses: systemResponses, ddcRetryDelay: retryDelay) else { return }
            if !self.wantsMonitorVolume {
                for index in resolved.indices { resolved[index].audio = nil }
            }
            self.publishDisplayNames(resolved, keys: nameKeys)
            if self.softwareDimmingPreferred != forcedSoftwareIDs {
                self.softwareDimmingPreferred = forcedSoftwareIDs
            }
            if self.extendedDimmingPreferred != extendedDimmingIDs {
                self.extendedDimmingPreferred = extendedDimmingIDs
            }
            if self.drawableDisplays != drawableIDs { self.drawableDisplays = drawableIDs }
            if self.brightnessOSDSupported != supportsBrightnessOSD {
                self.brightnessOSDSupported = supportsBrightnessOSD
            }
            self.refreshKeyboardLight()
            AppVolumeMixer.shared.refreshMonitorOutput()
            self.syncKeyTap()
        }
    }

    /// Commit retry state with the same generation that publishes the routes, on main.
    private func acceptRebuildForPublication(generation: Int, online: Set<CGDirectDisplayID>,
                                             fingerprints: [CGDirectDisplayID: String],
                                             systemResponses: [CGDirectDisplayID: Bool],
                                             ddcRetryDelay: TimeInterval?,
                                             now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard running, generation == rebuildGeneration else { return false }
        let systemDelay = systemRouteRechecks.record(online: online, fingerprints: fingerprints,
                                                     responses: systemResponses, now: now)
        if let delay = [ddcRetryDelay, systemDelay].compactMap({ $0 }).min() {
            scheduleDDCRetry(after: delay)
        }
        return true
    }
}
