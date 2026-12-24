import CoreAudio
import Foundation

enum RouteError: String, Error {
    case source = "未找到网易云音频进程"
    case output = "设备或进程已变化，请使用独立双声道输出"
    case permission = "无法建立进程音频流，请检查系统音频录制权限"
    case firstFrame = "播放后未收到首帧，已释放音频链路"
    case format = "音频缓冲格式异常，已释放音频链路"
    case stalled = "音频回调异常，已解除音频处理"
}

protocol GainRoute: AnyObject {
    func start(silent: Bool) throws
    func target(up: Bool)
    func reached(up: Bool) throws -> Bool
    func stop()
}

final class TapRoute: GainRoute {
    let pid: pid_t
    private let diagnostic: Bool
    private let ordinary: Output.Source?
    private let measurement: Measurement?
    init(pid: pid_t, ordinary: Output.Source? = nil, measurement: Measurement? = nil, diagnostic: Bool = false) {
        self.diagnostic = diagnostic
        self.pid = pid
        self.ordinary = ordinary
        self.measurement = measurement
    }
    private var tap: AudioObjectID = 0
    private var aggregate: AudioObjectID = 0
    private var device: AudioObjectID = 0
    private var io: AudioDeviceIOProcID?
    private var fade: OpaquePointer?
    private var rate: Double = 0
    private var sources = [UInt32]()
    private var waitingForFirst = false
    private var blocks: UInt32 = 0
    private var progress = 0.0
    private var clock: Double { ProcessInfo.processInfo.systemUptime }

    private func read<T>(_ id: UInt32, _ selector: UInt32, _ initial: T,
                         scope: UInt32 = kAudioObjectPropertyScopeGlobal) throws -> T {
        var address = Output.address(selector)
        address.mScope = scope
        var bytes = UInt32(MemoryLayout<T>.size)
        var value = initial
        let status = withUnsafeMutableBytes(of:&value) {
            AudioObjectGetPropertyData(id,&address,0,nil,&bytes,$0.baseAddress!)
        }
        guard status == noErr, bytes == MemoryLayout<T>.size else { throw RouteError.output }
        return value
    }

    static func targets(_ rows: [Output.Source], pid: pid_t) -> [UInt32] {
        let main = rows.filter { $0.pid == UInt32(pid) && $0.bundle == cloud }
        guard !main.isEmpty else { return [] }
        return (main + rows.filter {
            $0.bundle?.hasPrefix(cloud + ".helper") == true && $0.pid != nil && $0.pid != UInt32(getpid())
        }).map(\.object).sorted()
    }
    private func currentSources() -> [UInt32] {
        if let ordinary {
            return Output.sample([apple,cloud]).sources.filter {
                $0.object == ordinary.object && $0.pid == ordinary.pid &&
                $0.bundle == ordinary.bundle && (diagnostic || $0.decision == true)
            }.map(\.object)
        }
        return Self.targets(Output.sample([cloud]).sources,pid:pid)
    }
    private func defaultDevice() throws -> UInt32 {
        try read(UInt32(kAudioObjectSystemObject),kAudioHardwarePropertyDefaultOutputDevice,UInt32(0))
    }

    private func validateOutput() throws {
        guard let ordinary, !diagnostic else { return }
        let routed = try read(ordinary.object,kAudioProcessPropertyDevices,UInt32(0),
                              scope:kAudioObjectPropertyScopeOutput)
        guard routed == device else { throw RouteError.output }
    }

