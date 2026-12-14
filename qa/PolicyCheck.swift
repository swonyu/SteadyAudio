import CoreAudio
import Foundation

@main
struct PolicyCheck {
    static func main() {
        typealias Client = AudioClient
        func client(_ id: UInt32, _ bundle: String, _ pid: Int32? = nil,
                    mic: Bool = false, inputs: [UInt32]? = nil, outputs: [UInt32] = [76]) -> Client {
            .init(id: id, pid: pid ?? Int32(id + 1_000), bundle: bundle.lowercased(),
                  input: mic, output: !outputs.isEmpty, inputDevices: inputs ?? (mic ? [71] : []),
                  outputDevices: outputs)
        }
        func select(_ clients: [Client], output: UInt32 = 76, supported: Bool = true,
                    denying blocked: Set<UInt32> = []) -> AudioSnapshot {
            MediaPolicy.evaluate(clients, output: output, supported: supported, ownPID: 808,
                                 ownBundle: "local.saleh.steadyaudio", eligible: { device, id in
                                     device == output && !blocked.contains(id)
                                 })
        }
        func ids(_ snapshot: AudioSnapshot) -> [UInt32] { snapshot.plan.sources.map(\.id) }
        var passed = 0
        func check(_ value: Bool, _ description: String) {
            guard value else { print("FAIL", description); exit(1) }
            passed += 1
        }
        let music = client(1, "com.spotify.client")
        let face = client(2, "com.apple.avconferenced", mic: true, inputs: [71, 76])
        let server = client(3, "systemsoundserverd", outputs: [])
        let alert = client(3, "systemsoundserverd")
        let chrome = client(4, "com.google.Chrome.helper")
        let mic = client(5, "com.google.Chrome", mic: true, outputs: [])
        let zoom = client(6, "us.zoom.xos", mic: true)
        let firefox = client(7, "org.mozilla.firefox", mic: true)
        let helper = client(8, "local.saleh.SteadyAudio")
        let unknown = client(9, "")
        let mixer = client(10, "com.apple.audio.coreaudiod")
        let remote = client(11, "org.videolan.vlc", outputs: [107])
        let multiple = client(12, "org.test.video", outputs: [76, 107])
        let discord = client(13, "com.hnc.discord")
        let sharing = client(14, "org.test.samePID", 1002)
        let prearmed = select([face, music, server])
        check(!select([music, server]).call, "Audio playback alone cannot trigger a call")
        check(prearmed.call && ids(prearmed) == [1, 3], "FaceTime activates but is never selected")
        check(prearmed.playingIDs == [1], "A dormant system sound service is ready, not playing")
        let active = select([face, music, alert])
        check(active.plan == prearmed.plan && active.playingIDs == [1, 3], "Short alerts need no reconnection")
        let quiet = select([face, client(1, "com.spotify.client", outputs: []), server])
        check(quiet.plan == active.plan && quiet.playingIDs.isEmpty, "Playback stays ready in silence")
        let combined = select([music, face, chrome, mic, zoom, firefox, helper, unknown, mixer, remote,
                               multiple, discord, sharing, alert])
        check(ids(combined) == [1, 3, 4, 5, 6, 7, 11, 12, 13], "Only identified clients on the scoped tap")
        check(combined.playingIDs == [1, 3, 4, 6, 7, 12, 13], "Count only output on the selected stream")
        check(!select([mic, chrome, firefox]).call, "A browser mic or app capture is not itself a call")
        check(ids(select([face, chrome, mic])) == [4, 5], "Mic use in a sibling no longer drops the browser")
        check(ids(select([face, firefox])) == [7], "The same process can play and use its mic")
        check(select([face, chrome]).plan == select([face, client(4, "com.google.Chrome.helper", mic: true)]).plan,
              "Turning the mic on cannot change the selection")
        check(select([zoom]).call && ids(select([zoom])) == [6], "A recognized native call can play too")
        check(!select([discord]).call && ids(select([discord])) == [13], "Native notifications are eligible")
        check(select([discord, client(15, "com.hnc.discord.helper", mic: true, outputs: [])]).call,
              "Native calls can split playback and input")
        check(!select([client(16, "com.hnc.discord", mic: true, inputs: [])]).call,
              "An input flag without devices is not evidence of a native call")
        check(!select([face, music], output: 107).call, "The call belongs to another output")
        check(select([client(2, "com.apple.avconferenced"), music]).call, "FaceTime survives muting the mic")
        check(select([face, music], supported: false).plan.sources.isEmpty, "Unsupported device")
        check(select([music], output: 0).plan.sources.isEmpty, "Invalid device")
        check(ids(select([music, face, alert], denying: [1])) == [3], "Rejected source cannot block alerts")
        check(ids(select([client(22, "org.test.app", 808), client(23, "org.test.invalid", 0),
                          client(0, "org.test.zero"), client(24, "local.saleh.steadyaudio.worker")])).isEmpty,
              "Invalid identifiers and app helpers are excluded")
        for name in ["com.apple.FaceTime", "com.apple.TelephonyUtilities", "com.apple.InCallService",
                     "com.apple.MobilePhone", "com.apple.avconferenced", "com.apple.CallKit",
                     "com.apple.conversationkit", "com.apple.relaycall", "com.apple.SharePlay",
                     "com.apple.callservicesd", "FaceTime", "Phone", "com.apple.audiomxd",
                     "com.apple.audio.coreaudiod", "org.test.loopback"] {
            check(ids(select([client(25, name, mic: true), music])) == [1], "Unsafe source " + name)
        }
        for name in ["systemsoundserverd", "com.apple.PowerChime", "com.apple.controlcenter",
                     "com.apple.notificationcenterui", "com.apple.VoiceOver", "com.apple.Siri",
                     "com.apple.WebKit.GPU", "com.apple.Music", "com.apple.Safari", "org.test.game"] {
            check(ids(select([face, client(26, name, mic: true)])) == [26], "Eligible output " + name)
        }
        check(prearmed.plan.canUpdate(to: combined), "Fast addition while server remains ready")
        check(combined.plan.canUpdate(to: prearmed), "A verified departure can be reconciled")
        check(!prearmed.plan.canUpdate(to: select([music, client(3, "com.apple.FaceTime")])),
              "Newly blocked identity requires teardown")
        check(!prearmed.plan.canUpdate(to: select([music, client(3, "systemsoundserverd", 2222)])),
              "Reused object ID requires teardown")
        check(!prearmed.plan.canUpdate(to: select([music, client(33, "systemsoundserverd", 1003)])),
              "Reused process ID requires teardown")
        check(!prearmed.plan.canUpdate(to: select([music, server], denying: [3])),
              "Known source lost eligibility")
        check(!prearmed.plan.canUpdate(to: select([music, server], output: 107)), "Route changed")
        check(!prearmed.plan.canUpdate(to: select([firefox])), "No confirmed survivors")
        check(!prearmed.plan.canUpdate(to: select([])), "Empty new plan")
        print("PASS", passed, "policy cases")
        if CommandLine.arguments.dropFirst().first == "metadata" {
            guard let live = AudioInventory.read() else { print("Snapshot unavailable"); exit(2) }
            print("Supported", live.supported, "call", live.call, "armed", live.plan.sources.count,
                  "playing", live.playingIDs.count,
                  "alerts", live.plan.sources.contains { $0.bundle == "systemsoundserverd" },
                  "Spotify", live.plan.sources.contains { $0.bundle == "com.spotify.client" })
        }
    }
}
