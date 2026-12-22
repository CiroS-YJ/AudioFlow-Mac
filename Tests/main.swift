import Foundation
final class Fake {
    var control = Control()
    var value = Snapshot(pid: 5, track: "a", volume: 80, state: .playing)
    var events = [Action]()
    func step(_ t: Double, _ output: Bool? = true, release: Bool = false) {
        control.tick(value, output: output, time: t, release: release) { action in
            events.append(action)
            switch action {
            case .volume(let n): value.volume = n
            case .play: value.state = .playing
            case .pause: value.state = .paused
            }
        }
    }
    func silence() {
        step(0); step(1); step(2)
        precondition(events == [.volume(40), .volume(0), .pause])
    }
}
let a = Fake(), b = Fake()
a.silence()
b.value.volume = 50
b.step(0); b.step(2)
a.step(3,false); a.step(5.99,false); a.step(6); a.step(7,false)
a.step(9,nil); a.step(10,false); a.step(12.99,false)
precondition(a.value.state == .paused)
a.step(13,false); a.step(14,false)
precondition(a.value.volume == 40 && a.value.state == .playing)
a.step(14); a.step(15)
precondition(a.value.volume == 20)
a.step(16); a.step(17,false); a.step(20,false); a.step(22,false)
precondition(!a.control.owned && a.value.volume == 80)
b.step(3, nil, release:true)
precondition(b.value.volume == 50 && b.value.state == .playing)
let paused = Fake()
paused.value.state = .paused
paused.step(0); paused.step(4,false); paused.step(9,false)
precondition(paused.events.isEmpty)
for action in 0...3 {
    let f = Fake()
    f.silence()
    switch action {
    case 0: f.value.volume = 15
    case 1: f.value.state = .playing
    case 2: f.value = Snapshot(pid: 9, track:"a", volume:0, state:.paused)
    default: f.value = Snapshot(pid: 5, track:"b", volume:0, state:.paused)
    }
    f.step(3); f.step(4,false); f.step(8,false)
    precondition(f.events.count == 3 && !f.control.owned)
}
let c = Fake()
c.step(0); c.step(1); c.value.volume = 34; c.step(2); c.step(4)
precondition(c.value.volume == 34 && !c.control.owned)
c.control.idle(output:false,time:5,release:false)
c.control.idle(output:false,time:8,release:false)
c.step(9); c.step(10)
precondition(c.value.volume == 17)
c.step(11,nil,release:true)
precondition(c.value.volume == 34)
let selected: Set<String> = ["com.apple.Music","com.netease.163music"]
for id in ["com.apple.Music","com.netease.163music.helper","com.apple.audio.coreaudiod"] {
    precondition(Output.excluded(id, selected:selected))
}
for id in ["com.apple.Safari","com.colliderli.iina","com.apple.MusicOther"] {
    precondition(!Output.excluded(id, selected:selected))
}
print("PASS: isolated playback, interruption, identity, manual override, release and filtering")

let web = Output.Source(object: 1, pid: 11, bundle: "com.apple.WebKit.GPU", running: true, excluded: false)
let helper = Output.Source(object: 2, pid: 12, bundle: "com.google.Chrome.helper", running: false, excluded: false)
let missing = Output.Source(object: 3, pid: 13, bundle: nil, running: true, excluded: false)
let music = Output.Source(object: 4, pid: 14, bundle: "com.apple.Music", running: true, excluded: true)
let unknown = Output.Source(object: 5, pid: nil, bundle: nil, running: nil, excluded: false)
precondition(Output.Sample([]).running == nil)
precondition(Output.Sample([helper, music]).running == false)
precondition(Output.Sample([helper, missing]).running == nil)
precondition(Output.Sample([unknown, music]).running == nil)
let mixed = Output.Sample([missing, web, helper, music, unknown])
precondition(mixed.running == true && mixed.sources.count == 5)
precondition(mixed.menuLines.contains { $0.contains("com.apple.WebKit.GPU") })
print("PASS: all process rows, shared WebKit, excluded, unknown and aggregate decisions")

precondition(CloudFields.transport("暂停") == .playing)
precondition(CloudFields.transport("Play") == .paused)
precondition(CloudFields.transport("播放/暂停") == nil)
precondition(CloudFields.track("正在播放：曲目 A") == "曲目 A")
precondition(CloudFields.track("网易云音乐", window:true) == nil)
precondition(CloudFields.track("Track - Artist - 网易云音乐", window:true) == "Track - Artist")
precondition(CloudFields.scale(0.25,min:0,max:1) == 2500)
precondition(CloudFields.scale(52,min:0,max:100) == 5200)
precondition(CloudFields.scale(0,min:0,max:0) == nil)

final class Simulator: Player {
    var snapshot: Snapshot
    var pid: Int32 { snapshot.pid }
    var denied = false
    init(_ pid: Int32, _ volume: Int) {
        snapshot = Snapshot(pid:pid,track:"Song",volume:volume,state:.playing)
    }
    func read() throws -> Snapshot {
        if denied { throw CloudFailure.permission }
        return snapshot
    }
    func send(_ action: Action) {
        switch action {
        case .volume(let v): snapshot.volume = v
        case .pause: snapshot.state = .paused
        case .play: snapshot.state = .playing
        }
    }
}
let pair = [(Session(),Simulator(1,80)),(Session(),Simulator(2,6300))]
func sample(_ time: Double, _ output: Bool?) {
    for (session,player) in pair {
        do {
            _ = try session.update(player,output:output,release:false,now:{time},current:{true})
        } catch { precondition(player.denied) }
    }
}
sample(0,true); sample(1,true)
precondition(pair.map { $0.1.snapshot.volume } == [40,3150])
sample(2,true)
precondition(pair.allSatisfy { $0.0.owned && $0.1.snapshot.state == .paused })
sample(3,false); sample(6,false); sample(8,false)
precondition(pair.map { $0.1.snapshot.volume } == [80,6300])
pair[1].1.denied = true
sample(9,true); sample(11,true)
precondition(pair[0].1.snapshot.state == .paused && pair[1].1.snapshot.volume == 6300)
pair[1].1.denied = false
sample(12,true); sample(14,true)
pair[1].1.snapshot = Snapshot(pid:2,track:"New song",volume:1000,state:.paused)
sample(15,false); sample(18,false); sample(20,false)
precondition(pair[1].1.snapshot.state == .paused && pair[1].1.snapshot.volume == 1000)
precondition(pair[0].1.snapshot.state == .playing && pair[0].1.snapshot.volume == 80)
print("PASS: dual sessions, independent restoration, access failure, track change and AX field parsing")
