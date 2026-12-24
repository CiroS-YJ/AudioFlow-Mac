import Cocoa

struct Comparison {
  var last: String?
  mutating func sample(_ key: String?) -> String {
    guard let key else { return "未知" }
    defer { last = key }
    guard let last else { return "基线" }
    return key == last ? "相同" : "标识变化"
  }
}

func observe() {
  let args = CommandLine.arguments
  let name = args.count > 2 ? args[2] : "Safari"
  let bundles = [
    "Safari": "com.apple.Safari", "Chrome": "com.google.Chrome", "IINA": "com.colliderli.iina",
  ]
  guard let bundle = bundles[name], let count = Int(args.count > 1 ? args[1] : "1"), count > 0
  else {
    print("watch [次数] [Safari|Chrome|IINA]")
    exit(2)
  }
  guard AXIsProcessTrusted() else {
    print("未知 AX 未授权")
    return
  }
  guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first
  else {
    print(name, "未知 未运行")
    return
  }
  let root = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetMessagingTimeout(root, 0.5)
  guard let w = readAX(root, "AXFocusedWindow"), CFGetTypeID(w) == AXUIElementGetTypeID() else {
    print(name, "未知 无可读窗口")
    return
  }
  let window = w as! AXUIElement
  var comparison = Comparison()
  for i in 0..<count {
    autoreleasepool {
      let doc = readAX(window, "AXDocument") as? String
      let local = name == "IINA"
      let area = local ? nil : webURL(window)
      let a = doc.flatMap { identify($0, local: local) }
      let b = area.flatMap(video)
      let conflict = a != nil && b != nil && a != b
      let key = conflict ? nil : a ?? b
      let source =
        conflict
        ? "冲突"
        : a != nil ? "AXDocument" : b != nil ? "AXURL" : (doc == nil && area == nil ? "无信号" : "未识别")
      print(name, i, source, comparison.sample(key), key ?? "-")
      fflush(stdout)
    }
    if i + 1 < count { sleep(1) }
  }
}
@main enum Probe {
  static func main() {
    #if SELF_TEST
      let yt = "https://www.youtube.com/watch?v=1234567890_"
      let bv = "https://www.bilibili.com/video/BV1234567890/"
      let file = "file:///tmp/one.mp4"
      let first = video(yt)!
      precondition(first == video(yt + "&t=120&list=abc&mute=1"))
      precondition(first != video("https://www.youtube.com/watch?v=1234567890-"))
      precondition(video(bv) != nil && video(bv) == video(bv + "?p=1&t=20"))
      precondition(video(bv) != video(bv + "?p=2") && video(bv + "?p=2") != nil)
      precondition(video(bv) != video("https://www.bilibili.com/video/BV1234567891/"))
      for bad in [
        yt + "&v=1234567890-", bv + "?p=0", bv + "?p=", bv + "?p=2&p=3", "https://www.youtube.com/",
        "https://fake.example/watch?v=1234567890_", file,
      ] {
        precondition(video(bad) == nil)
      }
      let local = identify(file, local: true)!
      precondition(local == identify(file + "#t=43", local: true))
      precondition(local != identify("file:///tmp/two.mp4", local: true))
      precondition(identify(yt, local: true) == nil)
      var comparison = Comparison()
      let events = [nil, first, first, nil, first, video(bv), video(bv + "?p=2"), local, local].map
      {
        comparison.sample($0)
      }
      precondition(events == ["未知", "基线", "相同", "未知", "相同", "标识变化", "标识变化", "标识变化", "相同"])
      print("PASS YouTube / BV / p / local / unknown / transitions")
    #else
      observe()
    #endif

  }
}
