import AppKit
import ServiceManagement

// Handle explicit maintenance commands before creating the status item or audio queues.
if let command = CommandLine.arguments.dropFirst().first,
   command == "--login-status" || command == "--login-enable" {
    let app = Bundle.main.bundleURL
    guard CommandLine.arguments.count == 2,
          app.path == "/Applications/AudioFlow.app",
          app.resolvingSymlinksInPath().path == app.path,
          Bundle.main.executableURL?.path == app.path + "/Contents/MacOS/AudioFlow" else {
        print("AudioFlow must be installed in /Applications")
        exit(64)
    }
    let login = LoginItem.main
    if command == "--login-enable" {
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        check.arguments = ["--verify", "--deep", "--strict", app.path]
        try check.run()
        check.waitUntilExit()
        guard check.terminationStatus == 0 else { exit(65) }
        if case .failed(let reason) = login.enable() { print(reason) }
    }
    let status = login.status()
    switch status {
    case .enabled: print("enabled", app.path)
    case .requiresApproval: print("requiresApproval", app.path)
    case .notRegistered: print("notRegistered", app.path)
    case .notFound: print("notFound", app.path)
    @unknown default: print("unknown", app.path)
    }
    exit(command == "--login-enable" && status != .enabled ? 1 : 0)
}

// Manual non-UI check. Never mutes a source or forwards a captured sample.
if CommandLine.arguments.dropFirst().first == "--check-route" {
    print("AX", AXIsProcessTrusted())
    if NSRunningApplication.runningApplications(withBundleIdentifier:apple).first != nil {
        let target = NSAppleEventDescriptor(bundleIdentifier:apple)
        print("Music authorization",AEDeterminePermissionToAutomateTarget(target.aeDesc,typeWildCard,typeWildCard,false))
    }
    let sources = Output.sample([apple,cloud]).sources
    let matches = sources.filter { row in
        guard let id = row.bundle, let pid = row.pid, pid > 0 && pid <= Int32.max else { return false }
        if id == "com.apple.WebKit.GPU", let safari = NSRunningApplication.runningApplications(withBundleIdentifier:MediaApp.safari.rawValue).first {
            return MediaApp.safariOwns(pid,host:safari.processIdentifier)
        }
        return MediaApp(rawValue:id) != nil || id == "com.google.Chrome.helper"
    }
    guard let row = matches.first(where: { $0.running == true }) ?? matches.first, let pid = row.pid else {
        print("no eligible process"); exit(2)
    }
    let probe = TapRoute(pid:pid_t(pid),ordinary:row,diagnostic:true)
    do {
        try probe.start(silent:true)
        Thread.sleep(forTimeInterval:0.6)
        print("unmuted tap started, source running",row.running == true,"buffers",probe.receivedBuffers)
        probe.stop()
        exit(0)
    } catch {
        print("unmuted tap failed",error)
        exit(1)
    }
}

// This entry point does not request permissions or send playback commands.
if CommandLine.arguments.dropFirst().first == "--diagnose-cloud" {
    guard let target = NSRunningApplication.runningApplications(withBundleIdentifier:cloud).first else {
        print("网易云音乐未运行")
        exit(1)
    }
    do {
        let state = try ControlsMenu(target).read()
        print(state == .playing ? "播放中" : "已暂停")
        exit(0)
    } catch {
        print((error as? CloudFailure)?.rawValue ?? "读取失败")
        exit(1)
    }
}

// Exit before creating NSApplication, a worker, or any music controller.
// Local output flags only. No taps, Apple Events, identifiers or call metadata.
if CommandLine.arguments.dropFirst().first == "--observe-call" {
    guard CommandLine.arguments.count == 3, let seconds = Int(CommandLine.arguments[2]),
          (1...600).contains(seconds) else { exit(64) }
    let start = ProcessInfo.processInfo.systemUptime
    var last = ""
    repeat {
        let sample = Output.sample([apple, cloud])
        func flag(_ bundle: String) -> String {
            let rows = sample.sources.filter { $0.bundle == bundle }
            if rows.isEmpty { return sample.sources.isEmpty ? "unknown" : "absent" }
            if rows.contains(where: { $0.running == true }) { return "running" }
            return rows.contains(where: { $0.running == nil }) ? "unknown" : "stopped"
        }
        let line = "ringOutput=\(flag("com.apple.InCallService")) conferenceOutput=\(flag("com.apple.avconferenced")) musicOutput=\(flag(apple))"
        if line != last {
            let ms = Int((ProcessInfo.processInfo.systemUptime - start) * 1000)
            try FileHandle.standardOutput.write(contentsOf: Data("\(ms)ms \(line)\n".utf8))
            last = line
        }
        Thread.sleep(forTimeInterval: 0.2)
    } while ProcessInfo.processInfo.systemUptime - start < Double(seconds)
    exit(0)
}

if CommandLine.arguments.dropFirst().first == "--observe" {
    guard CommandLine.arguments.count == 3, let seconds = Int(CommandLine.arguments[2]),
          (1...300).contains(seconds) else {
        FileHandle.standardError.write(Data("AudioFlow --observe 1...300\n".utf8))
        exit(64)
    }
    let selected = Set(UserDefaults.standard.stringArray(forKey: "players") ?? [])
    let mirror = MirrorMonitor()
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .millisecondsSince1970
    let end = ProcessInfo.processInfo.systemUptime + Double(seconds)
    repeat {
        var line = try encoder.encode(mirror.apply(Output.sample(selected)))
        line.append(10)
        try FileHandle.standardOutput.write(contentsOf: line)
        Thread.sleep(forTimeInterval: 0.2)
    } while ProcessInfo.processInfo.systemUptime < end
    mirror.stop()
    exit(0)
}

