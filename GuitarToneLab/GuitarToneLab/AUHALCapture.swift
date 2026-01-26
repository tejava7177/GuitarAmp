import Foundation
import AudioToolbox
import CoreAudio

final class AUHALCapture: AudioCapture {
    var onSamples: (([Float], Double) -> Void)?

    private(set) var sampleRate: Double = 48_000
    private(set) var channelCount: Int = 1

    private let selectedDeviceID: AudioDeviceID?
    private var audioUnit: AudioUnit?

    private let analysisQueue = DispatchQueue(label: "capture.auhal.analysis", qos: .userInitiated)

    // Render buffer settings
    private let framesPerBuffer: UInt32 = 4096 // 2048 -> 4096 (저음 안정 + detector 조건과 맞춤)
    private var deviceChannelCount: Int = 1

    // Non-interleaved channel buffers (Float)
    private var channelBuffers: [UnsafeMutablePointer<Float>] = []
    private var channelBufferBytes: UInt32 = 0

    // Double buffer for mono copy (to avoid Swift exclusivity crashes)
    private var monoBufferA: [Float] = []
    private var monoBufferB: [Float] = []
    private var useA: Bool = true
    private let inFlight = DispatchSemaphore(value: 1) // analysis backlog 방지

    // For diagnostics
    private var currentDeviceID: AudioDeviceID = 0
    private var currentDeviceName: String = "unknown"
    private var currentDeviceUID: String = "unknown"
    private var lastDiagTime: TimeInterval = 0

    init(selectedDeviceID: AudioDeviceID? = nil) {
        self.selectedDeviceID = selectedDeviceID
    }

