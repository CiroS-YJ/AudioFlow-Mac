import CoreAudio
import Foundation

enum Output {
    static let system: Set<String> = ["com.apple.audio.coreaudiod", "com.apple.audio.SystemSoundServer",
        "com.apple.systemsoundserver", "com.apple.notificationcenterui", "com.apple.controlcenter",
        "com.apple.SystemUIServer", "com.apple.dock", "com.apple.finder", "com.apple.Siri"]
    static func excluded(_ id: String, selected: Set<String>) -> Bool {
        system.contains(id) || selected.contains { id == $0 || id.hasPrefix($0 + ".") }
    }
    static func address(_ key: UInt32) -> AudioObjectPropertyAddress {
        .init(mSelector: key, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }
    struct Source: Encodable {
        let object: UInt32
        let pid: UInt32?
        let bundle: String?
        let running: Bool?
        let excluded: Bool

        var decision: Bool? {
            if excluded || running == false { return false }
            guard pid != nil, bundle != nil else { return nil }
            return running
        }
        var state: String { Output.label(running) }
        enum CodingKeys: CodingKey { case object, pid, bundle, state, excluded }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(object, forKey: .object)
            try c.encode(pid, forKey: .pid)
            try c.encode(bundle, forKey: .bundle)
            try c.encode(state, forKey: .state)
            try c.encode(excluded, forKey: .excluded)
        }
    }
    static func label(_ value: Bool?) -> String {
        value.map { $0 ? "running" : "stopped" } ?? "unknown"
    }
    struct Sample: Encodable {
        let timestamp = Date()
        let sources: [Source]
        let overall: String
        var running: Bool? { overall == "unknown" ? nil : overall == "running" }
        init(_ rows: [Source]) {
            sources = rows
            if rows.contains(where: { $0.decision == true }) { overall = "running" }
            else if rows.isEmpty || rows.contains(where: { $0.decision == nil }) { overall = "unknown" }
            else { overall = "stopped" }
        }
        var menuLines: [String] {
            sources.filter { $0.running != false }.map { row in
                let state = row.running == nil ? "未知" : row.excluded ? "已排除" : "输出"
                let id = row.bundle ?? "来源未知"
                return "\(state) · \(id) · PID \(row.pid.map(String.init) ?? "?")"
            }
        }
    }
    static func sample(_ selected: Set<String>) -> Sample {
        let root = AudioObjectID(kAudioObjectSystemObject)
        var list = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(root,&list,0,nil,&size) == 0, size > 0, size % 4 == 0 else { return Sample([]) }
        var ids = [UInt32](repeating: 0, count: Int(size)/4)
        guard AudioObjectGetPropertyData(root,&list,0,nil,&size,&ids) == 0, size > 0, size % 4 == 0 else { return Sample([]) }
        var rows = [Source]()
        for id in ids.prefix(Int(size)/4) {
            func read(_ key: UInt32) -> UInt32? {
                var key = address(key), bytes: UInt32 = 4, n: UInt32 = 0
                return AudioObjectGetPropertyData(id,&key,0,nil,&bytes,&n) == 0 && bytes == 4 ? n : nil
            }
            let active = read(kAudioProcessPropertyIsRunningOutput).map { $0 != 0 }
            let pid = read(kAudioProcessPropertyPID)
            var key = address(kAudioProcessPropertyBundleID)
            var bytes = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var raw: Unmanaged<CFString>?
            let ok = AudioObjectGetPropertyData(id,&key,0,nil,&bytes,&raw) == 0
            let name = ok ? raw?.takeRetainedValue() as String? : nil
            let bundle = name?.isEmpty == false ? name : nil
            let skip = pid == UInt32(getpid()) || bundle.map { excluded($0, selected: selected) } == true
            rows.append(Source(object: id, pid: pid, bundle: bundle, running: active, excluded: skip))
        }
        return Sample(rows)
    }
}
