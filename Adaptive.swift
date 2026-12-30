import AppKit
import CoreAudio

// Only the render thread touches filter history. Retain the meter across
// pauses even if Core Audio tears down the client's output stream.
final class Measurement {
  private var pointer: OpaquePointer?
  private var rate = 0.0
  private var mode: PlaybackPhase = .normal
  func select(_ next: PlaybackPhase) {
    mode = next
    if let pointer { AFMeterPhase(pointer, next.rawValue) }
  }
  func withdraw() {
    guard let pointer, mode != .normal, AFMeterDB10(pointer) != AF_MEASURING else { return }
    select(.bypass)
    // Let the render thread finish its existing 400 ms envelope before detaching.
    Thread.sleep(forTimeInterval: 0.41)
  }
  func prepare(_ rate: Double) throws -> OpaquePointer {
    if self.rate == rate, let pointer { return pointer }
    guard let next = AFMeterCreate(rate) else { throw RouteError.output }
    AFMeterRelease(pointer)
    AFMeterPhase(next, mode.rawValue)
    pointer = next
    self.rate = rate
    return next
  }
  func reset() { if let pointer { AFMeterReset(pointer) } }
  var status: String {
    guard let pointer else { return "等待播放" }
    if mode == .hold { return "等待播放状态" }
    if mode == .bypass { return "重新定位中，保留原声" }
    let value = AFMeterDB10(pointer)
    return value == AF_MEASURING ? "测量中" : String(format: "已调整 %+.1f dB", Double(value) / 10)
  }
  deinit { AFMeterRelease(pointer) }
}

enum MediaApp: String {
  case safari = "com.apple.Safari"
  case chrome = "com.google.Chrome"
  case iina = "com.colliderli.iina"
  var label: String {
    switch self {
    case .safari: return "Safari"
    case .chrome: return "Chrome"
    case .iina: return "IINA"
    }
  }
  static func classify(_ row: Output.Source, safariOwner: (UInt32) -> Bool) -> MediaApp? {
    guard row.decision == true, let id = row.bundle, let pid = row.pid,
      pid > 0, pid <= Int32.max
    else { return nil }
    if id == "com.apple.WebKit.GPU" { return safariOwner(pid) ? .safari : nil }
    if id == "com.google.Chrome.helper" { return .chrome }
    return MediaApp(rawValue: id)
  }

  // WebKit.GPU is shared by unrelated applications. Accept only a GPU
  // service actually registered in this Safari instance's launchd domain.
  static func hasService(_ listing: String, pid: UInt32) -> Bool {
    listing.split(separator: "\n").contains { line in
      let parts = line.split(whereSeparator: { $0.isWhitespace })
      return parts.count == 3 && UInt32(parts[0]) == pid
        && (parts[2] == "com.apple.WebKit.GPU" || parts[2].hasPrefix("com.apple.WebKit.GPU."))
    }
  }
  static func safariOwns(_ pid: UInt32, host: pid_t) -> Bool {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    process.arguments = ["print", "pid/\(host)"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return false }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return process.terminationStatus == 0
      && hasService(String(decoding: data, as: UTF8.self), pid: pid)
  }
}

struct Document {
  let key: String
  let window: AXUIElement
  let page: AXUIElement?
  let web: AXUIElement?

  static func current(_ app: MediaApp, pid: pid_t) -> Document? {
    guard AXIsProcessTrusted() else { return nil }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 0.15)
    guard let windows = readAX(root, "AXWindows") as? [AXUIElement], !windows.isEmpty else {
      return nil
    }
    // Never choose between two different documents by foreground order.
    var result: Document?
    for window in windows {
      let local = app == .iina
      let doc = (readAX(window, "AXDocument") as? String).flatMap { identify($0, local: local) }
      let page = local ? nil : webArea(window)
      let url = page.flatMap(areaURL).flatMap(video)
      if let doc, let url, doc != url { return nil }
      guard let key = doc ?? url else {
        if page != nil || readAX(window, "AXSubrole") as? String == "AXStandardWindow" {
          return nil
        }
        continue
      }
      if let result {
        guard local && result.key == key else { return nil }
      } else {
        result = Document(
          key: key, window: window,
          page: local ? nil : (app == .safari ? page : (selectedTab(window) ?? page)), web: page)
      }
    }
    return result
  }
}

