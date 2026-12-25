import CoreAudio
import Foundation
import os

// One channel crossing -100 dBFS marks a 10 ms window. No samples are retained.
struct MirrorGate {
    let rate: Int
    private var frame = 0
    private var effectiveFrames = 0
    private var last: Int?
    private var confirmed = false
    private var pulse = false
    private var filled = 0
    private var above = false
    private var active = false
    private var valid = false
    private var stamp: UInt64 = 0

    init(rate: Int) { self.rate = rate }

    mutating func add(_ amplitude: Float) {
        frame += 1
        filled += 1
        if amplitude > 0.00001 {
            last = frame
            above = true
        }
        guard filled >= rate / 100 else { return }
        valid = true
        if above {
            // Tolerate brief gaps without counting them toward the initial 300 ms.
            if !confirmed {
                effectiveFrames += filled
                confirmed = effectiveFrames >= rate * 3 / 10
            }
        } else if let last {
            let gap = frame - last
            if gap >= 3 * rate { confirmed = false }
            if !confirmed && gap >= rate / 25 { effectiveFrames = 0 }
        }
        active = confirmed && above
        pulse = pulse || active
        above = false
        filled = 0
    }

    mutating func consume(_ input: UnsafePointer<AudioBufferList>, time: UInt64) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input))
        guard buffers.count == 1 || buffers.count == 2 else { self = MirrorGate(rate:rate); return }
        let stride = 2 / buffers.count
        let bytes = Int(buffers[0].mDataByteSize)
        guard bytes > 0, bytes % (stride * 4) == 0,
              buffers[0].mNumberChannels == stride, buffers[buffers.count-1].mNumberChannels == stride,
              buffers[buffers.count-1].mDataByteSize == bytes,
              let l = buffers[0].mData?.assumingMemoryBound(to:Float.self),
              let end = buffers[buffers.count-1].mData?.assumingMemoryBound(to:Float.self)
        else { self = MirrorGate(rate:rate); return }
        let r = stride == 2 ? l + 1 : end
        if stamp != 0 && time - stamp > 250_000_000 { self = MirrorGate(rate:rate) }
        stamp = time
        for i in 0..<(bytes / (stride * 4)) {
            let a = l[i*stride], b = r[i*stride]
            guard a.isFinite && b.isFinite else { self = MirrorGate(rate:rate); return }
            add(max(abs(a),abs(b)))
        }
    }
    mutating func decision() -> Bool? {
        guard valid else { return nil }
        defer { pulse = false }
        return active || pulse
    }
    mutating func read(time: UInt64) -> Bool? {
        guard stamp != 0, time >= stamp, time - stamp < 250_000_000 else { return nil }
        return decision()
    }
}

private final class MirrorTap {
    private var tap: UInt32 = 0
    private var device: UInt32 = 0
    private var io: AudioDeviceIOProcID?
    private var meter: OSAllocatedUnfairLock<MirrorGate>?
    private let started = DispatchTime.now().uptimeNanoseconds
    private(set) var stale = false

    func start(_ object: UInt32) -> Bool {
        let description = CATapDescription(stereoMixdownOfProcesses:[object])
        description.name = "AudioFlow · iPhone 镜像电平"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        guard AudioHardwareCreateProcessTap(description,&tap) == noErr else { return false }
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue:format))
        var address = Output.address(kAudioTapPropertyFormat)
        guard AudioObjectGetPropertyData(tap,&address,0,nil,&size,&format) == noErr,
              format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mChannelsPerFrame == 2,
              (8000...384000).contains(format.mSampleRate) else { return false }
        let settings:[String:Any] = [
            kAudioAggregateDeviceNameKey:description.name,
            kAudioAggregateDeviceUIDKey:UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey:true,
            kAudioAggregateDeviceTapAutoStartKey:true,
            kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:description.uuid.uuidString]]
        ]
        guard AudioHardwareCreateAggregateDevice(settings as CFDictionary,&device) == noErr else { return false }
        let state = OSAllocatedUnfairLock(initialState:MirrorGate(rate:Int(format.mSampleRate)))
        meter = state
        guard AudioDeviceCreateIOProcIDWithBlock(&io,device,nil,{ _,input,_,_,_ in
            _ = state.withLockIfAvailable { $0.consume(input,time:DispatchTime.now().uptimeNanoseconds) }
        }) == noErr, let io else { return false }
        return AudioDeviceStart(device,io) == noErr
    }
    private var lastValid: UInt64?
    func read() -> Bool? {
        let value = meter?.withLock { $0.read(time:DispatchTime.now().uptimeNanoseconds) }
        let now = DispatchTime.now().uptimeNanoseconds
        if value != nil { lastValid = now }
        stale = now - (lastValid ?? started) > 1_000_000_000
        return value
    }
    deinit {
        if let io {
            AudioDeviceStop(device,io)
            AudioDeviceDestroyIOProcID(device,io)
        }
        if device != 0 { AudioHardwareDestroyAggregateDevice(device) }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap) }
    }
}

// Access only on the output queue. Never route or change the mirror's audio.
final class MirrorMonitor {
    static let bundle = "com.apple.ScreenContinuity"
    private struct Key: Equatable { let object, pid, device: UInt32 }
    private var key: Key?
    private var tap: MirrorTap?
    private var retry = 0.0
    private var readyAfter = 0.0
    var monitoring: Bool { key != nil }

    func stop() { tap = nil; key = nil; retry = 0 }

    func apply(_ sample: Output.Sample) -> Output.Sample {
        let active = sample.sources.filter { $0.bundle == Self.bundle && $0.running == true }
        guard !active.isEmpty else { stop(); return sample }
        var device: UInt32 = 0, size: UInt32 = 4
        var address = Output.address(kAudioHardwarePropertyDefaultOutputDevice)
        guard active.count == 1, let pid = active[0].pid, pid > 0,
              AudioObjectGetPropertyData(UInt32(kAudioObjectSystemObject),&address,0,nil,&size,&device) == noErr,
              device != 0 else { stop(); return sample.mirrorLevel(nil) }
        let next = Key(object:active[0].object,pid:pid,device:device)
        if key != next { stop(); key = next }
        let now = ProcessInfo.processInfo.systemUptime
        if tap == nil && now >= retry {
            let source = MirrorTap()
            if source.start(next.object) { tap = source; readyAfter = now + 0.25 }
            else { retry = now + 3 }
        }
        let result = tap?.read()
        if tap?.stale == true { tap = nil; retry = now + 3 }
        return sample.mirrorLevel(result,starting:tap != nil && now < readyAfter)
    }
}
