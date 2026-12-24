import AppKit
import ApplicationServices

enum CloudFailure: String, Error {
    case permission = "请在辅助功能中允许 AudioFlow"
    case changed = "播放状态变化，已让出控制"
    case write = "菜单操作未确认，请检查播放器"
    case menu = "无法确认 Controls 菜单的播放状态"
}

enum CloudFields {
    static func controls(_ title: String) -> Bool {
        ["controls","控制","播放控制"].contains(title.lowercased())
    }
    static func transport(_ title: String) -> Transport? {
        switch title.lowercased().trimmingCharacters(in:.whitespacesAndNewlines) {
        case "暂停","pause": return .playing
        case "播放","play","继续播放","resume": return .paused
        default: return nil
        }
    }
}

protocol CloudMenu: AnyObject {
    func read() throws -> Transport
    func change(from state: Transport) throws
}

final class ControlsMenu: CloudMenu {
    private let application: NSRunningApplication
    private let root: AXUIElement
    init(_ app: NSRunningApplication) {
        application = app
        root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root,0.15)
    }
    private func get<T>(_ node: AXUIElement, _ key: String) -> T? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success else { return nil }
        return result as? T
    }
    private func inspect() throws -> (Transport,AXUIElement) {
        guard AXIsProcessTrusted() else { throw CloudFailure.permission }
        guard !application.isTerminated, application.bundleIdentifier == cloud,
              let bar: AXUIElement = get(root,"AXMenuBar"),
              let items: [AXUIElement] = get(bar,"AXChildren") else { throw CloudFailure.menu }
        let controls = items.filter { CloudFields.controls(get($0,"AXTitle") ?? "") }
        guard controls.count == 1, let menus: [AXUIElement] = get(controls[0],"AXChildren"),
              menus.count == 1, let actions: [AXUIElement] = get(menus[0],"AXChildren")
        else { throw CloudFailure.menu }
        let matches = actions.compactMap { node -> (Transport,AXUIElement)? in
            guard let state = CloudFields.transport(get(node,"AXTitle") ?? ""),
                  get(node,"AXEnabled") as Bool? == true else { return nil }
            return (state,node)
        }
        guard matches.count == 1 else { throw CloudFailure.menu }
        return matches[0]
    }
    func read() throws -> Transport { try inspect().0 }
    func change(from state: Transport) throws {
        let (actual,item) = try inspect()
        guard actual == state else { throw CloudFailure.changed }
        guard AXUIElementPerformAction(item,"AXPress" as CFString) == .success else { throw CloudFailure.write }
        for _ in 0..<16 {
            Thread.sleep(forTimeInterval:0.025)
            if let result = try? read(), result != state { return }
        }
        throw CloudFailure.write
    }
}

// Only a confirmed Pause issued by this session grants the right to Play.
// No song identifier and no player volume are needed.
final class CloudSession {
    private enum Phase { case idle, down, paused, up, yielded }
    private var phase = Phase.idle
    private var quiet: Double?
    private var failure: String?
    private var retryAfter = 0.0
    private var attempts = 0
    private func clearFailure() {
        failure = nil
        retryAfter = 0
        attempts = 0
    }
    private let menu: CloudMenu
    private let route: GainRoute
    var owned: Bool { phase == .down || phase == .up || phase == .paused }

    init(menu: CloudMenu, route: GainRoute) {
        self.menu = menu
        self.route = route
    }
    deinit { route.stop() }

    func update(output: Bool?, release: Bool, now: Double, current: () -> Bool) throws -> String {
        if output != false { quiet = nil }
        else if quiet == nil { quiet = now }
        let restore = quiet.map { now - $0 >= 3 } ?? false
        if release && phase != .paused {
            route.stop()
            phase = .idle
            clearFailure()
            quiet = nil
            return ""
        }
        if phase == .yielded {
            if restore && now >= retryAfter { phase = .idle; clearFailure() }
            else { return failure ?? "已让出控制" }
        }
        do {
            let state = try menu.read()
            guard current() else { quiet = nil; return "等待更新" }
            if phase == .paused && state != .paused || (phase == .down || phase == .up) && state != .playing {
                route.stop()
                clearFailure()
                phase = release ? .idle : .yielded
                return release ? "" : "已让出控制"
            }
            if release {
                try menu.change(from:.paused)
                phase = .idle
                clearFailure()
                quiet = nil
                return ""
            }
            guard let output else {
                if phase == .down || phase == .up { route.stop(); phase = .idle }
                return "等待输出检测"
            }
            switch phase {
            case .idle:
                guard output && state == .playing else { return state == .playing ? "播放中" : "已暂停" }
                try route.start(silent:false)
                guard current(), try menu.read() == .playing else {
                    route.stop()
                    return "等待更新"
                }
                route.target(up:false)
                phase = .down
            case .down:
                if try route.reached(up:false) && current() {
                    try menu.change(from:.playing)
                    phase = .paused
                    clearFailure()
                    route.stop()
                    return "已自动暂停"
                }
            case .paused:
                if let failure, now < retryAfter || !restore { return failure }
                guard restore else {
                    if let quiet {
                        return "已自动暂停 · 还有 " + String(max(1,Int(ceil(3 - (now - quiet))))) + " 秒恢复"
                    }
                    return "已自动暂停 · 等待其他输出停止"
                }
                // The tap is initialized at zero. Only check render progress
                // after Play, never require pre-existing audio to issue it.
                try route.start(silent:true)
                guard current() else {
                    route.stop()
                    quiet = nil
                    return "输出已变化，重新等待"
                }
                try menu.change(from:.paused)
                phase = .up
                clearFailure()
                route.target(up:true)
            case .up:
                if output {
                    route.target(up:false)
                    phase = .down
                } else if try route.reached(up:true) {
                    route.stop()
                    phase = .idle
                    return "播放中"
                }
            case .yielded: break
            }
            return phase == .down ? "渐隐中" : "渐入中"
        } catch {
            route.stop()
            let reason = (error as? RouteError)?.rawValue ?? (error as? CloudFailure)?.rawValue ?? "未知错误"
            if phase == .paused && !release {
                // Only an output change or unknown detection invalidates quiet.
                // Retain ownership, but always re-check the menu before retry.
                if let failure, now < retryAfter { return failure }
                attempts += 1
                retryAfter = now + min(5, Double(attempts))
                let stage = error is RouteError ? "渐入设备准备失败" : "恢复菜单失败"
                let detail = "\(stage)（\(attempts)）· \(reason)"
                failure = detail
                return detail
            }
            if phase == .up {
                let detail = "已发播放，渐入中断 · " + reason
                failure = detail
                phase = .yielded
                retryAfter = now + 10
                return detail
            }
            quiet = nil
            failure = reason
            if phase != .paused && !(phase == .idle && error is CloudFailure) { phase = .yielded }
            throw error
        }
    }
}
