import SwiftUI

struct ContentView: View {
    @StateObject private var audio = AudioInputManager()

    var body: some View {
        let freq = audio.frequency
        let note = (freq > 0) ? TunerModel.toNote(frequency: freq) : nil

        VStack(spacing: 14) {
            Text("GuitarToneLab Tuner").font(.title)

            Text(String(format: "%.2f Hz", freq))
                .font(.title2)
                .monospacedDigit()

            if let note {
                Text(note.name)
                    .font(.system(size: 64, weight: .bold))
                    .monospacedDigit()

                Text("cents: \(note.cents)")
                    .font(.headline)
                    .monospacedDigit()
            } else {
                Text("Play a note…")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .onAppear {
            do {
                try audio.start()
            } catch {
                audio.stop()
            }
        }
        .onDisappear { audio.stop() }
    }
}
