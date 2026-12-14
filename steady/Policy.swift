import CoreAudio
import Foundation

// Audio client metadata only. No sample buffers, process lists or names leave this module.
struct AudioClient: Equatable, Sendable {
    let id: UInt32
    let pid: Int32
    let bundle: String
    let input: Bool
    let output: Bool
    let inputDevices: [UInt32]
    let outputDevices: [UInt32]

    var usesInput: Bool { input || !inputDevices.isEmpty }
    var family: String {
        if bundle.hasPrefix("com.apple.webkit.") || bundle.hasPrefix("com.apple.safari") {
            return "com.apple.safari"
        }
        // Chromium audio processes and their UI process can have different HAL IDs.
        for base in ["com.google.chrome", "org.chromium.chromium", "com.microsoft.edgemac",
                     "com.brave.browser", "org.mozilla.firefox", "com.operasoftware.opera",
                     "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.apple.avconferenced",
                     "com.microsoft.teams", "us.zoom", "com.cisco.webex"] where bundle.hasPrefix(base) {
            return base
        }
        for suffix in [".helper", ".renderer", ".plugin", ".webcontent", ".gpu", ".xpc."] {
            if let range = bundle.range(of: suffix) { return String(bundle[..<range.lowerBound]) }
        }
        return bundle
    }

    var appleCall: Bool { Self.isAppleCall(bundle) }
    var nativeCall: Bool { Self.isNativeCall(bundle) }
    static func isAppleCall(_ bundle: String) -> Bool {
        bundle == "phone" || ["avconferenc", "facetime", "incallservice", "com.apple.phone", "com.apple.mobilephone",
         "callservices", "telephony", "callkit", "voip",
         "com.apple.telephonyutilities", "com.apple.callservicesd", "com.apple.callkit",
         "com.apple.conversationkit"].contains(where: bundle.contains)
    }
    static func isNativeCall(_ bundle: String) -> Bool {
        ["us.zoom", "zoom.us", "zoomopener", "com.microsoft.teams", "msteams", "com.cisco.webex",
         "webex", "teamspeak", "whatsapp", "discord", "telegram", "org.whispersystems.signal",
         "com.skype", "slackmacgap", "huddle", "com.apple.messages", "com.apple.ichat",
         "googlemeet", "google.meet", "com.facebook.messenger", "ringcentral", "gotomeeting",
         "com.apple.shareplay", "vonage", "linphone", "jitsi", "weixin", "wechat",
         "viber", "com.apple.relaycall", "com.apple.callservices"].contains(where: bundle.contains)
    }
    var systemAudio: Bool {
        ["coreaudio", "audiomxd", "audiomixer", "audiocapture", "audiodevice", "audiohal",
         "voiceover", "voicememos", "audiorecord", "continuitycapture",
         "screencapture", "screenrecord", "replaykit", "broadcast", "airplay", "system-audio",
         "com.apple.controlcenter", "com.apple.systemuiserver", "com.apple.siri",
         "com.apple.assistant", "com.apple.speech", "com.apple.audio.", "com.apple.accessibility",
         "com.apple.sharingd", "com.apple.screensharing", "com.apple.talkd",
         "com.apple.voicetrigger", "com.apple.voiceover", "com.apple.audioaccessory",
         "com.apple.mediaremoted", "com.apple.quicktimeplayerx.screen", "obsproject.obs",
         "loopback", "blackhole", "audiohijack", "steadyaudio", "steady-audio"].contains(where: bundle.contains)
    }
}

struct RoutePlan: Equatable, Sendable {
    struct Source: Hashable, Sendable {
        let id: UInt32
        let pid: Int32
        let bundle: String
    }
    let output: UInt32
    let sources: [Source]

    func remainsSafe(in other: RoutePlan) -> Bool {
        output == other.output && Set(sources).isSubset(of: Set(other.sources))
    }
}

struct AudioSnapshot: Sendable {
    let call: Bool
    let plan: RoutePlan
    let watchedIDs: Set<UInt32>
    let supported: Bool
}

