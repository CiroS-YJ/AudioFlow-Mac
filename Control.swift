enum Transport { case playing, paused, other }
struct Snapshot: Equatable {
    let pid: Int32
    let track: String
    var volume: Int
    var state: Transport
}
enum Action: Equatable { case volume(Int), pause, play }
// Only a successful command reply can enter reconciliation. A failed
// preflight or a rejected request never establishes transport ownership.
enum MusicConfirmation: Error { case pending }
struct Control {
    private var pending: (action: Action, time: Double)?
    private var pausedByUs = false
    private var silentPlayback = false
    private var volumeOnly = false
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
        if time >= quiet! + 3 { yielded = false }
    }

    // nil output freezes control and invalidates the quiet interval.
    mutating func lost() { quiet = nil }
    private mutating func record(_ action: Action) {
        switch action {
        case .volume(let n): expected?.volume = n
        case .pause: expected?.state = .paused; pausedByUs = true
        case .play: expected?.state = .playing; pausedByUs = false
        }
    }

    private mutating func issue(_ action: Action, at time: Double,
                                _ send: (Action) throws -> Void) rethrows {
        do {
            try send(action)
            record(action)
        } catch {
            if error is MusicConfirmation { pending = (action, time) }
            throw error
        }
    }

    mutating func tick(_ value: Snapshot, output: Bool?, time: Double,
                       release: Bool = false, send: (Action) throws -> Void) rethrows {
        if let attempt = pending, let prior = expected {
            pending = nil
            var applied = self
            applied.record(attempt.action)
            // Do not claim a later manual pause after a gap in observation.
            if case .volume = attempt.action, value.state == .paused,
               prior.state == .playing, applied.expected?.volume == value.volume {
                // A pause during a volume write is never ours.
                expected = applied.expected
            } else if applied.expected == value &&
                (attempt.action != .pause || time - attempt.time <= 1) {
                self = applied
                silentPlayback = attempt.action == .volume(0)
                if attempt.action == .play {
                    rising = true
                    from = value.volume
                    start = time
                }
            } else if prior == value && attempt.action == .play {
                // Acknowledged play with no observed transition is ambiguous.
                // Restore only our gain, never send a second play.
                pausedByUs = false
                volumeOnly = true
            }
        }
        if let expected, expected != value {
            if expected.pid == value.pid && expected.track == value.track &&
                expected.volume == value.volume && expected.state == .playing &&
                value.state == .paused {
                // An external pause cancels transport control, not our attenuation.
                self.expected = value
                pausedByUs = false
                volumeOnly = true
            } else {
                self = Control()
                yielded = true
            }
        }
        if release || volumeOnly {
            if let expected {
                if pausedByUs { try issue(.play, at: time, send) }
                if expected.volume != original { try issue(.volume(original), at: time, send) }
            }
            self = Control()
            yielded = !release
            return
        }
        guard let output else { lost(); return }
        if output { quiet = nil } else if quiet == nil { quiet = time }
        if yielded {
            if let quiet, time >= quiet + 3 { yielded = false }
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
        let restore = quiet.map { time >= $0 + 3 } ?? false
        if rising && output {
            start = time
            from = value.volume
            rising = false
        } else if !rising && restore {
            if pausedByUs {
                try issue(.play, at: time, send)
            }
            rising = true
            start = time
            from = value.volume
        }
        if !rising && value.state == .paused { return }
        let fraction = min(1, max(0, time >= start + 2 ? 1 : (time - start) / 2))
        let target = rising ? original : 0
        let interpolated = from + Int((Double(target - from) * fraction).rounded())
        // Avoid an intermediate 1% step near silence. Preserve a user's
        // original 1% and always request exact endpoints.
        let volume = interpolated == 1 && original > 1 ? 0 : interpolated
        if volume != value.volume {
            try issue(.volume(volume), at: time, send)
        }
        if fraction == 1 {
            if rising { self = Control() }
            else if output || !silentPlayback {
                silentPlayback = false
                try issue(.pause, at: time, send)
            }
        }
    }
}
