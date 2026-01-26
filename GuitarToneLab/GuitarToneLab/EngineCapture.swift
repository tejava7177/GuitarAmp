//
//  EngineCapture.swift
//  GuitarToneLab
//
//  Created by 심주흔 on 1/26/26.
//

import AVFoundation

final class EngineCapture: AudioCapture {
    private let engine = AVAudioEngine()
    private let bufferSize: AVAudioFrameCount = 2048
    private let analysisQueue = DispatchQueue(label: "capture.engine.analysis", qos: .userInitiated)

    var onSamples: (([Float], Double) -> Void)?

    private(set) var sampleRate: Double = 48_000
    private(set) var channelCount: Int = 1

    func start() throws {
        let input = engine.inputNode
        let format = input.inputFormat(forBus: 0)

        sampleRate = format.sampleRate
        channelCount = Int(format.channelCount)

        print("[AudioDiag] backend=Engine inputFormat sampleRate=\(sampleRate) ch=\(channelCount)")

        input.removeTap(onBus: 0)

        input.installTap(onBus: 0, bufferSize: bufferSize, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            guard let data = buffer.floatChannelData else { return }

            let n = Int(buffer.frameLength)
            let chCount = Int(buffer.format.channelCount)

            // tap thread에서는 "복사"만 하고 바로 빠져나오도록 최소화
            // 채널 다운믹스는 analysisQueue에서 수행
            var interleaved = [Float](repeating: 0, count: n * chCount)
            for ch in 0..<chCount {
                let src = data[ch]
                for i in 0..<n {
                    interleaved[i * chCount + ch] = src[i]
                }
            }

            self.analysisQueue.async { [weak self] in
                guard let self else { return }
                // downmix to mono
                var mono = [Float](repeating: 0, count: n)
                for i in 0..<n {
                    var s: Float = 0
                    for ch in 0..<chCount { s += interleaved[i * chCount + ch] }
                    mono[i] = s / Float(chCount)
                }
                self.onSamples?(mono, self.sampleRate)
            }
        }

        print("[AudioDiag] backend=Engine tap=installed")

        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    var diagnosticsInputDescription: String {
        "sampleRate=\(sampleRate) ch=\(channelCount)"
    }
}
