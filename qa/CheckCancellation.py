"""Run with python3 qa/CheckCancellation.py. No UI, audio I/O or app launch."""
from pathlib import Path
import subprocess

steady = Path(__file__).resolve().parent.parent / "steady"
src = (steady / "Policy.swift").read_text()
main = (steady / "main.swift").read_text()
for method, mark, send in [
    ("private func send(", "PlaybackRequest(command)", "perform(request)"),
    ("func applicationShouldTerminate(", "PlaybackRequest(.shutdown)", "perform(shutdown)"),
]:
    body = main[main.index(method):]
    assert body.index(mark) < body.index("Task {") < body.index(send), method

# Keep the production actor, ticket handling and synchronous mayStart predicate.
# Only the HAL inventory, listeners and C bridge are synthetic. Fake state is
# accessed serially. The separate stopping thread uses a mutex for its inbox.
swift = src[:src.index("enum AudioInventory")] + r"""
enum AudioInventory {
    static let system: UInt32 = 1
    struct IdleProbe { func possibleCall() -> Bool? { Sim.inCall } }
    static func read() -> AudioSnapshot? {
        Sim.fullReads += 1
        let source = RoutePlan.Source(id: 101, pid: 2001, bundle: "test.player")
        return AudioSnapshot(call:Sim.inCall, plan:RoutePlan(output:76,sources:[source]),
                             watchedIDs:[], supported:true, playingIDs:[101])
    }
    static func activity(_ previous:AudioSnapshot) -> AudioSnapshot? {
        AudioSnapshot(call: Sim.inCall, plan: previous.plan, watchedIDs: previous.watchedIDs,
                      supported: previous.supported, playingIDs: previous.playingIDs)
    }
    static func matches(_ plan: RoutePlan) -> Bool { plan.output == 76 }
    static func scalar(_ id: UInt32, _ selector: UInt32) -> UInt32? {
        precondition(selector == kAudioHardwarePropertyDefaultOutputDevice)
        Sim.inject(at: .duringRead)
        return 76
    }
    static func list(_ id: UInt32, _ selector: UInt32) -> [UInt32]? { Sim.inCall ? [23] : [] }
    static func bundle(_ id: UInt32) -> String? { "com.apple.avconferenced" }
    static func client(_ id: UInt32) -> AudioClient? {
        .init(id:id,pid:70001,bundle:"com.apple.avconferenced",input:false,output:true,
              inputDevices:[], outputDevices:[76])
    }
""" + src[src.index("    static func mayStart("):src.index("enum ListeningMode")]