enum Transition { case keep, reset, uncertain }
func transition(sameKey: Bool, sameWindow: Bool, samePage: Bool) -> Transition {
  if sameKey { return .keep }
  return sameWindow && samePage ? .reset : .uncertain
}

// The URL identifies the selected page, never the emitting tab on its own.
enum SafariSignal {
  case selectedOnly, fullscreen, unknown
}

struct SafariGate {
  private var pending: String?
  mutating func decide(
    key: String, previous: String?, signal: SafariSignal,
    sameWindow: Bool
  ) -> Transition {
    let candidate = pending
    pending = nil
    if signal == .fullscreen {
      return key == previous ? .keep : .uncertain
    }
    guard signal == .selectedOnly else { return .uncertain }
    if key == previous { return .keep }
    guard previous == nil || sameWindow else { return .uncertain }
    // Ignore transient AX snapshots while Safari replaces the web area.
    guard candidate == key else {
      pending = key
      return .uncertain
    }
    return .reset
  }
}
struct SafariTab {
  let selected: Bool
  let indicator: String?

  static func soleEmitter(_ tabs: [SafariTab]) -> Bool {
    let selected = tabs.filter(\.selected)
    guard selected.count == 1, let action = selected.first?.indicator,
      ["Mute This Tab", "静音此标签页"].contains(action)
    else { return false }
    return !tabs.contains { !$0.selected && $0.indicator != nil }
  }

  // Safari's compact tab strip exposes an AXTabButton per tab. In particular
  // the selected field can offer to mute OTHER tabs, even when it is silent.
  static func signal(_ window: AXUIElement) -> SafariSignal {
    if readAX(window, "AXSubrole") as? String == "AXDialog",
      readAX(window, "AXFullScreen") as? Bool == true
    {
      return .fullscreen
    }
    guard let children = readAX(window, "AXChildren") as? [AXUIElement],
      let toolbar = children.first(where: { readAX($0, "AXRole") as? String == "AXToolbar" })
    else { return .unknown }
    var queue = [toolbar]
    var standalone = [SafariTab]()
    for _ in 0..<48 {
      guard !queue.isEmpty else { break }
      let node = queue.removeFirst()
      guard let items = readAX(node, "AXChildren") as? [AXUIElement] else { continue }
      if readAX(node, "AXSubrole") as? String == "AXOpaqueProviderList" {
        var states = [SafariTab]()
        for item in items {
          guard readAX(item, "AXSubrole") as? String == "AXTabButton",
            let selected = readAX(item, "AXValue") as? Bool,
            let controls = readAX(item, "AXChildren") as? [AXUIElement], !controls.isEmpty
          else { return .unknown }
          var action: String?
          for control in controls {
            let id = readAX(control, "AXIdentifier") as? String ?? ""
            let audio = id.lowercased().contains("audio")
            guard audio || readAX(control, "AXRole") as? String == "AXButton" else { continue }
            let description = readAX(control, "AXDescription") as? String ?? ""
            guard audio || description.lowercased().contains("mute") || description.contains("静音")
            else { continue }
            guard action == nil else { return .unknown }
            action = description
          }
          states.append(SafariTab(selected: selected, indicator: action))
        }
        return soleEmitter(states) ? .selectedOnly : .unknown
      }
      // A single-tab window may expose the unified field directly.
      for item in items
      where readAX(item, "AXIdentifier") as? String == "UnifiedField._audioIndicator" {
        standalone.append(
          SafariTab(selected: true, indicator: readAX(item, "AXDescription") as? String))
      }
      queue += items.filter {
        let role = readAX($0, "AXRole") as? String
        return role == "AXGroup" || role == "AXOpaqueProviderGroup"
      }
    }
    guard queue.isEmpty, standalone.count == 1 else { return .unknown }
    return soleEmitter(standalone) ? .selectedOnly : .unknown
  }
}

// Serialized independently of background music and menu updates.
final class Adaptive {
  private struct Service: Hashable {
    let host: pid_t
    let pid, object: UInt32
  }
  private var owners = [Service: Bool]()
  private var active: UInt32?
  private var route: TapRoute?
  private var previous: Document?
  private var host: pid_t?
  private var meter = Measurement()
  private var locator = PlayerLocator()
  private var failure: String?
  private var safariGate = SafariGate()