    func start(silent: Bool) throws {
        stop()
        var ready = false
        defer { if !ready { stop() } }
        sources = currentSources()
        guard !sources.isEmpty else { throw ordinary == nil ? RouteError.source : RouteError.output }
        device = try defaultDevice()
        try validateOutput()
        // Never attach a hardware input to the aggregate. The tap must be its only input.
        var input = Output.address(kAudioDevicePropertyStreams)
        input.mScope = kAudioObjectPropertyScopeInput
        var length: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device,&input,0,nil,&length) == noErr, length == 0
            else { throw RouteError.output }
        guard let raw = try read(device,kAudioDevicePropertyDeviceUID,Optional<Unmanaged<CFString>>.none)
            else { throw RouteError.output }
        let uid = raw.takeRetainedValue() as String
        let desc = CATapDescription(stereoMixdownOfProcesses:sources)
        desc.name = ordinary == nil ? "AudioFlow · 网易云音乐" : "AudioFlow · 自适应响度"
        desc.isPrivate = true
        desc.muteBehavior = diagnostic ? .unmuted : .mutedWhenTapped
        guard AudioHardwareCreateProcessTap(desc,&tap) == noErr else { throw RouteError.permission }
        let config: [String:Any] = [
            kAudioAggregateDeviceNameKey:"AudioFlow · 进程渐变",
            kAudioAggregateDeviceUIDKey:UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey:true,
            kAudioAggregateDeviceMainSubDeviceKey:uid,
            kAudioAggregateDeviceSubDeviceListKey:[[kAudioSubDeviceUIDKey:uid,
                kAudioSubDeviceInputChannelsKey:0]],
            kAudioAggregateDeviceTapAutoStartKey:true,
            kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:desc.uuid.uuidString,
                kAudioSubTapDriftCompensationKey:true]]
        ]
        guard AudioHardwareCreateAggregateDevice(config as CFDictionary,&aggregate) == noErr else {
            throw RouteError.output
        }
        rate = try read(aggregate,kAudioDevicePropertyNominalSampleRate,Double(0))
        for scope in [kAudioObjectPropertyScopeInput,kAudioObjectPropertyScopeOutput] {
            let fmt = try read(aggregate,kAudioDevicePropertyStreamFormat,AudioStreamBasicDescription(),scope:scope)
            guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  fmt.mBitsPerChannel == 32, fmt.mChannelsPerFrame == 2, fmt.mSampleRate == rate
            else { throw RouteError.output }
        }
        guard let f = AFCreate(rate,diagnostic || silent) else { throw RouteError.output }
        fade = f
        if let measurement, !diagnostic { AFUseMeter(f,try measurement.prepare(rate)) }
        guard AudioDeviceCreateIOProcID(aggregate,{ AFRender($0,$1,$2,$3,$4,$5,$6) },UnsafeMutableRawPointer(f),&io) == noErr,
              let io, AudioDeviceStart(aggregate,io) == noErr else { throw RouteError.permission }
        // During resume, zero gain is already armed. A paused client may provide
        // no buffers at all until after its Play command has been accepted.
        if !silent && ordinary == nil {
            let limit = clock + 0.8
            while AFBlocks(f) == 0 && !AFFailed(f) && clock < limit { Thread.sleep(forTimeInterval:0.01) }
            guard AFBlocks(f) > 0 && !AFFailed(f) else { throw RouteError.stalled }
        }
        progress = clock
        blocks = AFBlocks(f)
        ready = true
    }

    var receivedBuffers: Bool {
        guard let fade else { return false }
        return AFBlocks(fade) > 0 && !AFFailed(fade)
    }

    func target(up: Bool) {
        guard let fade else { return }
        progress = clock
        blocks = AFBlocks(fade)
        waitingForFirst = up
        AFTarget(fade,up)
    }

    func reached(up: Bool) throws -> Bool {
        guard let fade, !AFFailed(fade) else { throw RouteError.format }
        try validateOutput()
        guard try defaultDevice() == device,
              try read(aggregate,kAudioDevicePropertyNominalSampleRate,Double(0)) == rate,
              (ordinary != nil || currentSources() == sources) else { throw RouteError.output }
        let count = AFBlocks(fade)
        if count != blocks { progress = clock; blocks = count; waitingForFirst = false }
        if waitingForFirst && up {
            guard clock - progress < 2 else { throw RouteError.firstFrame }
            return false
        }
        guard clock - progress < 0.5 else { throw RouteError.stalled }
        return AFReached(fade,up)
    }

    func stop() {
        var detached = true
        if let io {
            let stopped = AudioDeviceStop(aggregate,io)
            let destroyed = AudioDeviceDestroyIOProcID(aggregate,io)
            detached = stopped == noErr || destroyed == noErr
        }
        io = nil
        if aggregate != 0 {
            if AudioHardwareDestroyAggregateDevice(aggregate) == noErr { detached = true }
            aggregate = 0
        }
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
        // A driver refusing all three teardown calls may still own the callback.
        if let fade, detached { AFFree(fade) }
        fade = nil
    }
    deinit { stop() }
}
