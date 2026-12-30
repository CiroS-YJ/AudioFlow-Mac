import Foundation

struct Processing {
    private let defaults: UserDefaults
    private(set) var pause: Bool
    private(set) var loudness: Bool

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pause = defaults.object(forKey: "autoPauseEnabled") as? Bool ?? true
        loudness = defaults.object(forKey: "adaptiveLoudnessEnabled") as? Bool ?? true
    }

    mutating func choosePause(_ on: Bool) {
        pause = on
        defaults.set(on, forKey: "autoPauseEnabled")
    }

    mutating func chooseLoudness(_ on: Bool) {
        loudness = on
        defaults.set(on, forKey: "adaptiveLoudnessEnabled")
    }

    // Observation and termination affect only the current session.
    mutating func suspend() {
        pause = false
        loudness = false
    }

    func controls(_ player: String, selected: Set<String>) -> Bool {
        pause && selected.contains(player)
    }

    func poll(_ tick: () -> Void) {
        if loudness { tick() }
    }
}
