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

precondition(CloudFields.controls("Controls") && CloudFields.controls("控制"))
precondition(!CloudFields.controls("Window"))

final class FakeMenu: CloudMenu {
    var state: Transport = .playing
    var song = "A"
    var commands: [Transport] = []
    var failed = false
    func read() throws -> Transport {
        if failed { throw CloudFailure.menu }
        return state
    }
    func change(from expected: Transport) throws {
        precondition(state == expected)
        commands.append(expected)
        state = state == .playing ? .paused : .playing
    }
}
final class FakeRoute: GainRoute {
    var active = false, up = false, done = false, failed = false
    var starts = [Bool]()
    var checks = 0
    func start(silent: Bool) throws {
        precondition(!active)
        starts.append(silent)
        active = true
        done = false
        up = !silent
        if failed { throw RouteError.permission }
    }
    func target(up: Bool) { self.up = up; done = false }
    func reached(up: Bool) throws -> Bool {
        checks += 1
        if failed { throw RouteError.output }
        return self.up == up && done
    }
    func stop() { active = false }
}
func exerciseCloud() throws {
    let m = FakeMenu(), g = FakeRoute()
    var session = CloudSession(menu:m,route:g)
    func step(_ time: Double, _ other: Bool?, release: Bool = false) throws {
        _ = try session.update(output:other,release:release,now:time,current:{true})
    }
    m.state = .paused
    try step(0,true)
    precondition(g.starts.isEmpty)
    m.state = .playing
    try step(1,true)
    g.done = true
    try step(3,true)
    precondition(m.state == .paused && !g.active && session.owned)
    m.song = "B"
    try step(4,false); try step(6.99,false); try step(7,true); try step(8,false)
    try step(10,nil); try step(11,false); try step(13.99,false)
    precondition(m.commands == [.playing])
    try step(14,false)
    precondition(m.song == "B" && m.state == .playing && g.starts == [false,true] && g.up)
    try step(15,true)
    precondition(!g.up && g.starts.count == 2)
    g.done = true
    try step(17,true)
    m.state = .playing
    try step(18,true); try step(20,true)
    precondition(!session.owned && !g.active && m.commands.count == 3)
    try step(21,false); try step(24,false)
    try step(25,true); g.done = true; try step(27,true)
    try step(28,nil,release:true)
    precondition(m.state == .playing && !session.owned && !g.active)
    try step(29,true); g.done = true; try step(31,true)
    session = CloudSession(menu:m,route:g)
    try step(32,false); try step(36,false)
    precondition(m.state == .paused && !session.owned)
    m.state = .playing
    g.failed = true
    do { try step(37,true); preconditionFailure() } catch RouteError.permission {}
    precondition(!g.active && !session.owned)
    g.failed = false
    try step(38,false); try step(41,false); try step(42,true)
    g.failed = true
    do { try step(43,true); preconditionFailure() } catch RouteError.output {}
    precondition(!g.active && !session.owned && m.state == .playing)
    g.failed = false
    try step(44,false); try step(47,false); try step(48,true)
    m.failed = true
    do { try step(49,true); preconditionFailure() } catch CloudFailure.menu {}
    precondition(!g.active)
    print("PASS: Cloud pause ownership, new song, manual play, restart, unknown, release, route and menu failures")
}
try exerciseCloud()
let sources = [
    Output.Source(object:21,pid:111,bundle:cloud,running:true,excluded:true),
    Output.Source(object:22,pid:222,bundle:cloud+".helper.renderer",running:true,excluded:true),
    web, music, helper
]
precondition(TapRoute.targets(sources,pid:111) == [21,22])
precondition(TapRoute.targets(sources,pid:333).isEmpty)
precondition(Output.Sample(Array(sources.prefix(2))).running == false)

// Regression: the paused player cannot supply its first frame before Play.
func resumeChecks() throws {
    for mode in 0...5 {
        let m = FakeMenu(), g = FakeRoute(), s = CloudSession(menu:m,route:g)
        @discardableResult func step(_ t: Double, _ signal: Bool? = false) throws -> String {
            try s.update(output:signal,release:false,now:t,current:{true})
        }
        try step(0,true); g.done = true; try step(2,true)
        try step(4.36); try step(7.35)
        precondition(m.state == .paused && !g.active)
        let previous = g.checks
        if mode == 1 || mode == 2 || mode == 3 {
            g.failed = true
            let warning = try step(7.37)
            g.failed = false
            let retained = try step(7.7)
            precondition(warning.contains("设备准备失败") && warning == retained && !g.active && s.owned)
            if mode == 2 {
                m.state = .playing
                try step(8.4)
                precondition(!s.owned && !g.active && m.commands.count == 1)
                continue
            }
            if mode == 3 {
                try step(8,true); try step(8.4); try step(11.39)
                precondition(m.state == .paused)
                try step(11.41)
            } else { try step(8.4) }
        } else if mode == 4 {
            m.failed = true
            let error = try step(7.37)
            precondition(error.contains("恢复菜单失败") && s.owned && !g.active)
            m.failed = false
            try step(8.4)
        } else { try step(7.37) }
        precondition(m.state == .playing && m.commands == [.playing,.paused])
        precondition(g.checks == previous && g.active && g.up && !g.done)
        if mode == 5 {
            g.failed = true
            let error = try step(9.4)
            let retained = try step(10)
            precondition(error.contains("渐入中断") && retained == error && !g.active && !s.owned)
        } else {
            g.done = true
            try step(14)
            precondition(!g.active && !s.owned && m.commands.count == 2)
        }
    }
    let applePlayer = Fake()
    applePlayer.silence()
    applePlayer.step(4.36,false); applePlayer.step(7.359,false)
    precondition(applePlayer.value.state == .paused)
    applePlayer.step(7.361,false)
    precondition(applePlayer.value.state == .playing && applePlayer.value.volume == 0)
    applePlayer.step(8.361,false)
    precondition(applePlayer.value.volume == 40)
    applePlayer.step(9.362,false)
    precondition(applePlayer.value.volume == 80 && !applePlayer.control.owned)
    print("PASS: Play before first frame, retained retry diagnostics, takeover, output restart, failed callback release, Apple Music 3+2s")
}
try resumeChecks()

