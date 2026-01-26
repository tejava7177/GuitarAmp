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
        if n < 2048 { return .init(frequency: nil, confidence: 0) }

        let (minFreq, maxFreq): (Double, Double) = {
            switch mode {
            case .guitar: return (70, 1200)
            case .bass:   return (35, 500)
            case .auto:   return (35, 1500)
            }
        }()

        // --- Preprocess: DC 제거 + 간단한 soft clip + attack skip ---
        var x = samples
        let mean = x.reduce(0, +) / Float(n)
        for i in 0..<n {
            var v = x[i] - mean
            // soft clip (기본음 강화)
            v = max(-0.8, min(0.8, v))
            x[i] = v
        }
        let skip = min(n - 1, Int(sampleRate * 0.015)) // 15ms
        if skip > 0 {
            for i in 0..<skip { x[i] = 0 }
        }

        // 에너지 체크
        var r0: Double = 0
        for v in x {
            let dv = Double(v)
            r0 += dv * dv
        }
        let rms = sqrt(r0 / Double(n))
        if rms < 1e-8 { return .init(frequency: nil, confidence: 0) }

        // --- YIN difference function d(tau) ---
        let minLag = max(2, Int(sampleRate / maxFreq))
        let maxLag = min(n / 2 - 1, Int(sampleRate / minFreq))
        if maxLag <= minLag { return .init(frequency: nil, confidence: 0) }

        var diff = [Double](repeating: 0, count: maxLag + 1)

        // d(tau) = sum (x[i] - x[i+tau])^2
        // (O(n*lag)지만 n=2048~4096이면 충분히 돌아감)
        for tau in 1...maxLag {
            var sum: Double = 0
            var i = 0
            while i + tau < n {
                let d = Double(x[i] - x[i + tau])
                sum += d * d
                i += 1
            }
            diff[tau] = sum
        }

        // --- CMNDF (cumulative mean normalized difference) ---
        var cmndf = [Double](repeating: 1, count: maxLag + 1)
        var runningSum: Double = 0
        for tau in 1...maxLag {
            runningSum += diff[tau]
            cmndf[tau] = diff[tau] * Double(tau) / max(runningSum, 1e-12)
        }

        // --- pick first dip under threshold ---
        let threshold = 0.15
        var tauEstimate: Int? = nil
        var bestVal: Double = 1e9

        for tau in minLag...maxLag {
            let v = cmndf[tau]
            if v < threshold {
                // local minimum 탐색
                var t = tau
                while t + 1 <= maxLag, cmndf[t + 1] < cmndf[t] { t += 1 }
                tauEstimate = t
                bestVal = cmndf[t]
                break
            }
            if v < bestVal {
                bestVal = v
                tauEstimate = tau
            }
        }

        guard let tau = tauEstimate, tau > 0 else {
            return .init(frequency: nil, confidence: 0)
        }

        // --- parabolic interpolation for better precision ---
        let tauD = Double(tau)
        if tau > 1 && tau < maxLag {
            let s0 = cmndf[tau - 1]
            let s1 = cmndf[tau]
            let s2 = cmndf[tau + 1]
            let a = (s0 + s2 - 2 * s1)
            if abs(a) > 1e-12 {
                let b = (s2 - s0) / 2
                let shift = -b / a
                let refined = tauD + shift
                let freq = sampleRate / refined
                let conf = max(0, min(1, 1 - bestVal))
                log(rms: rms, tau: refined, cmndf: bestVal, freq: freq)
                return .init(frequency: freq, confidence: conf)
            }
        }

        let freq = sampleRate / Double(tau)
        let conf = max(0, min(1, 1 - bestVal))
        log(rms: rms, tau: Double(tau), cmndf: bestVal, freq: freq)
        return .init(frequency: freq, confidence: conf)
    }

    private func log(rms: Double, tau: Double, cmndf: Double, freq: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        if now - Self.lastLogTime >= 1.0 {
            Self.lastLogTime = now
            print(String(format: "[AudioDiag] detectorRMS=%.6f tau=%.2f cmndf=%.3f freq=%.2f", rms, tau, cmndf, freq))
        }
    }
}
