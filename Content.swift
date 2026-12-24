import Cocoa
import CryptoKit

func readAX(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
    return nil
  }
  return value
}

func digest(_ key: String) -> String {
  SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
}

func video(_ raw: String) -> String? {
  guard let u = URLComponents(string: raw), ["http", "https"].contains(u.scheme?.lowercased()),
    let host = u.host?.lowercased()
  else { return nil }
  let items = u.queryItems ?? []
  if ["www.youtube.com", "youtube.com", "m.youtube.com"].contains(host), u.path == "/watch" {
    let ids = items.filter { $0.name == "v" }
    guard ids.count == 1, let id = ids.first?.value, id.wholeMatch(of: /[a-zA-Z0-9_-]{11}/) != nil
    else { return nil }
    return "YT " + digest("yt:" + id)
  }
  if ["www.bilibili.com", "bilibili.com", "m.bilibili.com"].contains(host),
    let m = u.path.wholeMatch(of: /\/video\/(BV[a-zA-Z0-9]{10})\/?/)
  {
    let parts = items.filter { $0.name == "p" }
    guard parts.count <= 1, let p = Int(parts.isEmpty ? "1" : (parts[0].value ?? "")), p > 0 else {
      return nil
    }
    return "BV " + digest("bv:\(m.1):\(p)")
  }
  return nil
}

func areaURL(_ e: AXUIElement) -> String? {
  if let url = readAX(e, "AXURL") as? URL { return url.absoluteString }
  return readAX(e, "AXURL") as? String
}

func webURL(_ window: AXUIElement) -> String? {
  webArea(window).flatMap(areaURL)
}

func webArea(_ window: AXUIElement) -> AXUIElement? {
  var queue = [window]
  for _ in 0..<100 {
    guard !queue.isEmpty else { break }
    let e = queue.removeFirst()
    guard let role = readAX(e, "AXRole") as? String else { continue }
    if role == "AXWebArea" {
      return e
    }
    if [
      "AXWindow", "AXTabGroup", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
      "AXUnknown",
    ].contains(role) {
      queue += readAX(e, "AXChildren") as? [AXUIElement] ?? []
    }
  }
  return nil
}

func identify(_ raw: String, local: Bool) -> String? {
  if !local { return video(raw) }
  guard let url = URL(string: raw), url.isFileURL,
    ["", "localhost"].contains(url.host ?? ""), url.path.hasPrefix("/"), !url.hasDirectoryPath
  else { return nil }
  return "FILE " + digest("file:" + url.path)
}

// Prefer the selected tab, which survives a full document navigation. When
// unavailable the caller can only rely on continuity of the web area itself.
func selectedTab(_ window: AXUIElement) -> AXUIElement? {
  var queue = [window]
  for _ in 0..<48 {
    guard !queue.isEmpty else { break }
    let e = queue.removeFirst()
    guard let role = readAX(e, "AXRole") as? String,
      ["AXWindow", "AXGroup", "AXScrollArea", "AXTabGroup", "AXSplitGroup", "AXToolbar"].contains(
        role)
    else { continue }
    if role == "AXTabGroup" {
      if let selected = readAX(e, "AXSelectedChildren") as? [AXUIElement],
        selected.count == 1
      {
        return selected[0]
      }
      if let tabs = readAX(e, "AXTabs") as? [AXUIElement] {
        return tabs.first {
          readAX($0, "AXSelected") as? Bool == true || readAX($0, "AXValue") as? Bool == true
        }
      }
    }
    queue += readAX(e, "AXChildren") as? [AXUIElement] ?? []
  }
  return nil
}
