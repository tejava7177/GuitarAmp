import SwiftUI
import Combine

struct ContentView: View {
    @StateObject private var vm = TunerViewModel()

    private var deviceUIDBinding: Binding<String> {
        Binding(
            get: { vm.selectedDeviceUID ?? "" },
            set: { uid in vm.setSelectedDevice(uid: uid) }
        )
    }

    var body: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Input Device").font(.headline)

                Picker("Backend", selection: $vm.selectedBackend) {
                    ForEach(TunerViewModel.CaptureBackend.allCases) { backend in
                        Text(backend.rawValue).tag(backend)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: vm.selectedBackend) { _, newValue in
                    vm.setSelectedBackend(newValue)
                }

                Picker("Input Device", selection: deviceUIDBinding) {
                    Text("Select an input device").tag("")
                    ForEach(vm.devices, id: \.uid) { device in
                        Text(device.name).tag(device.uid)
                    }
                }
                .labelsHidden()

                Button(vm.isRunning ? "Stop" : "Start") {
                    vm.isRunning ? vm.stop() : vm.start()
                }
                .disabled((vm.selectedDeviceUID ?? "").isEmpty)
            }

            Text("GuitarToneLab Tuner").font(.title)

            Text(String(format: "%.2f Hz", vm.frequency))
                .font(.title2)
                .monospacedDigit()

            Text(vm.noteText)
                .font(.system(size: 64, weight: .bold))
                .monospacedDigit()

            Text("cents: \(vm.centsText)")
                .font(.headline)
                .monospacedDigit()
        }
        .padding(24)
        .onAppear { vm.refreshDevices() }
        .onDisappear { vm.stop() }
    }
}
