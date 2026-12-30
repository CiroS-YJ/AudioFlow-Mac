import AppKit

enum PlaybackPhase: Int32 {
  case normal = 0
  case program, ad, fallback, hold, bypass

  static func classify(_ classes: Set<String>) -> Self {
    guard classes.contains("playing-mode"),
      classes.isDisjoint(with: ["paused-mode", "ended-mode", "buffering-mode", "seeking-mode"])
    else { return .hold }
    if !classes.isDisjoint(with: ["ad-showing", "ad-interrupting"]) { return .ad }
    return classes.contains("html5-video-player") ? .program : .fallback
  }
}

// Bound work per poll, not the depth of the search. Keep only AX references,
// not text, raw URLs, or the page's class lists.
struct PlayerSearch<Node> {
  var queue = [Node]()
  var index = 0
  var cached: Node?
  mutating func poll(
    root: Node, limit: Int, inspect: (Node) -> PlaybackPhase?,
    children: (Node) -> [Node], expired: () -> Bool
  ) -> PlaybackPhase? {
    if let cached, let phase = inspect(cached) { return phase }
    cached = nil
    if queue.isEmpty {
      queue = [root]
      index = 0
    }
    for _ in 0..<limit {
      if index >= queue.count {
        queue = []
        break
      }
      if expired() { break }
      let node = queue[index]
      index += 1
      if let phase = inspect(node) {
        cached = node
        queue = []
        return phase
      }
      queue.append(contentsOf: children(node))
    }
    return nil
  }
}

struct PlayerLocator {
  private var area: AXUIElement?
  private var search = PlayerSearch<AXUIElement>()
  private var lost: Double?
  private(set) var lastGap = 0.0
  private(set) var recoveries = 0

  mutating func phase(in root: AXUIElement?, now: Double) -> PlaybackPhase {
    guard let root else { return missing(now) }
    if area.map({ CFEqual($0, root) }) != true {
      area = root
      search = PlayerSearch()
    }
    let deadline = ProcessInfo.processInfo.systemUptime + 0.045
    let phase = search.poll(
      root: root, limit: 128,
      inspect: { node in
        let id = readAX(node, "AXDOMIdentifier") as? String
        let flags = Set(readAX(node, "AXDOMClassList") as? [String] ?? [])
        guard id == "movie_player" || flags.contains("html5-video-player") else { return nil }
        guard
          !flags.isDisjoint(with: [
            "playing-mode", "paused-mode", "ended-mode", "buffering-mode", "seeking-mode",
          ])
        else { return nil }
        // An old player may survive a DOM replacement. Check ancestry before reuse.
        var parent = node
        for _ in 0..<64 {
          guard let value = readAX(parent, "AXParent"), CFGetTypeID(value) == AXUIElementGetTypeID()
          else { return nil }
          parent = value as! AXUIElement
          if CFEqual(parent, root) { return PlaybackPhase.classify(flags) }
        }
        return nil
      },
      children: { node in
        guard let role = readAX(node, "AXRole") as? String,
          role != "AXWebArea" || CFEqual(root, node),
          !["AXLink", "AXStaticText", "AXButton", "AXImage", "AXTextField", "AXTextArea"].contains(
            role)
        else { return [] }
        return readAX(node, "AXChildren") as? [AXUIElement] ?? []
      }, expired: { ProcessInfo.processInfo.systemUptime >= deadline })
    guard let phase else { return missing(now) }
    return found(phase, now: now)
  }

  mutating func found(_ phase: PlaybackPhase, now: Double) -> PlaybackPhase {
    if let lost {
      lastGap = now - lost
      recoveries += 1
    }
    lost = nil
    return phase
  }

  mutating func missing(_ now: Double) -> PlaybackPhase {
    if lost == nil { lost = now }
    return now - (lost ?? now) < 2 ? .hold : .bypass
  }
}