precondition(MediaApp.classify(web, safariOwner:{ _ in false }) == nil)
precondition(MediaApp.classify(web, safariOwner:{ $0 == 11 }) == .safari)
precondition(MediaApp.classify(helper,safariOwner:{ _ in false }) == nil)
precondition(MediaApp.hasService("  11   -   com.apple.WebKit.GPU.test",pid:11))
precondition(!MediaApp.hasService("111 - com.apple.WebKit.GPU.test",pid:11))
for id in [apple,cloud,cloud+".helper","com.apple.systemsoundserver","com.apple.WebKit.WebContent"] {
    let row = Output.Source(object:2,pid:5,bundle:id,running:true,excluded:false)
    precondition(MediaApp.classify(row,safariOwner:{ _ in true }) == nil)
}
for id in ["com.google.Chrome.helper","com.colliderli.iina","com.google.Chrome","com.apple.Safari"] {
    let row = Output.Source(object:2,pid:5,bundle:id,running:true,excluded:false)
    precondition(MediaApp.classify(row,safariOwner:{ _ in false }) != nil)
}
precondition(transition(sameKey:true,sameWindow:false,samePage:false) == .keep)
precondition(transition(sameKey:false,sameWindow:false,samePage:true) == .uncertain)
precondition(transition(sameKey:false,sameWindow:true,samePage:false) == .uncertain)
precondition(transition(sameKey:false,sameWindow:true,samePage:true) == .reset)
print("PASS: active allowlist, Safari service ownership, same file across windows, ambiguous switches")

func safariSwitches() {
    let quiet = SafariTab(selected:false,indicator:nil)
    let playing = SafariTab(selected:true,indicator:"Mute This Tab")
    let background = SafariTab(selected:false,indicator:"Mute Tab")
    precondition(SafariTab.soleEmitter([playing]))
    precondition(!SafariTab.soleEmitter([SafariTab(selected:true,indicator:nil)]))
    precondition(!SafariTab.soleEmitter([]))
    precondition(SafariTab.soleEmitter([quiet,quiet,playing]))
    precondition(SafariTab.soleEmitter([SafariTab(selected:true,indicator:"静音此标签页"),quiet]))
    for action in ["Mute Other Tab","Mute Other Tabs","Unmute This Tab","Mute All Tabs",""] {
        precondition(!SafariTab.soleEmitter([quiet,SafariTab(selected:true,indicator:action)]))
    }
    precondition(!SafariTab.soleEmitter([playing,background]))
    precondition(!SafariTab.soleEmitter([quiet,quiet]))
    precondition(!SafariTab.soleEmitter([playing,playing]))
    var gate = SafariGate()
    var previous: String?
    func step(_ key: String, _ expected: Transition, _ signal: SafariSignal = .selectedOnly, same: Bool = true) {
        let result = gate.decide(key:key,previous:previous,signal:signal,sameWindow:same)
        precondition(result == expected)
        if result == .reset { previous = key }
    }
    step("yt",.uncertain,.fullscreen)
    step("yt",.uncertain)
    step("yt",.reset)
    step("yt",.keep)
    step("yt",.uncertain,.unknown)
    step("yt",.keep)
    step("bv",.uncertain,.unknown)
    step("yt",.keep)
    step("bv",.uncertain)
    step("yt",.keep)
    step("bv",.uncertain)
    step("bv",.uncertain,.unknown)
    step("bv",.uncertain)
    step("bv",.reset)
    step("bv",.keep,.fullscreen,same:false)
    step("yt",.uncertain,.fullscreen,same:false)
    step("bv",.keep)
    step("yt",.uncertain,same:false)
    step("yt",.uncertain)
    step("yt",.reset)
    step("yt",.keep)
    print("PASS: Safari sole emitter, background, overlap, quick switches, pause/seek, fullscreen, reverse")
}
safariSwitches()
