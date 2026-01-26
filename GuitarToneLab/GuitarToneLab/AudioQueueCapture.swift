//
//  AudioQueueCapture.swift
//  GuitarToneLab
//
//  Created by simjuheun on 1/26/26.
//

import AudioToolbox
import CoreAudio
import Foundation

final class AudioQueueCapture: AudioCapture {
    var onSamples: (([Float], Double) -> Void)?

    private(set) var sampleRate: Double = 48_000
    private(set) var channelCount: Int = 1

    private var queue: AudioQueueRef?
    private var buffers: [AudioQueueBufferRef] = []
    private var bufferByteSize: UInt32 = 0
    private let analysisQueue = DispatchQueue(label: "capture.audioqueue.analysis", qos: .userInitiated)
    private let selectedDeviceID: AudioDeviceID?
    private var lastSampleLogTime: TimeInterval = 0

    init(selectedDeviceID: AudioDeviceID? = nil) {
        self.selectedDeviceID = selectedDeviceID
    }

    func start() throws {
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channelCount),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var status = AudioQueueNewInput(
            &format,
            audioQueueInputCallback,
            UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()),
            nil,
            nil,
            0,
            &queue
        )
        guard status == noErr, let queue else {
            throw NSError(domain: "AudioQueue", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioQueueNewInput failed: \(status)"])
        }

        if let selectedDeviceID {
            var deviceID = selectedDeviceID
            status = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &deviceID, UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr {
                print("[AudioDiag] backend=AudioQueue setDevice failed status=\(status)")
            }
        }

        bufferByteSize = 2048 * UInt32(MemoryLayout<Float>.size)
        buffers = []
        for _ in 0..<3 {
            var bufferRef: AudioQueueBufferRef?
            status = AudioQueueAllocateBuffer(queue, bufferByteSize, &bufferRef)
            guard status == noErr, let bufferRef else {
                throw NSError(domain: "AudioQueue", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioQueueAllocateBuffer failed: \(status)"])
            }
            buffers.append(bufferRef)
            status = AudioQueueEnqueueBuffer(queue, bufferRef, 0, nil)
            guard status == noErr else {
                throw NSError(domain: "AudioQueue", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioQueueEnqueueBuffer failed: \(status)"])
            }
        }

        status = AudioQueueStart(queue, nil)
        guard status == noErr else {
            throw NSError(domain: "AudioQueue", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioQueueStart failed: \(status)"])
        }
    }

    func stop() {
        if let queue {
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
        }
        queue = nil
        buffers.removeAll()
    }

    fileprivate func handleInput(
        queue: AudioQueueRef,
        buffer: AudioQueueBufferRef,
        numPackets: UInt32
    ) {
        let byteSize = Int(buffer.pointee.mAudioDataByteSize)
        if byteSize == 0 {
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            return
        }

        let frameCount = byteSize / MemoryLayout<Float>.size
        let sampleCount = frameCount / max(channelCount, 1)
        let ptr = buffer.pointee.mAudioData.bindMemory(to: Float.self, capacity: frameCount)

        var mono = [Float](repeating: 0, count: sampleCount)
        if channelCount <= 1 {
            for i in 0..<sampleCount {
                mono[i] = ptr[i]
            }
        } else {
            for i in 0..<sampleCount {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    sum += ptr[i * channelCount + ch]
                }
                mono[i] = sum / Float(channelCount)
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSampleLogTime >= 1.0 {
            lastSampleLogTime = now
            var sumSquares: Double = 0
            var peak: Float = 0
            for v in mono {
                let absV = abs(v)
                if absV > peak { peak = absV }
                let dv = Double(v)
                sumSquares += dv * dv
            }
            let rms = mono.isEmpty ? 0 : sqrt(sumSquares / Double(mono.count))
            let firstSamples = mono.prefix(5).map { String(format: "%.6f", $0) }.joined(separator: ",")
            let rmsText = String(format: "%.6f", rms)
            let peakText = String(format: "%.6f", Double(peak))
            print("[AudioDiag] backend=AudioQueue bytes=\(byteSize) rms=\(rmsText) peak=\(peakText) first=[\(firstSamples)]")
        }

        analysisQueue.async { [weak self] in
            guard let self else { return }
            self.onSamples?(mono, self.sampleRate)
        }

        AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
    }
}

private func audioQueueInputCallback(
    inUserData: UnsafeMutableRawPointer?,
    inAQ: AudioQueueRef,
    inBuffer: AudioQueueBufferRef,
    inStartTime: UnsafePointer<AudioTimeStamp>,
    inNumberPacketDescriptions: UInt32,
    inPacketDescs: UnsafePointer<AudioStreamPacketDescription>?
) {
    guard let inUserData else { return }
    let selfRef = Unmanaged<AudioQueueCapture>.fromOpaque(inUserData).takeUnretainedValue()
    selfRef.handleInput(queue: inAQ, buffer: inBuffer, numPackets: inNumberPacketDescriptions)
}
