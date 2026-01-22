//
//  AudioInputManager.swift
//  GuitarToneLab
//
//  Created by 심주흔 on 1/23/26.
//

import AVFoundation
import Combine
import os
import QuartzCore

final class AudioInputManager: ObservableObject {
    private let engine = AVAudioEngine()
    private let bufferSize: AVAudioFrameCount = 2048
    private var isRunning = false
    private let pitchDetector = PitchDetector()
    private let smoothingFactor: Double = 0.2
    private var smoothedFrequency: Double?
    private let processingQueue = DispatchQueue(label: "AudioInputManager.PitchDetection", qos: .userInitiated)
    private let scanQueue = DispatchQueue(label: "AudioInputManager.InputScan")
    private var isProcessing = false
    private var processingLock = os_unfair_lock_s()
    private var sharedSamples: [Float]
    private var workSamples: [Float]
    private var workMono: [Float]
    private var channelCount: Int
    private var channelStride: Int
    private var pendingSamplesCount: Int = 0
    private var hasPendingSamples = false
    private var availableBuses: [Int] = []
    private var activeBus: Int = 0
    private var isScanning = false
    private var scanCurrentBus: Int = 0
    private var scanMaxRMS: Float = 0
    private var scanResults: [Int: Float] = [:]
    private let scanDuration: TimeInterval = 0.5

    private var tapCount = 0
    private var analysisCount = 0
    private var detectionCount = 0
    private var lastDetectedFrequency: Float = 0
    private var lastMetricsLine: String = ""
    private var lastStatsLogTime: CFTimeInterval = 0
    private var lastPublishLogTime: CFTimeInterval = 0
    private var lastPublishedFrequency: Double = 0
    private let logger = Logger(subsystem: "io.github.simjuheun.GuitarToneLab", category: "AudioInput")

    @Published private(set) var frequency: Double = 0

    init() {
        let initialSize = Int(bufferSize)
        channelCount = 1
        channelStride = initialSize
        sharedSamples = [Float](repeating: 0, count: initialSize)
        workSamples = [Float](repeating: 0, count: initialSize)
        workMono = [Float](repeating: 0, count: initialSize)
    }

    func start() throws {
        guard !isRunning else { return }

        let inputNode = engine.inputNode
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        let outputSrText = String(format: "%.1f", outputFormat.sampleRate)
        logger.info("Output format sr=\(outputSrText) ch=\(outputFormat.channelCount)")

        availableBuses = []
        let maxBusToCheck = 3
        let inputBusCount = inputNode.numberOfInputs
        for bus in 0...maxBusToCheck {
            if bus < inputBusCount {
                let format = inputNode.inputFormat(forBus: bus)
                let srText = String(format: "%.1f", format.sampleRate)
                logger.info("Input bus \(bus) format sr=\(srText) ch=\(format.channelCount)")
                availableBuses.append(bus)
            } else {
                logger.info("Input bus \(bus) not available")
            }
        }

        engine.prepare()
        try engine.start()
        isRunning = true

        startBusScan()
    }

    func stop() {
        guard isRunning else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        DispatchQueue.main.async {
            self.updateFrequency(0)
        }
    }

