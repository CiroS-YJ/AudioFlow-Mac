import AppKit

private typealias Event = NSAppleEventDescriptor
private func code(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }
final class Music {
    init(pid: pid_t) { self.pid = pid }
    let pid: pid_t
    private var last: Snapshot?
    private func request(_ suite: String, _ verb: String, object: Event? = nil,
                         data: Event? = nil) throws -> Event {
        let event = Event(eventClass: code(suite), eventID: code(verb),
                          targetDescriptor: Event(processIdentifier: pid),
                          returnID: -1, transactionID: 0)
        if let object { event.setParam(object, forKeyword: code("----")) }
        if let data { event.setParam(data, forKeyword: code("data")) }
        let reply = try event.sendEvent(options: [.waitForReply], timeout: 1)
        if let error = reply.paramDescriptor(forKeyword: code("errn")), error.int32Value != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error.int32Value))
        }
        return reply.paramDescriptor(forKeyword: code("----")) ?? Event.null()
    }
    private func property(_ name: String, of parent: Event = .null()) -> Event {
        let record = Event.record()
        record.setDescriptor(Event(typeCode: code("prop")), forKeyword: code("want"))
        record.setDescriptor(Event(enumCode: code("prop")), forKeyword: code("form"))
        record.setDescriptor(Event(typeCode: code(name)), forKeyword: code("seld"))
        record.setDescriptor(parent, forKeyword: code("from"))
        return record.coerce(toDescriptorType: code("obj "))!
    }
    func read() throws -> Snapshot {
        let value = try fetch()
        last = value
        return value
    }
    private func fetch() throws -> Snapshot {
        let state = try request("core","getd",object: property("pPlS")).enumCodeValue
        let transport: Transport = state == code("kPSP") ? .playing : state == code("kPSp") ? .paused : .other
        if transport == .other { return Snapshot(pid: pid, track: "", volume: 0, state: .other) }
        let id = try request("core","getd",object: property("pPIS", of: property("pTrk")))
        let level = try request("core","getd",object: property("pVol"))
        guard let track = id.stringValue, !track.isEmpty, track != "0000000000000000",
              let v = level.coerce(toDescriptorType: code("long")), (0...100).contains(v.int32Value)
        else { throw NSError(domain: NSOSStatusErrorDomain, code: -1728) }
        return Snapshot(pid: pid, track: track, volume: Int(v.int32Value), state: transport)
    }
    func send(_ action: Action) throws {
        guard var expected = last, try fetch() == expected else { throw CloudFailure.changed }
        let before = expected
        switch action {
        case .volume(let v): expected.volume = v; _ = try request("core","setd",object: property("pVol"),data: Event(int32: Int32(v)))
        case .pause: expected.state = .paused; _ = try request("hook","Paus")
        case .play: expected.state = .playing; _ = try request("hook","Play")
        }
        for _ in 0..<6 {
            if let observed = try? fetch() {
                if observed == expected { last = expected; return }
                if case .volume = action, observed.state == .paused,
                   before.state == .playing, observed.volume == expected.volume,
                   observed.pid == before.pid, observed.track == before.track {
                    throw MusicConfirmation.pending
                }
                guard observed == before else { throw CloudFailure.changed }
            }
            Thread.sleep(forTimeInterval:0.02)
        }
        throw MusicConfirmation.pending
    }
}
