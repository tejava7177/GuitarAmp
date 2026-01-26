import Foundation

final class PitchDetector {
    enum Mode { case guitar, bass, auto }

    struct DetectionResult {
        let frequency: Double?
        let confidence: Double
    }

    private static var lastLogTime: TimeInterval = 0

    func detect(samples: [Float], sampleRate: Double, mode: Mode) -> DetectionResult {
        let n = samples.count
        if n < 2048 { return DetectionResult(frequency: nil, confidence: 0) } // 기타 저음 안정성

        let (minFreq, maxFreq): (Double, Double)
        switch mode {
        case .guitar: (minFreq, maxFreq) = (70, 400)
        case .bass:   (minFreq, maxFreq) = (35, 250)
        case .auto:   (minFreq, maxFreq) = (35, 1000)
        }

        // DC 제거 + Hann window + 에너지
        var x = samples
        let mean = x.reduce(0, +) / Float(n)

        var sumSquares: Double = 0
        for i in 0..<n {
            let w = 0.5 - 0.5 * cos(2.0 * Double.pi * Double(i) / Double(n - 1))
            let v = (x[i] - mean) * Float(w)
            x[i] = v
            let dv = Double(v)
            sumSquares += dv * dv
        }

        let r0 = sumSquares
        if r0 <= 1e-12 { return DetectionResult(frequency: nil, confidence: 0) }

        let rms = sqrt(r0 / Double(n))
        if rms < 1e-6 { return DetectionResult(frequency: nil, confidence: 0) }

        let minLag = max(1, Int(sampleRate / maxFreq))
        let maxLag = Int(sampleRate / minFreq)
        if maxLag >= n { return DetectionResult(frequency: nil, confidence: 0) }

        var bestLag = 0
        var bestNorm: Double = -Double.greatestFiniteMagnitude

        for lag in minLag...maxLag {
            var corr: Double = 0
            var i = 0
            while i + lag < n {
                corr += Double(x[i] * x[i + lag])
                i += 1
            }
            let norm = corr / r0
            if norm > bestNorm {
                bestNorm = norm
                bestLag = lag
            }
        }

        if bestLag == 0 { return DetectionResult(frequency: nil, confidence: 0) }

        let confidence = max(0, min(1, bestNorm))
        if confidence < 0.25 { // “일단 잡히게” 시작값 (필요하면 0.20까지 낮춰도 OK)
            return DetectionResult(frequency: nil, confidence: confidence)
        }

        let freq = sampleRate / Double(bestLag)

        let now = CFAbsoluteTimeGetCurrent()
        if now - Self.lastLogTime >= 1.0 {
            Self.lastLogTime = now
            print(String(format: "[AudioDiag] detectorRMS=%.6f bestLag=%d bestNorm=%.3f freq=%.2f",
                         rms, bestLag, bestNorm, freq))
        }

        return DetectionResult(frequency: freq, confidence: confidence)
    }
}