    private func processSamples(sampleRate: Float) {
        processingQueue.async { [weak self] in
            guard let self = self else { return }
            defer {
                os_unfair_lock_lock(&self.processingLock)
                self.isProcessing = false
                os_unfair_lock_unlock(&self.processingLock)
            }

            os_unfair_lock_lock(&self.processingLock)
            let count = self.pendingSamplesCount
            let hasPending = self.hasPendingSamples
            let localChannelCount = self.channelCount
            let localStride = self.channelStride
            if hasPending {
                self.workSamples.withUnsafeMutableBufferPointer { dst in
                    self.sharedSamples.withUnsafeBufferPointer { src in
                        guard let dstPtr = dst.baseAddress, let srcPtr = src.baseAddress else { return }
                        let totalCount = localStride * localChannelCount
                        dstPtr.update(from: srcPtr, count: totalCount)
                    }
                }
                self.hasPendingSamples = false
            }
            self.analysisCount += 1
            os_unfair_lock_unlock(&self.processingLock)

            guard hasPending, count > 1 else { return }

            let now = CACurrentMediaTime()
            let shouldLog = now - self.lastStatsLogTime >= 1.0
            if self.isScanning || shouldLog {
                let metrics = self.computeChannelMetrics(samples: self.workSamples, count: count, channelCount: localChannelCount, stride: localStride)
                if self.isScanning {
                    if metrics.maxRMS > self.scanMaxRMS {
                        self.scanMaxRMS = metrics.maxRMS
                    }
                }
                if shouldLog {
                    self.maybeLogStats(metricsLine: metrics.line, now: now)
                }
            }

            if self.isScanning {
                return
            }

            if localChannelCount > 1 {
                self.downmixToMono(samples: self.workSamples, mono: &self.workMono, count: count, channelCount: localChannelCount, stride: localStride)
            } else {
                self.workMono.withUnsafeMutableBufferPointer { dst in
                    guard let dstPtr = dst.baseAddress else { return }
                    self.workSamples.withUnsafeBufferPointer { src in
                        guard let srcPtr = src.baseAddress else { return }
                        dstPtr.update(from: srcPtr, count: count)
                    }
                }
            }

            let detected = self.pitchDetector.detectPitch(from: self.workMono, count: count, sampleRate: sampleRate)
            os_unfair_lock_lock(&self.processingLock)
            if let detected {
                self.detectionCount += 1
                self.lastDetectedFrequency = detected
            }
            os_unfair_lock_unlock(&self.processingLock)

            guard let detected else {
                DispatchQueue.main.async {
                    self.updateFrequency(0)
                }
                return
            }

            let newFrequency = Double(detected)
            let smoothed: Double
            if let previous = self.smoothedFrequency {
                smoothed = previous * (1.0 - self.smoothingFactor) + newFrequency * self.smoothingFactor
            } else {
                smoothed = newFrequency
            }
            self.smoothedFrequency = smoothed

            DispatchQueue.main.async {
                self.updateFrequency(smoothed)
            }
        }
    }

    private func computeChannelMetrics(samples: [Float], count: Int, channelCount: Int, stride: Int) -> (line: String, maxChannel: Int, maxRMS: Float) {
        var maxRMS: Float = 0
        var maxChannel = 0
        var parts: [String] = []
        parts.reserveCapacity(channelCount)

        for ch in 0..<channelCount {
            let offset = ch * stride
            var sumSquares: Float = 0
            var peak: Float = 0
            for i in 0..<count {
                let value = samples[offset + i]
                sumSquares += value * value
                let absValue = abs(value)
                if absValue > peak {
                    peak = absValue
                }
            }
            let rms = sqrtf(sumSquares / Float(count))
            if rms > maxRMS {
                maxRMS = rms
                maxChannel = ch
            }
            let rmsText = String(format: "%.6f", rms)
            let peakText = String(format: "%.6f", peak)
            parts.append("ch\(ch) rms=\(rmsText) peak=\(peakText)")
        }

        let metricsParts = [
            "chCount=\(channelCount) frameLength=\(count)",
            parts.joined(separator: " | "),
            "maxRMS=ch\(maxChannel)"
        ]
        let line = metricsParts.joined(separator: " | ")
        return (line, maxChannel, maxRMS)
    }

    private func downmixToMono(samples: [Float], mono: inout [Float], count: Int, channelCount: Int, stride: Int) {
        let denom = Float(channelCount)
        for i in 0..<count {
            var sum: Float = 0
            for ch in 0..<channelCount {
                sum += samples[ch * stride + i]
            }
            mono[i] = sum / denom
        }
    }

    private func maybeLogStats(metricsLine: String, now: CFTimeInterval) {
        lastStatsLogTime = now

        os_unfair_lock_lock(&processingLock)
        let taps = tapCount
        let analyses = analysisCount
        let detections = detectionCount
        let lastFreq = lastDetectedFrequency
        self.lastMetricsLine = metricsLine
        let currentBus = self.isScanning ? self.scanCurrentBus : self.activeBus
        tapCount = 0
        analysisCount = 0
        detectionCount = 0
        os_unfair_lock_unlock(&processingLock)

        let lastFreqText = String(format: "%.2f", lastFreq)
        let summaryParts = [
            "bus=\(currentBus)",
            "Tap/s=\(taps)",
            "Analysis/s=\(analyses)",
            "Detect/s=\(detections)",
            "LastFreq=\(lastFreqText)",
            self.lastMetricsLine
        ]
        logger.info("\(summaryParts.joined(separator: " | "))")
    }