enum MediaPolicy {
    static func evaluate(_ clients: [AudioClient], output: UInt32, supported: Bool,
                         ownPID: Int32, ownBundle: String, eligible: (UInt32, UInt32) -> Bool) -> AudioSnapshot {
        let valid = clients.filter { $0.id > 0 && $0.pid > 1 && $0.pid != ownPID
            && !$0.bundle.isEmpty && $0.bundle != ownBundle && !$0.bundle.hasPrefix(ownBundle + ".") }
        let inputFamilies = Set(valid.filter(\.usesInput).map(\.family))
        let inputPIDs = Set(valid.filter(\.usesInput).map(\.pid))
        let liveMicFamilies = Set(valid.filter(\.input).map(\.family))
        let playingPIDs = Set(valid.filter(\.output).map(\.pid))
        let blockedPIDs = Set(valid.filter {
            playingPIDs.contains($0.pid) && ($0.appleCall || $0.nativeCall || $0.systemAudio)
        }.map(\.pid))
        let call = valid.contains { client in
            guard output > 0, client.output, client.outputDevices.contains(output) else { return false }
            if client.appleCall && (client.bundle.contains("avconferenced") || client.input) { return true }
            return (client.appleCall || client.nativeCall) && liveMicFamilies.contains(client.family)
        }
        let sources = valid.compactMap { client -> RoutePlan.Source? in
            guard supported, output > 0, client.output, client.outputDevices == [output],
                  !client.usesInput, !blockedPIDs.contains(client.pid),
                  !inputPIDs.contains(client.pid), !inputFamilies.contains(client.family),
                  eligible(output, client.id) else { return nil }
            return .init(id: client.id, pid: client.pid, bundle: client.bundle)
        }.sorted { $0.id < $1.id }
        return AudioSnapshot(call: call, plan: .init(output: output, sources: sources),
                             watchedIDs: Set(valid.map(\.id)), supported: supported)
    }
}

enum AudioInventory {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    private static let physical: Set<UInt32> = [
        kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI,
        kAudioDeviceTransportTypeFireWire, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypeBluetooth,
        kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort
    ]
    private static func address(_ selector: UInt32, _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func scalar(_ id: UInt32, _ selector: UInt32) -> UInt32? {
        var key = address(selector)
        var n: UInt32 = 4
        var value: UInt32 = 0
        guard AudioObjectGetPropertyData(id, &key, 0, nil, &n, &value) == noErr, n == 4 else { return nil }
        return value
    }
    private static func list(_ id: UInt32, _ selector: UInt32,
                             _ scope: UInt32 = kAudioObjectPropertyScopeGlobal) -> [UInt32]? {
        var key = address(selector, scope)
        var n: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &key, 0, nil, &n) == noErr, n % 4 == 0, n <= 65536 else { return nil }
        if n == 0 { return [] }
        var values = [UInt32](repeating: 0, count: Int(n / 4))
        let result = values.withUnsafeMutableBytes {
            AudioObjectGetPropertyData(id, &key, 0, nil, &n, $0.baseAddress!)
        }
        guard result == noErr, n == values.count * 4 else { return nil }
        return values
    }
    private static func bundle(_ id: UInt32) -> String? {
        var key = address(kAudioProcessPropertyBundleID)
        var ref: Unmanaged<CFString>?
        var n = UInt32(MemoryLayout.size(ofValue: ref))
        let result = withUnsafeMutablePointer(to: &ref) {
            AudioObjectGetPropertyData(id, &key, 0, nil, &n, $0)
        }
        guard result == noErr, n == MemoryLayout.size(ofValue: ref), let ref else { return nil }
        return (ref.takeRetainedValue() as String).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    private static func supportedDevice(_ id: UInt32) -> Bool {
        guard id > 0, scalar(id, kAudioDevicePropertyDeviceIsAlive) == 1,
              let transport = scalar(id, kAudioDevicePropertyTransportType), physical.contains(transport),
              list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput) == [],
              let streams = list(id, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput),
              streams.count == 1 else { return false }
        var key = address(kAudioStreamPropertyVirtualFormat)
        var format = AudioStreamBasicDescription()
        var n = UInt32(MemoryLayout.size(ofValue: format))
        guard AudioObjectGetPropertyData(streams[0], &key, 0, nil, &n, &format) == noErr,
              n == MemoryLayout.size(ofValue: format) else { return false }
        return format.mChannelsPerFrame == 2 && format.mFormatID == kAudioFormatLinearPCM
            && format.mBitsPerChannel == 32 && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mFormatFlags & kAudioFormatFlagIsPacked != 0
            && format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0
            && (8000...384000).contains(format.mSampleRate)
    }
    // Keep only short-lived HAL IDs and a boolean hint. Positive hints never
    // authorize a tap. The full inventory rechecks every identity and route.
    struct IdleProbe {
        private var hints = [UInt32: Bool]()
        private var refreshAt: TimeInterval = 0

