import AppKit

let apple = "com.apple.Music", cloud = "com.netease.163music"
protocol Player: AnyObject {
    var pid: pid_t { get }
    func read() throws -> Snapshot
    func send(_ action: Action) throws
}
extension Music: Player {}


final class Session {
    private var control = Control()
    var owned: Bool { control.owned }

    func update(_ player: Player, output: Bool?, release: Bool, now: () -> Double,
                current: () -> Bool) throws -> String {
        do {
            let snapshot = try player.read()
            guard current() else { return "等待更新" }
            try control.tick(snapshot, output: output, time: now(), release: release) { action in
                guard current() else { throw CloudFailure.changed }
                try player.send(action)
            }
            if release { return "" }
            if control.owned { return snapshot.state == .paused ? "已自动暂停" : "正在调节音量" }
            return snapshot.state == .playing ? "播放中" : "未播放"
        } catch MusicConfirmation.pending {
            throw MusicConfirmation.pending
        } catch {
            control.lost()
            throw error
        }
    }

    func idle(output: Bool?, release: Bool) {
        control.idle(output:output,time:ProcessInfo.processInfo.systemUptime,release:release)
    }
    func lost() { control.lost() }
}

// Each player gets its own serial queue. Never enqueue a backlog of stale samples.
final class Lane {
    let id: String
    let row = NSMenuItem()
    let queue: DispatchQueue
    private var session = Session()
    private var player: Player?
    private var cloudSession: CloudSession?
    private var cloudApp: NSRunningApplication?
    private func pollCloud(_ output: Bool?, release: Bool, current: () -> Bool) -> String {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:cloud).first else {
            cloudSession = nil
            cloudApp = nil
            return release ? "" : "未运行"
        }
        if cloudApp != app || cloudApp?.isTerminated == true {
            cloudSession = CloudSession(menu:ControlsMenu(app),route:TapRoute(pid:app.processIdentifier))
            cloudApp = app
            nextRead = 0
        }
        let time = ProcessInfo.processInfo.systemUptime
        if time < nextRead && !release && output != nil { return message }
        do {
            let result = try cloudSession!.update(output:output,release:release,now:time,current:current)
            nextRead = 0
            return result
        } catch {
            nextRead = time + 1
            if let reason = error as? RouteError { return reason.rawValue }
            if let reason = error as? CloudFailure { return reason.rawValue }
            return "网易云控制失败"
        }
    }
    private var nextRead = 0.0
    private var message = ""
    private var generation = 0
    private var enabled = false
    private var signal: Bool?
    private(set) var busy = false
    private(set) var owned = false

    init(_ id: String) {
        self.id = id
        queue = DispatchQueue(label:"AudioFlow." + id)
    }

    private func poll(_ output: Bool?, release: Bool, current: () -> Bool) -> String {
        if id == cloud {
            if release && cloudSession?.owned != true {
                cloudSession = nil
                cloudApp = nil
                return ""
            }
            return pollCloud(output,release:release,current:current)
        }
        if release && !session.owned { session.idle(output:nil, release:true); return "" }
        if output == nil && !release { session.lost(); return "等待输出检测" }
        let now = ProcessInfo.processInfo.systemUptime
        if !release && now < nextRead {
            if !session.owned { session.idle(output:output, release:false) }
            return message
        }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier:id).first else {
            player = nil
            session = Session()
            nextRead = now + 0.5
            return release ? "" : "未运行"
        }
        let pid = app.processIdentifier
        if player?.pid != pid {
            player = Music(pid:pid)
            session = Session()
        }
        guard let player else { return "" }
        do {
            let result = try session.update(player,output:output,release:release,
                now:{ ProcessInfo.processInfo.systemUptime }, current:current)
            nextRead = session.owned ? 0 : now + 0.4
            return result
        } catch MusicConfirmation.pending {
            nextRead = 0
            return "命令已发送，正在核对播放状态"
        } catch {
            session.lost()
            nextRead = ProcessInfo.processInfo.systemUptime + 1
            if let reason = error as? CloudFailure { return reason.rawValue }
            let n = (error as NSError).code
            return n == -1743 ? "请在系统设置的自动化中允许控制音乐" : "读取或控制失败（\(n)）"
        }
    }

    func step(enabled: Bool, output: Bool?, complete: @escaping () -> Void) {
        if self.enabled != enabled || signal != output {
            generation += 1
            self.enabled = enabled
            signal = output
        }
        guard !busy else { return }
        busy = true
        let revision = generation
        queue.async { [self] in
            let result = poll(output,release:!enabled) {
                DispatchQueue.main.sync { self.generation == revision }
            }
            message = result
            let active = cloudSession?.owned ?? session.owned
            DispatchQueue.main.async { [self] in
                owned = active
                busy = false
                row.title = (id == apple ? "音乐 · " : "网易云 · ") + result
                row.isHidden = result.isEmpty
                complete()
            }
        }
    }
}