    func start() throws {
        // 1) AUHAL 생성
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "AUHAL", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "AudioComponent not found"])
        }

        var auOpt: AudioUnit?
        var status = AudioComponentInstanceNew(comp, &auOpt)
        guard status == noErr, let au = auOpt else {
            throw NSError(domain: "AUHAL", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "AudioComponentInstanceNew failed"])
        }
        audioUnit = au

        // 2) IO 설정: 입력 ON, 출력 OFF
        var one: UInt32 = 1
        var zero: UInt32 = 0
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Input, 1,
                                      &one, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw err(status, "EnableIO input") }

        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO,
                                      kAudioUnitScope_Output, 0,
                                      &zero, UInt32(MemoryLayout<UInt32>.size))
        guard status == noErr else { throw err(status, "DisableIO output") }

        // 3) 입력 장치 지정
        let deviceID: AudioDeviceID = try {
            if let selectedDeviceID { return selectedDeviceID }
            return try getDefaultInputDeviceID()
        }()

        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0,
                                      varCopy(deviceID), UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw err(status, "Set CurrentDevice") }

        currentDeviceID = deviceID
        let info = deviceNameAndUID(deviceID: deviceID)
        currentDeviceName = info.name ?? currentDeviceName
        currentDeviceUID = info.uid ?? currentDeviceUID
        print("[AudioDiag] backend=AUHAL selectedDevice=\"\(currentDeviceName)\" id=\(currentDeviceID) uid=\(currentDeviceUID)")

        // 4) 장치 입력 포맷 읽기
        if let asbd = getDeviceInputStreamFormat(deviceID: deviceID) {
            if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
            deviceChannelCount = max(1, Int(asbd.mChannelsPerFrame))
            print("[AudioDiag] backend=AUHAL deviceASBD sampleRate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame)")
        } else {
            deviceChannelCount = 1
        }

        // 5) AUHAL 출력(busr=1) 포맷 설정: Float32 non-interleaved, deviceChannelCount로 요청
        var outASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(deviceChannelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Output, 1,
                                      &outASBD, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { throw err(status, "Set StreamFormat(Output bus=1)") }

        channelCount = deviceChannelCount

        // 6) 채널 버퍼들 준비(각 채널 별)
        allocateChannelBuffers(channels: deviceChannelCount, frames: Int(framesPerBuffer))

        // mono 더블 버퍼 준비
        monoBufferA = Array(repeating: 0, count: Int(framesPerBuffer))
        monoBufferB = Array(repeating: 0, count: Int(framesPerBuffer))
        useA = true

        // 7) Input callback 설정
        var callback = AURenderCallbackStruct(
            inputProc: auhalInputCallback,
            inputProcRefCon: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        )

        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback,
                                      kAudioUnitScope_Global, 0,
                                      &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { throw err(status, "SetInputCallback") }

        // 8) Initialize + Start
        status = AudioUnitInitialize(au)
        guard status == noErr else { throw err(status, "AudioUnitInitialize") }

        status = AudioOutputUnitStart(au)
        guard status == noErr else { throw err(status, "AudioOutputUnitStart") }
    }

    func stop() {
        guard let au = audioUnit else { return }
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        audioUnit = nil
        freeChannelBuffers()
    }

    // MARK: - Render callback target
    fileprivate func renderAndDispatch(ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                                       timeStamp: UnsafePointer<AudioTimeStamp>,
                                       numFrames: UInt32) -> OSStatus {
        guard let au = audioUnit else { return noErr }
        let n = Int(numFrames)
        if n <= 0 { return noErr }
        if n > Int(framesPerBuffer) { return noErr } // guard

        // Render into our non-interleaved buffers
        var abl = makeAudioBufferList(numFrames: numFrames, channels: deviceChannelCount)
        let status = AudioUnitRender(au, ioActionFlags, timeStamp, 1, numFrames, &abl)
        if status != noErr { return status }

        // Decide which channel has max RMS (cheap)
        var maxCh = 0
        var maxRms = 0.0

        for ch in 0..<deviceChannelCount {
            let ptr = channelBuffers[ch]
            var ss: Double = 0
            var i = 0
            while i < n {
                let v = Double(ptr[i])
                ss += v * v
                i += 1
            }
            let rms = sqrt(ss / Double(n))
            if rms > maxRms {
                maxRms = rms
                maxCh = ch
            }
        }

        // backlog 방지: 분석이 밀리면 프레임 드랍(안정성 우선)
        if inFlight.wait(timeout: .now()) != .success {
            return noErr
        }

        // Copy selected channel samples into double buffer (NO array alloc here)
        if useA {
            monoBufferA.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.assign(from: channelBuffers[maxCh], count: n)
            }
        } else {
            monoBufferB.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.assign(from: channelBuffers[maxCh], count: n)
            }
        }
        let usedA = useA
        useA.toggle()

        // Dispatch analysis: 여기서 [Float] 생성(오디오 스레드 밖)
        analysisQueue.async { [weak self] in
            guard let self else { return }
            let mono: [Float] = usedA ? Array(self.monoBufferA[0..<n]) : Array(self.monoBufferB[0..<n])

            // diagnostics (1/sec)
            let now = CFAbsoluteTimeGetCurrent()
            if now - self.lastDiagTime >= 1.0 {
                self.lastDiagTime = now
                let peak = mono.max(by: { abs($0) < abs($1) }) ?? 0
                let rms = sqrt(mono.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(mono.count))
                print(String(format: "[AudioDiag] backend=AUHAL device=\"%@\" id=%d ch=%d maxCh=%d rms=%.6f peak=%.6f",
                             self.currentDeviceName, self.currentDeviceID,
                             self.deviceChannelCount, maxCh, rms, Double(abs(peak))))
            }

            self.onSamples?(mono, self.sampleRate)
            self.inFlight.signal()
        }

        return noErr
    }

    // MARK: - Helpers
    private func err(_ status: OSStatus, _ msg: String) -> NSError {
        NSError(domain: "AUHAL", code: Int(status),
                userInfo: [NSLocalizedDescriptionKey: "\(msg) failed: \(status)"])
    }

    private func getDefaultInputDeviceID() throws -> AudioDeviceID {
        var deviceID = AudioDeviceID(0)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                                &addr, 0, nil, &size, &deviceID)
        guard status == noErr else { throw err(status, "GetDefaultInputDeviceID") }
        return deviceID
    }

    private func getDeviceInputStreamFormat(deviceID: AudioDeviceID) -> AudioStreamBasicDescription? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd)
        return (status == noErr) ? asbd : nil
    }

    private func deviceNameAndUID(deviceID: AudioDeviceID) -> (name: String?, uid: String?) {
        func getString(_ selector: AudioObjectPropertySelector) -> String? {
            var addr = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfStr: CFString = "" as CFString
            var size = UInt32(MemoryLayout<CFString>.size)
            let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
            return status == noErr ? (cfStr as String) : nil
        }
        return (getString(kAudioObjectPropertyName), getString(kAudioDevicePropertyDeviceUID))
    }

    private func allocateChannelBuffers(channels: Int, frames: Int) {
        freeChannelBuffers()
        channelBufferBytes = UInt32(frames * MemoryLayout<Float>.size)
        channelBuffers = (0..<channels).map { _ in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0, count: frames)
            return p
        }
    }

    private func freeChannelBuffers() {
        for p in channelBuffers {
            p.deinitialize(count: Int(framesPerBuffer))
            p.deallocate()
        }
        channelBuffers.removeAll()
    }

    private func makeAudioBufferList(numFrames: UInt32, channels: Int) -> AudioBufferList {
        // We build a fixed-size AudioBufferList with `channels` buffers (non-interleaved)
        // Each buffer points to channelBuffers[ch]
        let bytes = UInt32(Int(numFrames) * MemoryLayout<Float>.size)

        // AudioBufferList in Swift with variable buffers is annoying; easiest is to build with max=1 and ignore?
        // We'll use `AudioBufferList` with the first buffer, and manually create a stack array of AudioBuffer then copy into it.
        // But CoreAudio expects contiguous AudioBufferList layout.
        // Therefore, we’ll construct it as:
        // AudioBufferList(mNumberBuffers: UInt32(channels), mBuffers: firstBuffer)
        // and then we write into the trailing buffers via withUnsafeMutablePointer.

        var abl = AudioBufferList(
            mNumberBuffers: UInt32(channels),
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: UnsafeMutableRawPointer(channelBuffers[0]))
        )

        withUnsafeMutablePointer(to: &abl) { ablPtr in
            let audioBufferListPtr = UnsafeMutableRawPointer(ablPtr).bindMemory(to: AudioBufferList.self, capacity: 1)
            let buffersPtr = UnsafeMutableRawPointer(&audioBufferListPtr.pointee.mBuffers)
                .bindMemory(to: AudioBuffer.self, capacity: channels)

            for ch in 0..<channels {
                buffersPtr[ch] = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: bytes,
                    mData: UnsafeMutableRawPointer(channelBuffers[ch])
                )
            }
        }

        return abl
    }

    private func varCopy<T>(_ value: T) -> UnsafeMutablePointer<T> {
        let p = UnsafeMutablePointer<T>.allocate(capacity: 1)
        p.initialize(to: value)
        return p
    }

    var diagnosticsDeviceDescription: String {
        "device=\"\(currentDeviceName)\" id=\(currentDeviceID)"
    }
}

// MARK: - C callback
private func auhalInputCallback(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    let selfRef = Unmanaged<AUHALCapture>.fromOpaque(inRefCon).takeUnretainedValue()
    return selfRef.renderAndDispatch(ioActionFlags: ioActionFlags, timeStamp: inTimeStamp, numFrames: inNumberFrames)
}