        mutating func possibleCall() -> Bool? {
            if let answer = probe() { return answer }
            return probe()
        }
        private mutating func probe() -> Bool? {
            guard let ids = list(system, kAudioHardwarePropertyProcessObjectList) else { return nil }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= refreshAt {
                hints.removeAll(keepingCapacity: true)
                refreshAt = now + 5
            }
            var current = [UInt32: Bool]()
            current.reserveCapacity(ids.count)
            for id in ids where id > 0 {
                let possible: Bool
                if let known = hints[id] {
                    possible = known
                } else {
                    guard let identity = bundle(id) else { return nil }
                    possible = AudioClient.isAppleCall(identity) || AudioClient.isNativeCall(identity)
                }
                current[id] = possible
                if possible {
                    guard let active = scalar(id, kAudioProcessPropertyIsRunningOutput), active <= 1 else { return nil }
                    if active == 1 { return true }
                }
            }
            hints = current
            return false
        }
    }
    static func read() -> AudioSnapshot? {
        // A client can vanish between fetching the list and reading its properties.
        // Rebuild once from a new list, never reuse a partial or previous snapshot.
        snapshot() ?? snapshot()
    }
    private static func snapshot() -> AudioSnapshot? {
        guard let output = scalar(system, kAudioHardwarePropertyDefaultOutputDevice),
              let ids = list(system, kAudioHardwarePropertyProcessObjectList) else { return nil }
        var clients = [AudioClient]()
        for id in ids where id > 0 {
            guard let pid = scalar(id, kAudioProcessPropertyPID), pid > 0, pid <= Int32.max else { return nil }
            if pid == UInt32(getpid()) { continue }
            guard let input = scalar(id, kAudioProcessPropertyIsRunningInput),
                  let playing = scalar(id, kAudioProcessPropertyIsRunningOutput),
                  input <= 1, playing <= 1,
                  let inputs = list(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput),
                  let outputs = list(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput),
                  let identity = bundle(id), scalar(id, kAudioProcessPropertyPID) == pid else { return nil }
            if identity.isEmpty {
                if input != 0 || !inputs.isEmpty { return nil }
                continue
            }
            clients.append(.init(id: id, pid: Int32(pid), bundle: identity, input: input == 1,
                                 output: playing == 1, inputDevices: inputs, outputDevices: outputs))
        }
        let supported = supportedDevice(output)
        guard scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == output else { return nil }
        return MediaPolicy.evaluate(clients, output: output, supported: supported, ownPID: getpid(),
                                    ownBundle: Bundle.main.bundleIdentifier?.lowercased() ?? "local.saleh.steadyaudio",
                                    eligible: SMEligibleSource)
    }
}

enum ListeningMode: Equatable, Sendable {
    case waiting, paused, sleeping, noMedia, pending, active, failure
}

struct TrialResult: Equatable, Sendable {
    var frames: UInt64 = 0
    var faults: UInt64 = 0
    var heard = false
    var held = false
    var interrupted = false
    var error: Int32 = 0
}

struct AudioState: Equatable, Sendable {
    var mode = ListeningMode.waiting
    var call = false
    var paused = false
    var sources = 0
    var eligible = 0
    var frames: UInt64 = 0
    var delta: UInt64 = 0
    var faults: UInt64 = 0
    var held = false
    var heard = false
    var code: Int32 = 0
    var testSeconds = 0
    var lastTest: TrialResult?
    var retrySeconds = 0
}

enum PlaybackCommand: Sendable {
    case pause, resume, test, endTest, retry, sleep, wake, shutdown
}

