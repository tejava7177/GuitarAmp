//
//  Untitled.swift
//  GuitarToneLab
//
//  Created by 심주흔 on 1/26/26.
//

import Foundation

protocol AudioCapture: AnyObject {
    var sampleRate: Double { get }
    var channelCount: Int { get }
    var onSamples: (([Float], Double) -> Void)? { get set } // mono samples + sampleRate

    func start() throws
    func stop()
}

