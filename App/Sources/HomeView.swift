import ScrcpyCore
import SwiftUI

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @State private var editing: SavedDevice?
    @State private var connectNext: SavedDevice?

    var body: some View {
        NavigationView {
            List {
                if model.devices.isEmpty {
                    welcome
                } else {
                    Section {
                        ForEach(model.devices) { device in row(device) }
                    } footer: {
                        Text("Tap a phone to connect. Both phones must be on the same Wi-Fi.")
                    }
                }
            }
            .navigationTitle("My phones")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { editing = SavedDevice() } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add phone")
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(item: $editing, onDismiss: connectAfterEditing) { device in
            DeviceEditor(device: device, isNew: !model.devices.contains { $0.id == device.id }) { saved, connect in
                model.save(saved)
                if connect { connectNext = saved }
            }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(get: { model.message != nil }, set: { if !$0 { model.message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.message ?? "")
        }
    }

    private var welcome: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "iphone.radiowaves.left.and.right")
                    .font(.largeTitle)
                    .foregroundColor(.accentColor)
                Text("Control an Android phone from here").font(.headline)
                Text(
                    "1. On the Android phone, turn on USB debugging and wireless ADB on port 5555.\n"
                        + "2. Put both phones on the same Wi-Fi.\n"
                        + "3. Add the phone here with its IP address."
                )
                .font(.subheadline)
                .foregroundColor(.secondary)
                Button("Add phone") { editing = SavedDevice() }
                    .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 8)
        }
    }

    private func row(_ device: SavedDevice) -> some View {
        HStack {
            Button { model.connect(device) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(device.title).font(.headline).foregroundColor(.primary)
                    Text("\(device.host):\(String(device.port))").font(.subheadline).foregroundColor(.secondary)
                    Text(device.settings.summary).font(.caption).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button { editing = device } label: { Image(systemName: "slider.horizontal.3").padding(8) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Settings for \(device.title)")
        }
        .swipeActions {
            Button("Delete", role: .destructive) { model.remove(device) }
        }
    }

    /// The sheet has to be gone before the stream can open.
    private func connectAfterEditing() {
        guard let device = connectNext else { return }
        connectNext = nil
        model.connect(device)
    }
}

struct DeviceEditor: View {
    let isNew: Bool
    let onSave: (SavedDevice, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var device: SavedDevice
    @State private var port: String

    init(device: SavedDevice, isNew: Bool, onSave: @escaping (SavedDevice, Bool) -> Void) {
        self.isNew = isNew
        self.onSave = onSave
        _device = State(initialValue: device)
        _port = State(initialValue: String(device.port))
    }

    private var portNumber: Int? { Int(port).flatMap { (1...65535).contains($0) ? $0 : nil } }
    private var isValid: Bool { SavedDevice.isValidHost(device.host) && portNumber != nil }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Name (optional)", text: $device.name)
                    TextField("IP address, like 192.168.1.20", text: $device.host)
                        .keyboardType(.numbersAndPunctuation)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    HStack {
                        Text("Port")
                        TextField("5555", text: $port)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                    }
                } header: {
                    Text("Phone")
                }
                Section {
                    HStack {
                        preset("Balanced", size: 1280, bitrate: 4, fps: 0)
                        preset("Game", size: 1600, bitrate: 12, fps: 60)
                    }
                    slider(
                        "Picture size", value: "\(device.settings.maxSize) px",
                        number: $device.settings.maxSize, in: 640...2560, step: 80
                    )
                    slider(
                        "Bitrate", value: "\(device.settings.bitrateMbps) Mbps",
                        number: $device.settings.bitrateMbps, in: 1...60, step: 1
                    )
                    Picker("Frame rate limit", selection: $device.settings.maxFps) {
                        ForEach(StreamSettings.fpsChoices, id: \.self) { fps in
                            Text(fps == 0 ? "None" : "\(fps) FPS").tag(fps)
                        }
                    }
                    Toggle("Sound", isOn: $device.settings.audio)
                } header: {
                    Text("Picture and sound")
                } footer: {
                    Text("Sound needs Android 11 or newer, or Android 10 with root.")
                }
                Section {
                    Button("Save and connect") { save(connect: true) }.disabled(!isValid)
                }
            }
            .navigationTitle(isNew ? "Add phone" : "Edit phone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(connect: false) }.disabled(!isValid)
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func preset(_ title: String, size: Int, bitrate: Int, fps: Int) -> some View {
        let current = device.settings
        let selected = current.maxSize == size && current.bitrateMbps == bitrate && current.maxFps == fps
        return Button(title) {
            device.settings.maxSize = size
            device.settings.bitrateMbps = bitrate
            device.settings.maxFps = fps
        }
        .buttonStyle(.bordered)
        .tint(selected ? .accentColor : .gray)
    }

    private func slider(
        _ title: String, value: String, number: Binding<Int>, in range: ClosedRange<Double>, step: Double
    ) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(value).foregroundColor(.secondary)
            }
            Slider(
                value: Binding(get: { Double(number.wrappedValue) }, set: { number.wrappedValue = Int($0) }),
                in: range,
                step: step
            )
            .accessibilityLabel(title)
            .accessibilityValue(value)
        }
    }

    private func save(connect: Bool) {
        guard let number = portNumber else { return }
        var result = device
        result.host = SavedDevice.cleanHost(device.host)
        result.name = device.name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.port = number
        onSave(result, connect)
        dismiss()
    }
}
