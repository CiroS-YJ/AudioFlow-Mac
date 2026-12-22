import AppKit

// Exit before creating NSApplication, a worker, or any music controller.
if CommandLine.arguments.dropFirst().first == "--observe" {
    guard CommandLine.arguments.count == 3, let seconds = Int(CommandLine.arguments[2]),
          (1...300).contains(seconds) else {
        FileHandle.standardError.write(Data("AudioFlow --observe 1...300\n".utf8))
        exit(64)
    }
    let selected = Set(UserDefaults.standard.stringArray(forKey: "players") ?? [])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let end = ProcessInfo.processInfo.systemUptime + Double(seconds)
    repeat {
        var line = try encoder.encode(Output.sample(selected))
        line.append(10)
        try FileHandle.standardOutput.write(contentsOf: line)
        Thread.sleep(forTimeInterval: 0.2)
    } while ProcessInfo.processInfo.systemUptime < end
    exit(0)
}

final class Menu: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let status = NSMenuItem(), toggle = NSMenuItem()
    let observe = NSMenuItem(), sources = NSMenuItem()
    var observing = false
    let lanes = [Lane(apple), Lane(cloud)]
    let queue = DispatchQueue(label: "AudioFlow.output")
    var owned: Bool { lanes.contains { $0.owned } }
    var releasing = false
    var selected = Set(UserDefaults.standard.stringArray(forKey: "players") ?? [])
    var enabled = false, busy = false, quitting = false
    var timer: Timer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        item.menu = menu
        item.button?.image = NSImage(systemSymbolName: "waveform.circle", accessibilityDescription: "AudioFlow")
        func add(_ row: NSMenuItem, _ title: String, _ action: Selector? = nil) {
            row.title = title
            row.target = self
            row.action = action
            menu.addItem(row)
        }
        add(toggle, "自动暂停背景音乐", #selector(change))
        add(observe, "仅观察音频输出", #selector(change))
        add(status, "已关闭")
        add(sources, "实时来源")
        sources.submenu = NSMenu()
        sources.isHidden = true
        menu.addItem(.separator())
        add(NSMenuItem(), "背景音乐应用")
        for (id,title) in [(apple,"Apple Music"), (cloud,"网易云音乐")] {
            let row = NSMenuItem()
            row.representedObject = id
            row.state = selected.contains(id) ? .on : .off
            add(row,title,#selector(change))
        }
        for lane in lanes {
            add(lane.row,"")
            lane.row.isHidden = true
        }
        menu.addItem(.separator())
        add(NSMenuItem(),"退出 AudioFlow",#selector(quit))
        refresh()
    }
    @objc func change(_ row: NSMenuItem) {
        forceQuit = false
        row.state = row.state == .on ? .off : .on
        if let id = row.representedObject as? String {
            if row.state == .on { selected.insert(id) } else { selected.remove(id) }
            UserDefaults.standard.set(Array(selected), forKey:"players")
        } else if row === observe {
            observing.toggle()
            if observing { enabled = false; toggle.state = .off }
        } else {
            enabled.toggle()
            if enabled { observing = false; observe.state = .off }
        }
        refresh()
    }
    @objc func refresh() {
        timer?.invalidate()
        guard !busy else { return }
        busy = true
        queue.async { [selected, enabled, observing] in
            let sample = observing || (enabled && !selected.isEmpty) ? Output.sample(selected) : nil
            let message = sample.map { sample in
                (observing ? "仅观察 · " : "") + (sample.running == nil ? "输出未知，暂缓控制" :
                    sample.running == true ? "检测到其他应用输出" : "无其他应用输出")
            } ?? (enabled ? "请选择背景音乐" : "已关闭")
            let lines = sample?.menuLines ?? []
            DispatchQueue.main.async {
                self.busy = false
                self.status.title = message
                if selected != self.selected || enabled != self.enabled || observing != self.observing { self.refresh(); return }
                self.sources.isHidden = sample == nil
                if let menu = self.sources.submenu {
                    let titles = lines.isEmpty ? [sample?.running == nil ? "检测未知" : "暂无输出"] : lines
                    if titles != menu.items.map({ $0.title }) {
                        menu.removeAllItems()
                        for title in titles { menu.addItem(withTitle:title, action:nil, keyEquivalent:"") }
                    }
                }
                if self.quitting {
                    self.finishQuit()
                    return
                }
                if !enabled && !observing && !self.owned && !self.lanes.contains(where: { $0.busy }) {
                    for lane in self.lanes { lane.row.isHidden = true }
                    return
                }
                for lane in self.lanes {
                    lane.step(enabled:enabled && selected.contains(lane.id),output:sample?.running) {
                        if self.quitting { self.finishQuit() }
                    }
                }
                guard observing || enabled || self.owned || self.lanes.contains(where: { $0.busy }) else { return }
                let delay = self.owned ? 0.05 : 0.2
                let timer = Timer(timeInterval: delay, target: self, selector: #selector(self.refresh), userInfo:nil, repeats:false)
                self.timer = timer
                RunLoop.main.add(timer, forMode:.common)
            }
        }
    }
    func finishQuit() {
        guard quitting, !busy, !lanes.contains(where: { $0.busy }) else { return }
        if !releasing && owned {
            releasing = true
            for lane in lanes where lane.owned {
                lane.step(enabled:false,output:nil) { self.finishQuit() }
            }
            return
        }
        quitting = false
        releasing = false
        if owned {
            status.title = "解除控制失败，再次退出将停止重试"
            forceQuit = true
        }
        NSApp.reply(toApplicationShouldTerminate: !owned)
    }
    var forceQuit = false
    @objc func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if forceQuit && !busy { return .terminateNow }
        if !enabled && !busy && !owned && !lanes.contains(where: { $0.busy }) { return .terminateNow }
        observing = false
        observe.state = .off
        quitting = true
        enabled = false
        toggle.state = .off
        refresh()
        return .terminateLater
    }
}
let delegate = Menu()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