final class Menu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let loginRow = NSMenuItem()
    let login = LoginItem.main

    // AudioFlow has only a status menu. Never present it automatically at login.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }
    func application(_ app: NSApplication, shouldRestoreApplicationState coder: NSCoder) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        item.button?.performClick(nil)
        return false
    }

    func menuWillOpen(_ menu: NSMenu) {
        loginRow.state = login.enabled ? .on : .off
    }

    @objc func toggleLogin() {
        let result = login.toggle()
        loginRow.state = login.enabled ? .on : .off
        let alert = NSAlert()
        switch result {
        case .done: return
        case .approval:
            alert.messageText = "请在系统设置的登录项中允许 AudioFlow 开机自动启动"
            alert.addButton(withTitle: "打开登录项设置")
            alert.addButton(withTitle: "取消")
            if alert.runModal() == .alertFirstButtonReturn { login.openSettings() }
        case .failed(let reason):
            alert.messageText = "无法更改开机自动启动"
            alert.informativeText = reason
            alert.runModal()
        }
        loginRow.state = login.enabled ? .on : .off
    }

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let status = NSMenuItem(), toggle = NSMenuItem()
    let observe = NSMenuItem(), sources = NSMenuItem()
    let adaptiveToggle = NSMenuItem(), adaptiveStatus = NSMenuItem()
    let audioQueue = DispatchQueue(label:"AudioFlow.adaptive")
    let adaptive = Adaptive()
    var generation = 0

    var processing = Processing()
    var enabled: Bool { processing.pause }
    var pendingPoll: DispatchWorkItem?

    func applyProcessing() {
        toggle.state = enabled ? .on : .off
        let on = processing.loudness
        guard on != (adaptiveToggle.state == .on) else { return }
        pendingPoll?.cancel()
        pendingPoll = nil
        generation += 1
        adaptiveToggle.state = on ? .on : .off
        adaptiveStatus.isHidden = !on
        adaptiveStatus.title = "等待播放"
        audioQueue.async { self.adaptive.stop() }
        pollAdaptive(generation)
    }
    func pollAdaptive(_ ticket: Int) {
        guard generation == ticket else { return }
        processing.poll {
            let work = DispatchWorkItem {
                let text = self.adaptive.tick(Output.sample([apple,cloud]).sources)
                DispatchQueue.main.async {
                    guard ticket == self.generation else { return }
                    self.adaptiveStatus.title = text
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.2) { self.pollAdaptive(ticket) }
                }
            }
            pendingPoll = work
            audioQueue.async(execute: work)
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        generation += 1
        pendingPoll?.cancel()
        queue.sync { mirror.stop() }
        audioQueue.sync { adaptive.stop() }
    }
    var observing = false
    let mirror = MirrorMonitor()
    let lanes = [Lane(apple), Lane(cloud)]
    let queue = DispatchQueue(label: "AudioFlow.output")
    var owned: Bool { lanes.contains { $0.owned } }
    var releasing = false
    var selected = Set(UserDefaults.standard.stringArray(forKey: "players") ?? [])
    var busy = false, quitting = false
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
        add(adaptiveToggle,"自适应响度",#selector(change))
        add(adaptiveStatus,"等待播放")
        adaptiveStatus.isHidden = true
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
        menu.delegate = self
        add(loginRow, "开机自动启动", #selector(toggleLogin))
        add(NSMenuItem(),"退出 AudioFlow",#selector(quit))
        applyProcessing()
        refresh()
    }
    @objc func change(_ row: NSMenuItem) {
        forceQuit = false
        let on = row.state != .on
        if let id = row.representedObject as? String {
            row.state = on ? .on : .off
            if on { selected.insert(id) } else { selected.remove(id) }
            UserDefaults.standard.set(Array(selected), forKey:"players")
        } else if row === observe {
            observing = on
            if observing { processing.suspend() }
        } else {
            if row === adaptiveToggle { processing.chooseLoudness(on) }
            else if row === toggle { processing.choosePause(on) }
            if on { observing = false }
        }
        observe.state = observing ? .on : .off
        applyProcessing()
        refresh()
    }
    @objc func refresh() {
        timer?.invalidate()
        guard !busy else { return }
        busy = true
        queue.async { [selected, enabled, observing, mirror] in
            let sample: Output.Sample?
            if observing || (enabled && !selected.isEmpty) {
                sample = mirror.apply(Output.sample(selected))
            } else {
                mirror.stop()
                sample = nil
            }
            let monitoring = mirror.monitoring
            let message = sample.map { sample in
                (observing ? "仅观察 · " : "") + (sample.running == nil ? "输出未知，暂缓控制" :
                    sample.running == true ? "检测到其他应用输出" : "无其他应用输出")
            } ?? (enabled ? "请选择背景音乐" : "背景音乐控制已关闭")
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
                    lane.step(enabled:self.processing.controls(lane.id, selected: selected),output:sample?.running) {
                        if self.quitting { self.finishQuit() }
                    }
                }
                guard observing || enabled || self.owned || self.lanes.contains(where: { $0.busy }) else { return }
                let delay = self.owned || monitoring ? 0.05 : 0.2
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
        let wasEnabled = enabled
        processing.suspend()
        applyProcessing()
        if forceQuit && !busy { return .terminateNow }
        if !wasEnabled && !busy && !owned && !lanes.contains(where: { $0.busy }) { return .terminateNow }
        observing = false
        observe.state = .off
        quitting = true
        refresh()
        return .terminateLater
    }
}
let delegate = Menu()
NSApplication.shared.delegate = delegate
NSApplication.shared.run()