    @MainActor
    private func updateFrequency(_ value: Double) {
        frequency = value
        let now = CACurrentMediaTime()
        let delta = abs(value - lastPublishedFrequency)
        if delta > 1.0, now - lastPublishLogTime >= 1.0 {
            lastPublishLogTime = now
            lastPublishedFrequency = value
            logger.info("Published frequency=\(value, format: .fixed(precision: 2))")
        }
    }

    private func configureBuffers(channelCount: Int) {
        os_unfair_lock_lock(&processingLock)
        self.channelCount = max(1, channelCount)
        channelStride = Int(bufferSize)
        sharedSamples = [Float](repeating: 0, count: channelStride * self.channelCount)
        workSamples = [Float](repeating: 0, count: channelStride * self.channelCount)
        workMono = [Float](repeating: 0, count: channelStride)
        os_unfair_lock_unlock(&processingLock)
    }

    private func installTap(on bus: Int, format: AVAudioFormat) {
        let sampleRate = format.sampleRate
        engine.inputNode.installTap(onBus: bus, bufferSize: bufferSize, format: format) { [weak self] buffer, _ in
            guard let self = self else { return }
            let frameCount = Int(buffer.frameLength)
            let bufferChannels = Int(buffer.format.channelCount)
            guard let channelData = buffer.floatChannelData, frameCount > 1 else { return }
            let copyCount = min(frameCount, self.channelStride)
            self.sharedSamples.withUnsafeMutableBufferPointer { dst in
                guard let dstPtr = dst.baseAddress else { return }
                let channelLimit = min(bufferChannels, self.channelCount)
                for ch in 0..<channelLimit {
                    let dstOffset = ch * self.channelStride
                    let dstChannel = dstPtr.advanced(by: dstOffset)
                    dstChannel.update(from: channelData[ch], count: copyCount)
                }
            }

            var shouldProcess = false
            os_unfair_lock_lock(&self.processingLock)
            self.tapCount += 1
            self.pendingSamplesCount = copyCount
            self.hasPendingSamples = true
            if !self.isProcessing {
                self.isProcessing = true
                shouldProcess = true
            }
            os_unfair_lock_unlock(&self.processingLock)

            guard shouldProcess else { return }
            self.processSamples(sampleRate: Float(sampleRate))
        }
    }

    private func startBusScan() {
        scanQueue.async { [weak self] in
            guard let self = self else { return }
            guard !self.availableBuses.isEmpty else {
                self.activeBus = 0
                let format = self.engine.inputNode.inputFormat(forBus: 0)
                self.configureBuffers(channelCount: Int(format.channelCount))
                self.installTap(on: 0, format: format)
                return
            }

            self.isScanning = true
            self.scanResults = [:]

            for bus in self.availableBuses {
                let format = self.engine.inputNode.inputFormat(forBus: bus)
                self.scanCurrentBus = bus
                self.scanMaxRMS = 0
                self.configureBuffers(channelCount: Int(format.channelCount))
                self.engine.inputNode.removeTap(onBus: bus)
                self.installTap(on: bus, format: format)
                Thread.sleep(forTimeInterval: self.scanDuration)
                self.engine.inputNode.removeTap(onBus: bus)
                self.scanResults[bus] = self.scanMaxRMS
                let rmsText = String(format: "%.6f", self.scanMaxRMS)
                self.logger.info("Scan bus \(bus) maxRMS=\(rmsText)")
            }

            let best = self.scanResults.max { $0.value < $1.value }?.key ?? self.availableBuses[0]
            self.activeBus = best
            let bestRMS = self.scanResults[best] ?? 0
            let bestRmsText = String(format: "%.6f", bestRMS)
            let bestFormat = self.engine.inputNode.inputFormat(forBus: best)
            self.configureBuffers(channelCount: Int(bestFormat.channelCount))
            self.logger.info("Selected input bus \(best) maxRMS=\(bestRmsText)")
            self.isScanning = false
            self.installTap(on: best, format: bestFormat)
        }
    }
}
