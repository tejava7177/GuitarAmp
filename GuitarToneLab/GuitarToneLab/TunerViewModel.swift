import Foundation
import Combine
import CoreAudio

final class TunerViewModel: ObservableObject {

    enum CaptureBackend: String, CaseIterable, Identifiable {
        case auhal = "AUHAL"
        case audioQueue = "AudioQueue"
        var id: String { rawValue }
    }

    @Published var frequency: Double = 0
    @Published var confidence: Double = 0
    @Published var isRunning: Bool = false

    @Published var devices: [AudioInputDevice] = []
    @Published var selectedDeviceUID: String?
    @Published var selectedBackend: CaptureBackend = .auhal

    @Published var mode: PitchDetector.Mode = .guitar

    private let detector = PitchDetector()
    private var capture: AudioCapture?
    private let analysisQueue = DispatchQueue(label: "tuner.vm.analysis", qos: .userInitiated)
    private var rollingBuffer: [Float] = []
    private let detectWindowSize = 2048
    private let hopSize = 512

    // MARK: - Public API

    func refreshDevices() {
        devices = AudioDeviceManager.listInputDevices()

        // 선택된 장치가 사라졌으면 해제
        if let uid = selectedDeviceUID, !devices.contains(where: { $0.uid == uid }) {
            selectedDeviceUID = nil
        }
    }

    func setSelectedDevice(uid: String) {
        let trimmed = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedDeviceUID = trimmed.isEmpty ? nil : trimmed

        if isRunning {
            stop()
            start()
        }
    }

    func setSelectedBackend(_ backend: CaptureBackend) {
        guard selectedBackend != backend else { return }
        selectedBackend = backend

        if isRunning {
            stop()
            start()
        }
    }

    func start() {
        guard let uid = selectedDeviceUID,
              let device = devices.first(where: { $0.uid == uid })
        else { return }

        stop()

        do {
            switch selectedBackend {
            case .auhal:
                let auhal = AUHALCapture(selectedDeviceID: device.id)
                bind(capture: auhal)
                try auhal.start()
                capture = auhal

            case .audioQueue:
                let queue = AudioQueueCapture(selectedDeviceID: device.id)
                bind(capture: queue)
                try queue.start()
                capture = queue
            }

            DispatchQueue.main.async { self.isRunning = true }
        } catch {
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    func stop() {
        capture?.stop()
        capture = nil
        DispatchQueue.main.async {
            self.frequency = 0
            self.confidence = 0
            self.isRunning = false
        }
        rollingBuffer.removeAll(keepingCapacity: true)
    }

    // MARK: - Binding samples

    private func bind(capture: AudioCapture) {
        print("[VM] bind() called")

        capture.onSamples = { [weak self] mono, sr in
            guard let self else { return }

            let localMode = self.mode

            self.analysisQueue.async { [weak self] in
                guard let self else { return }
                self.rollingBuffer.append(contentsOf: mono)

                let maxKeep = self.detectWindowSize * 4
                if self.rollingBuffer.count > maxKeep {
                    self.rollingBuffer.removeFirst(self.rollingBuffer.count - maxKeep)
                }

                guard self.rollingBuffer.count >= self.detectWindowSize else { return }

                let start = self.rollingBuffer.count - self.detectWindowSize
                let window = Array(self.rollingBuffer[start..<self.rollingBuffer.count])

                let result = self.detector.detect(samples: window, sampleRate: sr, mode: localMode)

                if self.rollingBuffer.count >= self.hopSize {
                    self.rollingBuffer.removeFirst(self.hopSize)
                } else {
                    self.rollingBuffer.removeAll(keepingCapacity: true)
                }

                DispatchQueue.main.async {
                    self.confidence = result.confidence
                    if let f = result.frequency {
                        self.frequency = f
                    }
                }
            }
        }

        print("[VM] bind() finished")
    }

    // MARK: - UI Text

    var noteText: String {
        guard frequency > 0 else { return "-" }
        let a4 = 440.0
        let midi = 69 + 12 * log2(frequency / a4)
        let nearest = Int(round(midi))
        let names = ["C","C#","D","D#","E","F","F#","G","G#","A","A#","B"]
        let name = names[(nearest % 12 + 12) % 12]
        let octave = (nearest / 12) - 1
        return "\(name)\(octave)"
    }

    var centsText: String {
        guard frequency > 0 else { return "-" }
        let a4 = 440.0
        let midi = 69 + 12 * log2(frequency / a4)
        let nearest = Int(round(midi))
        let nearestFreq = a4 * pow(2.0, Double(nearest - 69) / 12.0)
        let cents = Int(round(1200 * log2(frequency / nearestFreq)))
        return "\(cents)"
    }
}
