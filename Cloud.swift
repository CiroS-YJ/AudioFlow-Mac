import AppKit
import ApplicationServices

enum CloudFailure: String, Error {
    case permission = "请在系统设置 → 隐私与安全性 → 辅助功能中允许 AudioFlow"
    case state = "未找到明确的播放或暂停操作"
    case track = "无法识别当前曲目，请显示播放器窗口"
    case level = "未找到可读写的音量滑块，请展开音量控件"
    case changed = "播放状态或曲目已变化，暂停控制"
    case write = "操作未得到确认，请检查播放器"
}

enum CloudFields {
    static func transport(_ title: String) -> Transport? {
        let word = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if ["暂停", "pause"].contains(word) { return .playing }
        if ["播放", "play", "继续播放", "resume"].contains(word) { return .paused }
        return nil
    }

    static func track(_ text: String, window: Bool = false) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["正在播放：","正在播放:", "Now Playing: ", "当前歌曲："] where text.hasPrefix(prefix) {
            let value = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        if window {
            var title = text
            for suffix in [" - 网易云音乐"," - NetEase Cloud Music"] where title.hasSuffix(suffix) {
                title.removeLast(suffix.count)
            }
            if title.contains(" - ") || title.contains(" — ") { return title }
        }
        return nil
    }

    static func scale(_ value: Double, min: Double, max: Double) -> Int? {
        guard min.isFinite, max.isFinite, (max-min).isFinite, max > min,
              value >= min, value <= max else { return nil }
        return Int(((value-min)/(max-min)*10000).rounded())
    }
}

private typealias AX = AXUIElement
private func attribute<T>(_ node: AX, _ key: String) -> T? {
    var result: CFTypeRef?
    guard AXUIElementCopyAttributeValue(node,key as CFString,&result) == .success else { return nil }
    return result as? T
}
private func text(_ node: AX, _ key: String) -> String { attribute(node,key) ?? "" }
private func label(_ node: AX) -> String {
    for key in ["AXTitle","AXDescription","AXHelp"] {
        let s = text(node,key)
        if !s.isEmpty { return s }
    }
    return ""
}

final class Cloud {
    let pid: pid_t
    private let app: AX
    private var button: AX?
    private var slider: AX?
    private var song: (AX,String,Bool)?
    private var last: Snapshot?
    private var limits = (0.0,1.0)

    init(pid: pid_t) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.15)
    }

    private func title() -> String? {
        guard let (node,key,window) = song else { return nil }
        return CloudFields.track(text(node,key),window:window)
    }

    private func state() -> Transport? {
        guard let button else { return nil }
        return CloudFields.transport(label(button))
    }

    private func level() -> Int? {
        guard let slider, let v: NSNumber = attribute(slider,"AXValue") else { return nil }
        return CloudFields.scale(v.doubleValue,min:limits.0,max:limits.1)
    }

    // Only traverse this process. Never use the focused application, keyboard or pointer.
    private func discover() throws {
        button = nil
        slider = nil
        song = nil
        let windows: [AX] = attribute(app,"AXWindows") ?? []
        var pending: [AX] = []
        if let bar: AX = attribute(app,"AXMenuBar") { pending.append(bar) }
        pending += windows
        let deadline = ProcessInfo.processInfo.systemUptime + 1.2
        var index = 0
        while index < pending.count && index < 500 && ProcessInfo.processInfo.systemUptime < deadline {
            let node = pending[index]
            index += 1
            let role = text(node,"AXRole")
            if role == "AXMenuItem" || (role == "AXButton" && text(node,"AXIdentifier").lowercased().contains("playpause")) {
                let name = label(node)
                if CloudFields.transport(name) != nil && (role == "AXMenuItem" || button == nil) {
                    if role == "AXButton" || name == "暂停" || name == "播放" ||
                        ["pause","play","resume"].contains(name.lowercased()) {
                        button = node
                    }
                }
            }
            if role == "AXSlider" {
                let hints = ["AXTitle","AXDescription","AXHelp","AXIdentifier"].map { text(node,$0) }.joined().lowercased()
                var writable = DarwinBoolean(false)
                if (hints.contains("音量") || hints.contains("volume")),
                   AXUIElementIsAttributeSettable(node,"AXValue" as CFString,&writable) == .success,
                   writable.boolValue,
                   let lo: NSNumber = attribute(node,"AXMinValue"),
                   let hi: NSNumber = attribute(node,"AXMaxValue") {
                    limits = (lo.doubleValue,hi.doubleValue)
                    slider = node
                }
            }
            if ["AXWindow","AXMenuItem","AXStaticText","AXGroup"].contains(role) {
                for key in ["AXTitle","AXValue","AXDescription"] {
                    let window = role == "AXWindow"
                    if CloudFields.track(text(node,key),window:window) != nil { song = (node,key,window); break }
                }
            }
            if button != nil && slider != nil && song != nil { break }
            if ["AXTable","AXOutline","AXList","AXWebArea","AXStaticText"].contains(role) { continue }
            let children: [AX] = attribute(node,"AXChildren") ?? []
            pending.append(contentsOf: children.prefix(max(0,500-pending.count)))
        }
    }

    func read() throws -> Snapshot {
        guard AXIsProcessTrusted() else { throw CloudFailure.permission }
        if state() == nil || title() == nil || level() == nil { try discover() }
        guard let state = state() else { throw CloudFailure.state }
        guard let track = title() else { throw CloudFailure.track }
        guard let volume = level() else { throw CloudFailure.level }
        let result = Snapshot(pid:pid,track:track,volume:volume,state:state)
        last = result
        return result
    }

    func send(_ action: Action) throws {
        guard var before = last, title() == before.track, state() == before.state,
              level() == before.volume else { throw CloudFailure.changed }
        switch action {
        case .volume(let v):
            guard let slider, (0...10000).contains(v) else { throw CloudFailure.level }
            let raw = limits.0 + Double(v)/10000 * (limits.1-limits.0)
            guard AXUIElementSetAttributeValue(slider,"AXValue" as CFString,NSNumber(value:raw)) == .success
            else { throw CloudFailure.write }
            before.volume = v
        case .pause, .play:
            guard let button, before.state == (action == .pause ? .playing : .paused) else { throw CloudFailure.changed }
            guard AXUIElementPerformAction(button,"AXPress" as CFString) == .success else { throw CloudFailure.write }
            before.state = action == .pause ? .paused : .playing
        }
        for _ in 0..<8 {
            if state() == before.state && level() == before.volume && title() == before.track {
                last = before
                return
            }
            Thread.sleep(forTimeInterval:0.015)
        }
        throw CloudFailure.write
    }
}