// All bridge operations are synchronous inside this actor. A permission prompt or engine
// warmup can take time, so neither the actor nor the polling task runs on the main actor.
actor Playback {
    private var idleProbe = AudioInventory.IdleProbe()
    private var state = AudioState()
    private var closing = false
    private var asleep = false
    private var running: RoutePlan?
    private var candidate: RoutePlan?
    private var candidateSince: TimeInterval = 0
    private var started: TimeInterval = 0
    private var trialEnd: TimeInterval?
    private var trial = TrialResult()
    private var lastFrameCount: UInt64 = 0
    private var lastFaultCount: UInt64 = 0
    private var failure: Int32 = 0
    private var retryAt: TimeInterval = 0
    private var attempts = 0
    private var silentWarmups = 0
    private var retryPlan: RoutePlan?
    private var listeners = Set<Watch>()
    private let eventQueue = DispatchQueue(label: "local.saleh.SteadyAudio.route")
    private lazy var changed: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        Task { await self?.verifyEvent() }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private struct Watch: Hashable {
        let id: UInt32
        let selector: UInt32
        var scope: UInt32 = kAudioObjectPropertyScopeGlobal
        var address: AudioObjectPropertyAddress {
            .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        }
    }

    // Input and route notifications complement polling. Only keep these during an
    // active protection session, and verify all siblings before including a new source.
    private func observe(_ snapshot: AudioSnapshot?) {
        var wanted = Set<Watch>()
        if let snapshot {
            wanted.insert(Watch(id: AudioInventory.system, selector: kAudioHardwarePropertyDefaultOutputDevice))
            wanted.insert(Watch(id: AudioInventory.system, selector: kAudioHardwarePropertyProcessObjectList))
            for id in snapshot.watchedIDs {
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyIsRunningInput))
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
            }
            for source in snapshot.plan.sources {
                wanted.insert(Watch(id: source.id, selector: kAudioProcessPropertyIsRunningOutput))
                wanted.insert(Watch(id: source.id, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput))
            }
        }
        for old in listeners.subtracting(wanted) {
            var key = old.address
            AudioObjectRemovePropertyListenerBlock(old.id, &key, eventQueue, changed)
            listeners.remove(old)
        }
        for item in wanted.subtracting(listeners) {
            var key = item.address
            if AudioObjectAddPropertyListenerBlock(item.id, &key, eventQueue, changed) == noErr {
                listeners.insert(item)
            }
        }
    }

    private func verifyEvent() {
        guard !closing, let running else { return }
        guard let current = AudioInventory.read(), current.call || (trialEnd ?? 0) > now,
              running.remainsSafe(in: current.plan) else {
            stop()
            return
        }
        observe(current)
    }

    private func sample() {
        let frames = SMFrames()
        let faults = SMFaults()
        state.frames = frames
        state.delta = frames >= lastFrameCount ? frames - lastFrameCount : frames
        state.faults = faults
        state.held = SMGuardHeld()
        state.heard = SMSignalSeen()
        if trialEnd != nil {
            trial.frames &+= state.delta
            trial.faults &+= faults >= lastFaultCount ? faults - lastFaultCount : faults
            trial.held = trial.held || state.held
            trial.heard = trial.heard || state.heard
        }
        lastFrameCount = frames
        lastFaultCount = faults
    }

    private func stop() {
        if running != nil {
            sample()
            SMStop()
            running = nil
            state.held = SMGuardHeld()
            if SMStatus() == -15 || state.held { fail(-15) }
        }
        observe(nil)
        candidate = nil
        state.sources = 0
        state.delta = 0
        state.heard = false
    }

    private func finishTrial(interrupted: Bool) {
        guard trialEnd != nil else { return }
        if running != nil { sample() }
        trial.interrupted = interrupted
        state.lastTest = trial
        trialEnd = nil
        state.testSeconds = 0
    }

    private func resetFailures() {
        guard failure != -15 else { return }
        failure = 0
        attempts = 0
        silentWarmups = 0
        retryAt = 0
        retryPlan = nil
    }
    private func fail(_ status: Int32, plan: RoutePlan? = nil, warmup: Bool = false) {
        failure = status
        retryPlan = plan
        if trialEnd != nil { trial.error = status }
        if status == -17 && warmup {
            // Only unmuted, non-replaying warmups may repeat while a source is paused.
            // Keep their backoff independent of the failure limit for a live bridge.
            silentWarmups = min(silentWarmups + 1, 3)
            retryAt = now + Double(4 << (silentWarmups - 1))
            return
        }
        attempts += 1
        if [-5, -4, -6, -12, -15].contains(status) || attempts >= 4 {
            retryAt = .infinity
        } else {
            retryAt = now + Double(4 << (attempts - 1))
        }
    }

    func perform(_ command: PlaybackCommand) {
        guard !closing else { return }
        switch command {
        case .pause, .sleep, .shutdown:
            if case .pause = command { state.paused = true }
            if case .sleep = command { asleep = true }
            if case .shutdown = command { closing = true }
            finishTrial(interrupted: true)
            stop()
            if closing { SMStop() }
        case .resume:
            state.paused = false
            resetFailures()
        case .wake:
            asleep = false
            candidate = nil
            idleProbe = AudioInventory.IdleProbe()
        case .test:
            guard !asleep, !state.paused, trialEnd == nil, running == nil, failure != -15,
                  SMStatus() != -15, !SMGuardHeld() else { return }
            resetFailures()
            trial = TrialResult()
            trialEnd = now + 60
            state.testSeconds = 60
            lastFrameCount = SMFrames()
            lastFaultCount = SMFaults()
        case .endTest:
            finishTrial(interrupted: true)
            if AudioInventory.read()?.call != true { stop() }
        case .retry:
            if failure == -15 {
                SMStop()
                state.held = SMGuardHeld()
                guard !state.held, SMStatus() != -15 else { return }
                failure = 0
            }
            resetFailures()
            candidate = nil
        }
    }

    private func display(_ mode: ListeningMode, _ code: Int32 = 0) -> AudioState {
        state.mode = mode
        state.code = code
        state.sources = running?.sources.count ?? 0
        state.retrySeconds = retryAt.isFinite && retryAt > now ? Int(ceil(retryAt - now)) : 0
        if let end = trialEnd { state.testSeconds = max(1, Int(ceil(end - now))) }
        return state
    }

    private func idle() -> AudioState {
        state.eligible = 0
        state.call = false
        if running != nil || candidate != nil || !listeners.isEmpty { stop() }
        if failure == -15 || failure == -5 { return display(.failure, failure) }
        if failure != 0 || attempts > 0 || silentWarmups > 0 || retryPlan != nil { resetFailures() }
        return display(.waiting)
    }

    func tick() -> AudioState? {
        guard !closing else { return nil }
        if let end = trialEnd, now >= end { finishTrial(interrupted: false) }
        if asleep || state.paused {
            state.call = false
            state.eligible = 0
            return display(asleep ? .sleeping : .paused)
        }
        if failure == -15 { return display(.failure, failure) }
        if trialEnd == nil && running == nil {
            guard let possible = idleProbe.possibleCall() else {
                _ = idle()
                return display(.failure, -100)
            }
            if !possible { return idle() }
        }
        guard let snapshot = AudioInventory.read() else {
            stop()
            state.eligible = 0
            state.call = false
            return display(.failure, -100)
        }
        state.call = snapshot.call
        state.eligible = snapshot.plan.sources.count
        guard snapshot.call || trialEnd != nil else { return idle() }
        guard snapshot.supported, SMCanProtect() else {
            stop()
            if trialEnd != nil { trial.error = snapshot.supported ? -4 : -2 }
            return display(.failure, snapshot.supported ? -4 : -2)
        }
        let plan = snapshot.plan
        if let active = running {
            if !active.remainsSafe(in: plan) {
                stop()
            } else if !SMIsHealthy() {
                let code = SMStatus()
                stop()
                if failure != -15 { fail(code == 0 ? -14 : code, plan: plan) }
            } else {
                sample()
                observe(snapshot)
                if !state.held || (now - started > 2 && !state.heard) {
                    let code: Int32 = state.held ? -17 : -10
                    stop()
                    if failure != -15 { fail(code, plan: plan) }
                } else if active == plan {
                    candidate = nil
                    if state.heard && state.held && state.delta > 0 && now - started >= 4 {
                        resetFailures()
                        if trialEnd != nil { trial.error = 0 }
                    }
                    return display(.active)
                }
            }
        }
        if failure == -15 { return display(.failure, failure) }
        guard !plan.sources.isEmpty else {
            stop()
            return display(.noMedia)
        }
        if let failed = retryPlan, failed != plan, ![-5, -6, -12, -15].contains(failure) { resetFailures() }
        if failure != 0 && now < retryAt { return display(.failure, failure) }
        if candidate != plan {
            candidate = plan
            candidateSince = now
        }
        // Drop unsafe sources immediately. Batch additions to avoid repeated audible reconnects.
        let delay: TimeInterval = running == nil ? 0.20 : 0.90
        if now - candidateSince < delay || (running != nil && now - started < 2) {
            return display(running == nil ? .pending : .active)
        }
        if running != nil { stop() }
        if failure == -15 { return display(.failure, failure) }
        observe(snapshot)
        guard let fresh = AudioInventory.read(), fresh.plan == plan,
              fresh.call || (trialEnd ?? 0) > now else {
            stop()
            return display(.pending)
        }
        if SMStatus() == -15 || SMGuardHeld() {
            observe(nil)
            state.held = SMGuardHeld()
            fail(-15)
            return display(.failure, failure)
        }
        let ids = plan.sources.map(\.id)
        let status = ids.withUnsafeBufferPointer { SMStart(plan.output, $0.baseAddress, UInt32($0.count)) }
        candidate = nil
        lastFrameCount = 0
        lastFaultCount = 0
        if status != 0 {
            observe(nil)
            fail(status, plan: plan, warmup: status == -17)
            state.held = SMGuardHeld()
            state.heard = false
            state.frames = SMFrames()
            state.faults = SMFaults()
            state.delta = 0
            return display(.failure, status)
        }
        running = plan
        started = now
        guard let after = AudioInventory.read(), plan.remainsSafe(in: after.plan),
              after.call || (trialEnd ?? 0) > now else {
            stop()
            return display(.pending)
        }
        failure = 0
        retryAt = 0
        sample()
        return display(.active)
    }
}
