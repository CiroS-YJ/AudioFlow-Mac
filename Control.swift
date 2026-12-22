enum Transport { case playing, paused, other }
struct Snapshot: Equatable {
    let pid: Int32
    let track: String
    var volume: Int
    var state: Transport
}
enum Action: Equatable { case volume(Int), pause, play }
struct Control {
    private var expected: Snapshot?
    private var original = 0
    private var quiet: Double?
    private var start = 0.0
    private var from = 0
    private var rising = false
    private var yielded = false
    var owned: Bool { expected != nil }

    mutating func idle(output: Bool?, time: Double, release: Bool) {
        if release { self = Control(); return }
        guard output == false else { quiet = nil; return }
        if quiet == nil { quiet = time }
        if time - quiet! >= 3 { yielded = false }
    }

    // nil output freezes control and invalidates the quiet interval.
    mutating func lost() { quiet = nil }
    mutating func tick(_ value: Snapshot, output: Bool?, time: Double,
                       release: Bool = false, send: (Action) throws -> Void) rethrows {
        if let expected, expected != value {
            self = Control()
            yielded = true
        }
        if release {
            if let expected {
                if expected.state == .paused {
                    try send(.play)
                    self.expected?.state = .playing
                }
                if expected.volume != original { try send(.volume(original)) }
            }
            self = Control()
            return
        }
        guard let output else { lost(); return }
        if output { quiet = nil } else if quiet == nil { quiet = time }
        if yielded {
            if let quiet, time - quiet >= 3 { yielded = false }
            return
        }
        if expected == nil {
            guard output, value.state == .playing, !value.track.isEmpty else { return }
            expected = value
            original = value.volume
            from = original
            start = time
            rising = false
        }
        let restore = quiet.map { time - $0 >= 3 } ?? false
        if rising && output {
            start = time
            from = value.volume
            rising = false
        } else if !rising && restore {
            if value.state == .paused {
                try send(.play)
                expected?.state = .playing
            }
            rising = true
            start = time
            from = value.volume
        }
        if !rising && value.state == .paused { return }
        let fraction = min(1, max(0, (time - start) / 2))
        let target = rising ? original : 0
        let volume = from + Int((Double(target - from) * fraction).rounded())
        if volume != value.volume {
            try send(.volume(volume))
            expected?.volume = volume
        }
        if fraction == 1 {
            if rising { self = Control() }
            else {
                try send(.pause)
                expected?.state = .paused
            }
        }
    }
}
