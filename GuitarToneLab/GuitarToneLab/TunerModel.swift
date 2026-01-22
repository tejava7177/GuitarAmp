//
//  TunerModel.swift
//  GuitarToneLab
//
//  Created by 심주흔 on 1/23/26.
//

import Foundation

struct TunerNote {
    let name: String
    let cents: Int
    let nearestFreq: Double
}

enum TunerModel {
    static func toNote(frequency: Double, a4: Double = 440.0) -> TunerNote {
        let midi = 69 + 12 * log2(frequency / a4)
        let nearest = Int(round(midi))
        let nearestFreq = a4 * pow(2.0, Double(nearest - 69) / 12.0)
        let cents = Int(round(1200 * log2(frequency / nearestFreq)))

        let names = ["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"]
        let noteName = names[(nearest % 12 + 12) % 12]
        let octave = (nearest / 12) - 1
        return TunerNote(name: "\(noteName)\(octave)", cents: cents, nearestFreq: nearestFreq)
    }
}