  private func release() {
    route?.stop()
    route = nil
    active = nil
  }
  func stop() {
    release()
    previous = nil
    host = nil
    failure = nil
    safariGate = SafariGate()
    owners.removeAll()
    locator = PlayerLocator()
    meter = Measurement()
  }
  private func idle(_ reason: String, pending: Bool = false, conflict: Bool = true) -> String {
    if !pending { safariGate = SafariGate() }
    if active != nil && conflict { meter.withdraw() }
    release()
    return reason
  }
  func tick(_ rows: [Output.Source]) -> String {
    if let failure { return failure }
    owners = owners.filter { key, _ in
      rows.contains { $0.object == key.object && $0.running == true }
    }
    let candidates = rows.compactMap { row -> (Output.Source, MediaApp)? in
      let app = MediaApp.classify(row) { pid in
        guard
          let safari = NSRunningApplication.runningApplications(
            withBundleIdentifier: MediaApp.safari.rawValue
          ).first
        else { return false }
        let host = safari.processIdentifier
        let service = Service(host: host, pid: pid, object: row.object)
        if let cached = owners[service] { return cached }
        let valid = MediaApp.safariOwns(pid, host: host)
        if owners.count >= 32 { owners.removeAll() }
        owners[service] = valid
        return valid
      }
      return app.map { (row, $0) }
    }
    guard candidates.count == 1 else {
      return idle(candidates.isEmpty ? "等待播放" : "多个来源，保留原声", conflict: !candidates.isEmpty)
    }
    let (row, app) = candidates[0]
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: app.rawValue)
    guard apps.count == 1, let pid = apps.first?.processIdentifier,
      row.bundle != app.rawValue || row.pid == UInt32(pid)
    else { return idle("来源未知，保留原声") }
    guard AXIsProcessTrusted() else { return idle("辅助功能不可用，保留原声") }
    guard let doc = Document.current(app, pid: pid) else { return idle("内容未知，保留原声") }
    if host != pid {
      release()
      host = pid
      safariGate = SafariGate()
      previous = nil
      locator = PlayerLocator()
      meter = Measurement()
    }
    var keepWindow = false
    if app == .safari {
      let signal = SafariTab.signal(doc.window)
      keepWindow = signal == .fullscreen
      // Read the document again after tab inspection, avoiding a URL/indicator
      // pair assembled from two different pages during a rapid switch.
      guard webURL(doc.window).flatMap(video) == doc.key else {
        return idle("内容切换中，保留原声")
      }
      let decision = safariGate.decide(
        key: doc.key, previous: previous?.key, signal: signal,
        sameWindow: previous.map { CFEqual($0.window, doc.window) } ?? false)
      switch decision {
      case .keep: break
      case .reset:
        locator = PlayerLocator()
        meter.reset()
      case .uncertain:
        return idle("等待确认发声标签，保留原声", pending: true)
      }
    } else if let previous {
      let samePage: Bool
      switch (previous.page, doc.page) {
      case (nil, nil): samePage = app == .iina
      case (let a?, let b?): samePage = CFEqual(a, b)
      default: samePage = false
      }
      switch transition(
        sameKey: doc.key == previous.key, sameWindow: CFEqual(doc.window, previous.window),
        samePage: samePage)
      {
      case .keep: break
      case .reset:
        locator = PlayerLocator()
        meter.reset()
      case .uncertain: return idle("窗口或标签已变，保留原声")
      }
    }
    if doc.key.hasPrefix("YT ") {
      let phase = locator.phase(in: doc.web, now: ProcessInfo.processInfo.systemUptime)
      let current = doc.web.flatMap(areaURL) ?? (readAX(doc.window, "AXDocument") as? String)
      guard current.flatMap(video) == doc.key
      else { return idle("内容切换中，保留原声") }
      meter.select(phase)
    } else {
      meter.select(.normal)
    }
    if !keepWindow { previous = doc }
    do {
      if active != row.object {
        release()
        let next = TapRoute(pid: pid, ordinary: row, measurement: meter)
        try next.start(silent: false)
        route = next
        active = row.object
      }
      _ = try route?.reached(up: true)
      return app.label + " · " + meter.status
    } catch {
      // A pause can race the AX lookup or device attach. Do not turn it
      // into a permanent failure for the next resume.
      if !Output.sample([apple, cloud]).sources.contains(where: {
        $0.object == row.object && $0.pid == row.pid && $0.decision == true
      }) {
        return idle("等待播放", conflict: false)
      }
      let message = (error as? RouteError)?.rawValue ?? "处理失败"
      failure = message + "，请重新开启"
      return idle(failure ?? message)
    }
  }
}
