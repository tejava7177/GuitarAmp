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
    private var maxFrames: Int = 4096

    // Non-interleaved channel buffers (Float)
    private var channelBuffers: [[Float]] = []
    private var monoBuffer: [Float] = []

    // For diagnostics
    private var currentDeviceID: AudioDeviceID = 0
    private var currentDeviceName: String = "unknown"
    private var currentDeviceUID: String = "unknown"
    private var lastRenderErrorTime: TimeInterval = 0
    private var lastSampleLogTime: TimeInterval = 0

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

        var deviceIDVar = deviceID
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice,
                                      kAudioUnitScope_Global, 0,
                                      &deviceIDVar, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else { throw err(status, "Set CurrentDevice") }

        currentDeviceID = deviceID
        let info = deviceNameAndUID(deviceID: deviceID)
        currentDeviceName = info.name ?? currentDeviceName
        currentDeviceUID = info.uid ?? currentDeviceUID
        print("[AudioDiag] backend=AUHAL selectedDevice=\"\(currentDeviceName)\" id=\(currentDeviceID) uid=\(currentDeviceUID)")

        // 4) 장치 입력 포맷 읽기
        if let asbd = getDeviceInputStreamFormat(deviceID: deviceID) {
            if asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }
            channelCount = max(1, Int(asbd.mChannelsPerFrame))
            print("[AudioDiag] backend=AUHAL deviceASBD sampleRate=\(asbd.mSampleRate) ch=\(asbd.mChannelsPerFrame)")
        } else {
            channelCount = 1
        }

        // 5) AUHAL 출력(busr=1) 포맷 설정: Float32 non-interleaved, device 채널 수로 요청
        var outASBD = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat,
                                      kAudioUnitScope_Output, 1,
                                      &outASBD, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else { throw err(status, "Set StreamFormat(Output bus=1)") }

        // 6) Input callback 설정
        var callback = AURenderCallbackStruct(
            inputProc: auhalInputCallback,
            inputProcRefCon: UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        )

        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback,
                                      kAudioUnitScope_Global, 0,
                                      &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else { throw err(status, "SetInputCallback") }

        // 7) Initialize + Start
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
    }

    // MARK: - Render callback target
    fileprivate func handleAUHALInput(
      ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
      timeStamp: UnsafePointer<AudioTimeStamp>,
      numFrames: UInt32
    ) -> OSStatus {
        guard let au = self.audioUnit else { return noErr }

        let n = Int(numFrames)
        if n <= 0 { return noErr }

        if channelBuffers.count != channelCount {
            channelBuffers = Array(repeating: Array(repeating: 0, count: maxFrames), count: channelCount)
        }
        if n > maxFrames {
            maxFrames = n
            for ch in 0..<channelCount {
                channelBuffers[ch] = Array(repeating: 0, count: maxFrames)
            }
        }
        if monoBuffer.count < n { monoBuffer = Array(repeating: 0, count: n) }

        let bytesPerBuffer = UInt32(n * MemoryLayout<Float>.size)
        let bufferListSize =
            MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size * max(0, channelCount - 1)

        let raw = UnsafeMutableRawPointer.allocate(byteCount: bufferListSize,
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        raw.initializeMemory(as: UInt8.self, repeating: 0, count: bufferListSize)
        defer { raw.deallocate() }

        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        abl.pointee.mNumberBuffers = UInt32(channelCount)

        for ch in 0..<channelCount {
            channelBuffers[ch].withUnsafeMutableBufferPointer { buf in
                let ptr = UnsafeMutableRawPointer(buf.baseAddress!)
                let audioBuffer = AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: bytesPerBuffer,
                    mData: ptr
                )
                withUnsafeMutablePointer(to: &abl.pointee.mBuffers) { firstBufferPtr in
                    firstBufferPtr.withMemoryRebound(to: AudioBuffer.self, capacity: channelCount) { p in
                        p[ch] = audioBuffer
                    }
                }
            }
        }

        let status = AudioUnitRender(au, ioActionFlags, timeStamp, 1, numFrames, abl)
        if status != noErr {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastRenderErrorTime >= 1.0 {
                lastRenderErrorTime = now
                print("[AudioDiag] backend=AUHAL AudioUnitRender error status=\(status)")
            }
            return status
        }

        var maxCh = 0
        var maxEnergy: Double = -1
        for ch in 0..<channelCount {
            var e: Double = 0
            for i in 0..<n {
                let v = channelBuffers[ch][i]
                e += Double(v) * Double(v)
            }
            if e > maxEnergy {
                maxEnergy = e
                maxCh = ch
            }
        }

        for i in 0..<n {
            monoBuffer[i] = channelBuffers[maxCh][i]
        }

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSampleLogTime >= 1.0 {
            lastSampleLogTime = now
            var sumSquares: Double = 0
            var peak: Float = 0
            for v in monoBuffer {
                let av = abs(v)
                if av > peak { peak = av }
                sumSquares += Double(v) * Double(v)
            }
            let rms = sqrt(sumSquares / Double(n))
            let first = monoBuffer.prefix(5).map { String(format: "%.6f", $0) }.joined(separator: ",")
            print("[AudioDiag] backend=AUHAL bytes=\(bytesPerBuffer) ch=\(channelCount) maxCh=\(maxCh) rms=\(String(format: "%.6f", rms)) peak=\(String(format: "%.6f", Double(peak))) first=[\(first)]")
        }

        let mono = Array(monoBuffer[0..<n])
        self.analysisQueue.async { [weak self] in
            guard let self else { return }
            self.onSamples?(mono, self.sampleRate)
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
    return selfRef.handleAUHALInput(
        ioActionFlags: ioActionFlags,
        timeStamp: inTimeStamp,
        numFrames: inNumberFrames
    )
}
