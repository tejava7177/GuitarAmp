//
//  PitchDetector.swift
//  GuitarToneLab
//
//  Created by 심주흔 on 1/23/26.
//

import Foundation

final class PitchDetector {
    private let minFrequency: Float = 35.0
    private let maxFrequency: Float = 1000.0
    private let minRMS: Float = 1e-8

    func detectPitch(from samples: [Float], count: Int, sampleRate: Float) -> Float? {
        let count = min(count, samples.count)
        if count < 2 { return nil }

        var mean: Float = 0
        for i in 0..<count {
            mean += samples[i]
        }
        mean /= Float(count)

        var windowed = [Float](repeating: 0, count: count)
        var rms: Float = 0
        let denom = Float(count - 1)
        for i in 0..<count {
            let sample = samples[i] - mean
            let window = 0.5 - 0.5 * cosf(2.0 * .pi * Float(i) / denom)
            let value = sample * window
            windowed[i] = value
            rms += value * value
        }
        rms = sqrtf(rms / Float(count))
        if rms < minRMS { return nil }

        let minLag = max(1, Int(sampleRate / maxFrequency))
        let maxLag = min(count - 1, Int(sampleRate / minFrequency))
        if minLag >= maxLag { return nil }

        var bestLag = 0
        var bestCorrelation: Float = 0
        for lag in minLag...maxLag {
            var sum: Float = 0
            for i in 0..<(count - lag) {
                sum += windowed[i] * windowed[i + lag]
            }
            if sum > bestCorrelation {
                bestCorrelation = sum
                bestLag = lag
            }
        }

        guard bestLag > 0 else { return nil }
        let frequency = sampleRate / Float(bestLag)
        if frequency.isFinite && frequency > 0 {
            return frequency
        }
        return nil
    }
}
