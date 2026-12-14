import CoreAudio
import Foundation
@main struct PolicyCheck {
  static func main() {
    func client(_ id:UInt32, _ bundle:String, _ pid:Int32?=nil, microphone:Bool=false, inputDevice:Bool=false, output:[UInt32]=[76], running:Bool=true) -> AudioClient {
      .init(id:id,pid:pid ?? Int32(id+1000),bundle:bundle,input:microphone, output:running,inputDevices:microphone || inputDevice ? [71]:[],outputDevices:output)
    }
    func evaluate(_ clients:[AudioClient], output:UInt32=76, supported:Bool=true) -> AudioSnapshot {
      MediaPolicy.evaluate(clients,output:output,supported:supported,ownPID:808,ownBundle:"local.saleh.steadyaudio",eligible:{ _,_ in true })
    }
    var passed=0
    func test(_ expected:Bool,_ message:String){
        if !expected {print("FAILED",message);exit(1)}
        passed+=1
    }
    let spotify=client(1,"com.spotify.client")
    let voice=client(2,"com.apple.avconferenced",microphone:true)
    let other=client(3,"com.apple.music")
    let chrome=client(4,"com.google.chrome.helper")
    let stream=client(5,"com.google.chrome",microphone:true,output:[],running:false)
    let face=client(6,"com.apple.facetime")
    let webrtc=client(7,"org.mozilla.firefox",inputDevice:true)
    let own=client(8,"local.saleh.steadyaudio")
    let unknown=client(9,"")
    let native=client(10,"us.zoom.xos",microphone:true)
    let remote=client(11,"org.videolan.vlc",output:[107])
    let server=client(12,"com.apple.audio.coreaudiod")
    let messenger=client(13,"com.hnc.discord")
    let mutedCall=client(14,"com.apple.avconferenced")
    let phone=client(15,"com.apple.mobilephone")
    let receiver=client(16,"com.apple.incallservice")
    let sameOwner=client(17,"com.other.audio",1002)
    let inactive=client(18,"com.other.test",running:false)
    let shared=client(19,"com.apple.safari")
    let webkit=client(20,"com.apple.webkit.gpu",microphone:true)
    let idle=evaluate([spotify,other])
    test(!idle.call,"ordinary playback must leave the bridge off")
    let all=evaluate([voice,spotify,chrome,other,face,webrtc,own,unknown,native,remote,server,messenger,phone,receiver,sameOwner,inactive])
    test(all.call,"duplex call recognized")
    test(all.plan.sources.map(\.id)==[1,3,4],"positive list excludes calls, inputs, server, own, inactive and other outputs")
    test(evaluate([spotify,voice,chrome,stream]).plan.sources.map(\.id)==[1],"browser family microphone excludes browser")
    test(evaluate([spotify,voice,shared,webkit]).plan.sources.map(\.id)==[1],"WebKit and Safari family")
    test(!evaluate([voice,spotify],output:99).call,"call on another output")
    test(evaluate([voice,spotify],supported:false).plan.sources.isEmpty,"no unsafe input or unsupported hardware")
    test(evaluate([mutedCall,spotify]).call,"call playback survives local mute")
    test(evaluate([native,spotify]).call,"duplex native calls")
    test(evaluate([face,phone,receiver,messenger]).plan.sources.isEmpty,"never replay dedicated calls")
    test(!evaluate([voice,spotify]).plan.remainsSafe(in:evaluate([voice]).plan),"closed source")
    test(!evaluate([voice,spotify]).plan.remainsSafe(in:evaluate([voice,client(1,"com.spotify.client",555)]).plan),"HAL object reused")
    test(!evaluate([voice,spotify]).plan.remainsSafe(in:evaluate([voice,client(1,"com.spotify.client",microphone:true)]).plan),"media acquires microphone")
    test(!evaluate([voice,spotify]).plan.remainsSafe(in:evaluate([voice,spotify],output:123).plan),"route changed")
    test(evaluate([voice,spotify]).plan.remainsSafe(in:all.plan),"new safe source")
    test(evaluate([client(21,"org.a",808),client(22,"org.b",0),client(0,"org.c"),client(23,"local.saleh.steadyaudio.worker")]).plan.sources.isEmpty,"invalid IDs and own helpers")
    test(evaluate([client(25,"com.music",output:[76,107])]).plan.sources.isEmpty,"multiple simultaneous outputs")
    let denied = MediaPolicy.evaluate([voice,spotify,other],output:76,supported:true,ownPID:808,ownBundle:"local.saleh.steadyaudio",eligible:{ _,id in id != 1 })
    test(denied.plan.sources.map(\.id)==[3],"one blocked process does not take down other playback")
    print("PASS",passed,"policy cases")
    if let live=AudioInventory.read(){
      let list=live.plan.sources.map { x in x.bundle=="com.spotify.client" ? "Spotify" : (x.bundle.contains("chrome") ? "Chrome" : "other") }
      print("Current metadata only. Supported",live.supported,"call",live.call,"output",live.plan.output,"eligible",list)
    }
  }
}
