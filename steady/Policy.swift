import CoreAudio
import Foundation
import Synchronization

// Audio client metadata only. No sample buffers, process lists or names leave this module.
struct AudioClient: Equatable, Sendable {
    let id: UInt32
    let pid: Int32
    let bundle: String
    let input: Bool
    let output: Bool
    let inputDevices: [UInt32]
    let outputDevices: [UInt32]

    var family: String {
        // Some native call apps split input and output between separate helpers.
        for base in ["com.microsoft.teams", "us.zoom", "com.cisco.webex", "com.hnc.discord",
                     "com.tinyspeck.slackmacgap", "org.whispersystems.signal", "com.skype",
                     "net.whatsapp", "com.facebook.messenger", "com.tdesktop.telegram"] where bundle.hasPrefix(base) {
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
        if ["avconferenc", "facetime", "incallservice", "callservices"].contains(where: bundle.contains) { return true }
        if ["phone", "mobilephone", "talkd", "callkit", "conversationkit", "relaycall",
            "telephonyutilities", "shareplay", "messages", "ichat"].contains(bundle) { return true }
        guard bundle.hasPrefix("com.apple.") else { return false }
        return ["phone", "mobilephone", "callservices", "telephony", "callkit", "conversationkit",
                "shareplay", "messages", "ichat", "relaycall", "talkd", "voip"].contains {
            bundle.hasPrefix("com.apple." + $0)
        }
    }
    static func isNativeCall(_ bundle: String) -> Bool {
        ["us.zoom", "zoom.us", "zoomopener", "com.microsoft.teams", "msteams", "com.cisco.webex",
         "webex", "teamspeak", "whatsapp", "discord", "telegram", "org.whispersystems.signal",
         "com.skype", "slackmacgap", "huddle", "googlemeet", "google.meet", "com.facebook.messenger",
         "ringcentral", "gotomeeting", "vonage", "linphone", "jitsi", "weixin", "wechat",
         "viber", "com.amazon.chime", "com.tandem", "com.webex", "com.wire", "com.readdle.spark.calls",
         "com.bytedance.lark", "com.electron.dingtalk"].contains(where: bundle.contains)
    }
    var feedbackRisk: Bool {
        ["coreaudiod", "audiohal", "audiomxd", "audiomixer", "audiocomponentregistrar",
         "loopback", "blackhole", "audiohijack", "steadyaudio", "steady-audio", "steady audio"].contains(where: bundle.contains)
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

    func canUpdate(to snapshot: AudioSnapshot) -> Bool {
        let next = snapshot.plan
        guard output == next.output, !next.sources.isEmpty else { return false }
        let retained = Set(next.sources)
        guard retained.count == next.sources.count, !retained.isDisjoint(with: sources) else { return false }
        for old in sources where !retained.contains(old) {
            // A changed identity or a still-present client losing eligibility is
            // unsafe. The bridge independently proves a genuine departure twice.
            if snapshot.knownIDs.contains(old.id) || snapshot.knownPIDs.contains(old.pid)
                || next.sources.contains(where: { $0.id == old.id || $0.pid == old.pid }) { return false }
        }
        return true
    }
}

struct AudioSnapshot: Sendable {
    let call: Bool
    let plan: RoutePlan
    let watchedIDs: Set<UInt32>
    let supported: Bool
    var playingIDs: Set<UInt32> = []
    var knownIDs: Set<UInt32> = []
    var knownPIDs: Set<Int32> = []
}

enum MediaPolicy {
    // Call detection and source selection are independent. An active capture tap by
    // itself is not a call. FaceTime's transport can continue while the mic is muted.
    static func callActive(_ candidates: [AudioClient], output: UInt32) -> Bool {
        guard output > 0 else { return false }
        let liveMicFamilies = Set(candidates.filter { $0.input && !$0.inputDevices.isEmpty }.map(\.family))
        return candidates.contains { client in
            guard client.output, client.outputDevices.contains(output) else { return false }
            if client.appleCall && client.bundle.contains("avconferenc") { return true }
            return (client.appleCall || client.nativeCall) && liveMicFamilies.contains(client.family)
        }
    }

    static func evaluate(_ clients: [AudioClient], output: UInt32, supported: Bool,
                         ownPID: Int32, ownBundle: String, eligible: (UInt32, UInt32) -> Bool) -> AudioSnapshot {
        let identified = clients.filter { $0.id > 0 && $0.pid > 1 && !$0.bundle.isEmpty }
        let own = Set(identified.filter {
            $0.pid == ownPID || $0.bundle == ownBundle || $0.bundle.hasPrefix(ownBundle + ".")
        }.map(\.pid))
        let valid = identified.filter { !own.contains($0.pid) }
        let blockedPIDs = Set(valid.filter { $0.appleCall || $0.feedbackRisk }.map(\.pid))
        let candidates = valid.filter { $0.appleCall || $0.nativeCall }
        // Only the selected physical output stream is tapped. Input use, paused
        // playback and simultaneous routes must not change the set of armed clients.
        var playing = Set<UInt32>()
        let sources = valid.compactMap { client -> RoutePlan.Source? in
            guard supported, output > 0, !blockedPIDs.contains(client.pid),
                  eligible(output, client.id) else { return nil }
            if client.output && client.outputDevices.contains(output) { playing.insert(client.id) }
            return .init(id: client.id, pid: client.pid, bundle: client.bundle)
        }.sorted { $0.id < $1.id }
        return AudioSnapshot(call: callActive(candidates, output: output),
                             plan: .init(output: output, sources: sources),
                             watchedIDs: Set(candidates.map(\.id)), supported: supported,
                             playingIDs: playing, knownIDs: Set(clients.map(\.id)),
                             knownPIDs: Set(clients.map(\.pid)))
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
    private static func client(_ id: UInt32) -> AudioClient? {
        guard let pid = scalar(id, kAudioProcessPropertyPID), pid > 0, pid <= Int32.max,
              let identity = bundle(id),
              let playing = scalar(id, kAudioProcessPropertyIsRunningOutput), playing <= 1,
              let outputs = playing == 1 ? list(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) : [],
              scalar(id, kAudioProcessPropertyPID) == pid else { return nil }
        var mic = false
        var inputs = [UInt32]()
        if AudioClient.isAppleCall(identity) || AudioClient.isNativeCall(identity) {
            guard let input = scalar(id, kAudioProcessPropertyIsRunningInput), input <= 1 else { return nil }
            if input == 1 {
                guard let devices = list(id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput) else { return nil }
                mic = true
                inputs = devices
            }
        }
        return AudioClient(id: id, pid: Int32(pid), bundle: identity, input: mic, output: playing == 1,
                           inputDevices: inputs, outputDevices: outputs)
    }
    private static func snapshot() -> AudioSnapshot? {
        guard let output = scalar(system, kAudioHardwarePropertyDefaultOutputDevice),
              let ids = list(system, kAudioHardwarePropertyProcessObjectList) else { return nil }
        var clients = [AudioClient]()
        for id in ids where id > 0 {
            guard let value = client(id) else { return nil }
            clients.append(value)
        }
        let result = MediaPolicy.evaluate(clients, output: output, supported: supportedDevice(output),
                                          ownPID: getpid(),
                                          ownBundle: Bundle.main.bundleIdentifier?.lowercased() ?? "local.saleh.steadyaudio",
                                          eligible: SMEligibleSource)
        guard scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == output else { return nil }
        return result
    }

    // The bridge validates every armed identity on its heartbeat. Between full
    // inventories, sample activity only. A changed client list forces a fresh plan.
    static func activity(_ previous: AudioSnapshot) -> AudioSnapshot? {
        let output = previous.plan.output
        guard scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == output,
              let ids = list(system, kAudioHardwarePropertyProcessObjectList),
              Set(ids) == previous.knownIDs else { return nil }
        var calls = [AudioClient]()
        for id in previous.watchedIDs {
            guard let current = client(id), current.appleCall || current.nativeCall else { return nil }
            calls.append(current)
        }
        var playing = Set<UInt32>()
        for source in previous.plan.sources {
            guard let active = scalar(source.id, kAudioProcessPropertyIsRunningOutput), active <= 1 else { return nil }
            if active == 1 {
                guard let devices = list(source.id, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) else { return nil }
                if devices.contains(output) { playing.insert(source.id) }
            }
        }
        return AudioSnapshot(call: MediaPolicy.callActive(calls, output: output), plan: previous.plan,
                             watchedIDs: previous.watchedIDs, supported: previous.supported,
                             playingIDs: playing, knownIDs: previous.knownIDs, knownPIDs: previous.knownPIDs)
    }
    static func matches(_ plan: RoutePlan) -> Bool {
        guard scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == plan.output else { return false }
        return plan.sources.allSatisfy {
            scalar($0.id, kAudioProcessPropertyPID) == UInt32($0.pid) && bundle($0.id) == $0.bundle
        }
    }

    // SMStart invokes this synchronously on its control thread, including after
    // permission UI. Read fresh HAL metadata only, without reentering the bridge.
    static func mayStart(_ output: UInt32, _ deadline: Double) -> Bool {
        guard !PlaybackRequest.stopPending, output > 0,
              scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == output else { return false }
        if deadline > ProcessInfo.processInfo.systemUptime { return !PlaybackRequest.stopPending }
        guard let ids = list(system, kAudioHardwarePropertyProcessObjectList) else { return false }
        var calls = [AudioClient]()
        for id in ids where id > 0 {
            guard let name = bundle(id), AudioClient.isAppleCall(name) || AudioClient.isNativeCall(name),
                  let current = client(id), current.bundle == name, current.pid > 1, current.pid != getpid()
            else { continue }
            calls.append(current)
        }
        return MediaPolicy.callActive(calls, output: output)
            && scalar(system, kAudioHardwarePropertyDefaultOutputDevice) == output
            && !PlaybackRequest.stopPending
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
    var playing = 0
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

// One app and one bridge. Mark a stop on the caller's thread before enqueueing
// it, even when the playback actor is blocked inside a permission prompt.
struct PlaybackRequest: Sendable {
    private static let pending = Mutex<Set<UUID>>([])
    fileprivate let command: PlaybackCommand
    private let ticket: UUID?

    init(_ command: PlaybackCommand) {
        self.command = command
        switch command {
        case .pause, .sleep, .endTest, .shutdown:
            let id = UUID()
            ticket = id
            _ = Self.pending.withLock { $0.insert(id) }
        case .resume, .test, .retry, .wake:
            ticket = nil
        }
    }

    static var stopPending: Bool { pending.withLock { !$0.isEmpty } }

    fileprivate func complete() {
        if let ticket { _ = Self.pending.withLock { $0.remove(ticket) } }
    }
}

// All bridge operations are synchronous inside this actor. A permission prompt or engine
// warmup can take time, so neither the actor nor the polling task runs on the main actor.
actor Playback {
    private var idleProbe = AudioInventory.IdleProbe()
    private var state = AudioState()
    private var closing = false
    private var asleep = false
    private var running: RoutePlan?
    private var liveSnapshot: AudioSnapshot?
    private var fullReadAt: TimeInterval = 0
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
    private var lastPlaying = Set<UInt32>()
    private var earliestWarmup: TimeInterval = 0
    private var retryPlan: RoutePlan?
    private var listeners = Set<Watch>()
    private let eventQueue = DispatchQueue(label: "local.saleh.SteadyAudio.route")
    private lazy var changed: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        let full = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
            $0.mSelector == kAudioHardwarePropertyProcessObjectList ||
            $0.mSelector == kAudioHardwarePropertyDefaultOutputDevice
        }
        Task { await self?.verifyEvent(forceInventory: full) }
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

    // Playback can start before the next poll. Watch the process list for new
    // clients and all existing outputs for activity, including FaceTime itself.
    private func observe(_ snapshot: AudioSnapshot?) {
        var wanted = Set<Watch>()
        if let snapshot {
            wanted.insert(Watch(id: AudioInventory.system, selector: kAudioHardwarePropertyDefaultOutputDevice))
            wanted.insert(Watch(id: AudioInventory.system, selector: kAudioHardwarePropertyProcessObjectList))
            for id in snapshot.watchedIDs {
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyIsRunningInput))
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput))
            }
            for id in snapshot.watchedIDs.union(snapshot.plan.sources.map(\.id)) {
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyIsRunningOutput))
                wanted.insert(Watch(id: id, selector: kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput))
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

    private func currentSnapshot() -> AudioSnapshot? {
        if let last = liveSnapshot, running == last.plan, !SMHasPendingRetirements(), now < fullReadAt,
           let current = AudioInventory.activity(last) { return current }
        fullReadAt = now + 2
        return AudioInventory.read()
    }

    private func note(_ current: AudioSnapshot) {
        if failure == -17, retryPlan == current.plan, running == nil,
           !current.playingIDs.isSubset(of: lastPlaying) {
            // A paused client is already in the plan. Wake on a genuine rising
            // edge, with a floor for rapidly recurring notifications.
            retryAt = min(retryAt, max(now, earliestWarmup))
        }
        lastPlaying = current.playingIDs
        state.call = current.call
        state.eligible = current.plan.sources.count
        state.playing = current.playingIDs.count
    }

    // Never use the update path to replace an identity or change output.
    // The bridge additionally checks the live tap and departed process IDs.
    private func reconcile(_ current: AudioSnapshot) -> Bool {
        guard let active = running, active == current.plan || active.canUpdate(to: current),
              current.call || (trialEnd ?? 0) > now else { stop(); return false }
        // A heartbeat may have retired an ID that already appears again under
        // the same PID and bundle. Let the bridge check its retired identities
        // against a fresh list even when Swift sees an unchanged plan.
        if active != current.plan || SMHasPendingRetirements() {
            let next = current.plan
            guard AudioInventory.matches(next) else { stop(); return false }
            let ids = next.sources.map(\.id)
            let status = ids.withUnsafeBufferPointer {
                SMUpdateSources(next.output, $0.baseAddress, UInt32($0.count))
            }
            guard status == 0, !SMHasPendingRetirements() else {
                let code = SMStatus()
                stop()
                if failure != -15 { fail(code != 0 ? code : (status != 0 ? status : -3), plan: next) }
                return false
            }
            running = next
            guard AudioInventory.matches(next), SMGuardHeld() else { stop(); return false }
        }
        if current.plan != liveSnapshot?.plan || current.watchedIDs != liveSnapshot?.watchedIDs {
            observe(current)
        }
        liveSnapshot = current
        note(current)
        return true
    }

    private func verifyEvent(forceInventory: Bool = true) {
        guard !closing, running != nil else { return }
        if forceInventory { fullReadAt = 0 }
        guard let current = currentSnapshot() else { stop(); return }
        _ = reconcile(current)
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
        liveSnapshot = nil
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
        lastPlaying.removeAll()
        earliestWarmup = 0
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
            earliestWarmup = now + 2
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

    func perform(_ request: PlaybackRequest) {
        defer { request.complete() }
        perform(request.command)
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
        state.playing = 0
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
            state.playing = 0
            if failure == -15 { return display(.failure, failure) }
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
        guard let snapshot = currentSnapshot() else {
            stop()
            state.eligible = 0
            state.playing = 0
            state.call = false
            return display(.failure, -100)
        }
        note(snapshot)
        guard snapshot.call || trialEnd != nil else { return idle() }
        guard snapshot.supported, SMCanProtect() else {
            stop()
            if trialEnd != nil { trial.error = snapshot.supported ? -4 : -2 }
            return display(.failure, snapshot.supported ? -4 : -2)
        }
        let plan = snapshot.plan
        if running != nil, reconcile(snapshot) {
            if !SMIsHealthy() || !SMGuardHeld() {
                let code = SMStatus()
                stop()
                if failure != -15 { fail(code == 0 ? -14 : code, plan: plan) }
            } else {
                if SMHasPendingRetirements() {
                    guard let fresh = currentSnapshot() else {
                        stop()
                        return display(.failure, failure == -15 ? failure : -100)
                    }
                    guard reconcile(fresh) else {
                        return failure == 0 ? display(.pending) : display(.failure, failure)
                    }
                }
                sample()
                candidate = nil
                // The unmuted calibration is separate from real playback. A
                // healthy, silent output stays armed for the next short alert.
                if state.held && state.delta > 0 && now - started >= 4 {
                    resetFailures()
                    if trialEnd != nil { trial.error = 0 }
                }
                return display(.active)
            }
        }
        if failure == -15 { return display(.failure, failure) }
        guard !plan.sources.isEmpty else {
            stop()
            return display(.noMedia)
        }
        if let failed = retryPlan, failed != plan, ![-5, -6, -12, -15, -21].contains(failure) { resetFailures() }
        if failure != 0 && now < retryAt { return display(.failure, failure) }
        if candidate != plan {
            candidate = plan
            candidateSince = now
        }
        // Debounce initial starts only. Hot additions use reconcile immediately.
        if now - candidateSince < 0.20 { return display(.pending) }
        if failure == -15 { return display(.failure, failure) }
        observe(snapshot)
        guard AudioInventory.matches(plan), let fresh = AudioInventory.activity(snapshot),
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
        let deadline = trialEnd ?? 0
        let status = ids.withUnsafeBufferPointer {
            SMStart(plan.output, $0.baseAddress, UInt32($0.count), deadline) { output, expires in
                AudioInventory.mayStart(output, expires)
            }
        }
        candidate = nil
        lastFrameCount = 0
        lastFaultCount = 0
        // A current call may permit startup after a slow, now-expired test.
        // Keep subsequent call frames out of that test's result.
        if let end = trialEnd, now >= end { finishTrial(interrupted: false) }
        if status != 0 {
            observe(nil)
            state.held = SMGuardHeld()
            state.heard = false
            state.frames = SMFrames()
            state.faults = SMFaults()
            state.delta = 0
            if status == -20 && !state.held {
                if PlaybackRequest.stopPending { return display(.pending) }
                if trialEnd == nil { return idle() }
            }
            fail(status, plan: plan, warmup: status == -17)
            return display(.failure, status)
        }
        running = plan
        started = now
        // A stop may have arrived just after the final synchronous bridge check.
        if PlaybackRequest.stopPending {
            stop()
            return failure == -15 ? display(.failure, failure) : display(.pending)
        }
        guard let after = AudioInventory.read() else { stop(); return display(.pending) }
        fullReadAt = now + 2
        guard reconcile(after) else {
            return failure == 0 ? display(.pending) : display(.failure, failure)
        }
        failure = 0
        retryAt = 0
        sample()
        return display(.active)
    }
}