swift += r"""
enum Sim {
    enum Phase { case never, duringRead, duringPrompt, afterCheck }
    static let inbox = Mutex<[PlaybackRequest]>([])
    nonisolated(unsafe) static var when = Phase.never
    nonisolated(unsafe) static var command = PlaybackCommand.pause
    nonisolated(unsafe) static var inCall = false
    nonisolated(unsafe) static var active = false
    nonisolated(unsafe) static var starts = 0
    nonisolated(unsafe) static var retired = false
    nonisolated(unsafe) static var fullReads = 0
    nonisolated(unsafe) static var status: Int32 = 0
    nonisolated(unsafe) static var time = ProcessInfo.processInfo.systemUptime
    static func inject(at phase: Phase) {
        guard when == phase else { return }
        when = .never
        let requested = command
        let done = DispatchSemaphore(value:0)
        Thread.detachNewThread {
            let ticket = PlaybackRequest(requested)
            inbox.withLock { $0.append(ticket) }
            done.signal()
        }
        precondition(done.wait(timeout:.now()+5) == .success, "stop blocked by a HAL read")
    }
}
func SMStart(_ output: UInt32, _ ids: UnsafePointer<UInt32>?, _ count: UInt32,
             _ deadline: Double, _ check: @convention(c) (UInt32,Double)->Bool) -> Int32 {
    guard check(output,deadline) else { Sim.status = -20; return -20 }
    Sim.inject(at:.duringPrompt)
    guard check(output,deadline) else { Sim.status = -20; return -20 }
    Sim.inject(at:.afterCheck)
    Sim.active = true
    Sim.starts += 1
    Sim.status = 0
    return 0
}
func SMUpdateSources(_ output: UInt32, _ ids:UnsafePointer<UInt32>?, _ count:UInt32) -> Int32 {
    precondition(Sim.retired && count == 1 && ids?[0] == 101)
    Sim.active = false
    Sim.retired = false
    Sim.status = -3
    return -3
}
func SMStop() { Sim.active = false; Sim.retired = false }
func SMHasPendingRetirements() -> Bool { Sim.retired }
func SMIsHealthy() -> Bool { Sim.active }
func SMGuardHeld() -> Bool { Sim.active }
func SMStatus() -> Int32 { Sim.status }
func SMFrames() -> UInt64 { Sim.active ? 512 : 0 }
func SMFaults() -> UInt64 { 0 }
func SMSignalSeen() -> Bool { false }
func SMCanProtect() -> Bool { true }
"""
swift += src[src.index("enum ListeningMode"):src.index("    private var listeners = Set<Watch>")]
swift += """
    private var listeners = Set<UInt32>()
    private var now: TimeInterval { Sim.time }
    private func observe(_ snapshot: AudioSnapshot?) {}
"""
swift += src[src.index("    private func currentSnapshot()"):]
swift += r"""
func tick(_ worker:Playback) async -> AudioState {
    Sim.time += 0.3
    return await worker.tick()!
}
for command:PlaybackCommand in [.pause,.sleep,.endTest,.shutdown] {
    for phase:Sim.Phase in [.duringRead,.duringPrompt,.afterCheck] {
        for onCall in [false,true] {
            let worker = Playback()
            Sim.inCall = onCall
            if !onCall { await worker.perform(.test) }
            Sim.command = command
            Sim.when = phase
            let before = Sim.starts
            _ = await tick(worker)
            let state = await tick(worker)
            precondition(PlaybackRequest.stopPending && !Sim.active && state.mode != .active)
            precondition(Sim.starts == before + (phase == .afterCheck ? 1 : 0))
            let pending = Sim.inbox.withLock { $0.removeFirst() }
            await worker.perform(pending)
            precondition(!PlaybackRequest.stopPending)
            await worker.perform(.shutdown)
        }
    }
}
print("PASS 24 control-thread interleavings using the production cancellation gate")
let app = Playback()
let one = PlaybackRequest(.pause)
let two = PlaybackRequest(.sleep)
let three = PlaybackRequest(.endTest)
let four = PlaybackRequest(.shutdown)
await app.perform(two)
await app.perform(one)
await app.perform(PlaybackRequest(.resume))
precondition(PlaybackRequest.stopPending)
await app.perform(four)
precondition(PlaybackRequest.stopPending)
await app.perform(three)
precondition(!PlaybackRequest.stopPending)
print("PASS overlapping stops including a late command after shutdown")
let ongoing = Playback()
Sim.inCall = false
await ongoing.perform(.test)
_ = await tick(ongoing)
_ = await tick(ongoing)
precondition(Sim.active)
Sim.inCall = true
await ongoing.perform(PlaybackRequest(.endTest))
let state = await tick(ongoing)
precondition(Sim.active && state.call && state.testSeconds == 0 && state.mode == .active)
await ongoing.perform(PlaybackRequest(.shutdown))
precondition(!Sim.active && !PlaybackRequest.stopPending)
print("PASS ending the test leaves an independent active call running")
let reopen = Playback()
Sim.inCall = true
_ = await tick(reopen)
_ = await tick(reopen)
precondition(Sim.active)
let initialReads = Sim.fullReads
Sim.retired = true
let afterReopen = await tick(reopen)
precondition(Sim.fullReads > initialReads && !Sim.active && !Sim.retired && afterReopen.mode != .active)
await reopen.perform(PlaybackRequest(.shutdown))
print("PASS a retired source returning under the same identity forces a fresh check")
"""
assert "AudioObjectGetProperty" not in swift and "AudioObjectAddProperty" not in swift
subprocess.run(["xcrun","swift","-swift-version","6","-"],input=swift,text=True,check=True)
