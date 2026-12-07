import SwiftUI

@main
struct WattuneApp: App {
    @StateObject private var logger = PhoneLogger()
    var body: some Scene { WindowGroup { LoggerView(logger: logger) } }
}

struct LoggerView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var label = "Phone drive"
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label("Wireless prototype · simulation only", systemImage: "testtube.2")
                        .foregroundStyle(.orange)
                    Text("Jetta GLI · RPM and speed first").font(.headline)
                    Text(logger.message).font(.callout)
                    Text("Real vehicle logging and locked-screen reliability have not been validated.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Adapter") {
                    Button("Find Wattune adapter") { logger.scan() }.disabled(logger.recording)
                    ForEach(logger.devices, id: \.identifier) { device in
                        Button(device.name ?? "Wattune adapter") { logger.connect(device) }.disabled(logger.recording)
                    }
                    Text(logger.ready ? "Bluetooth connected" : "Bluetooth disconnected")
                }
                Section("Recording") {
                    TextField("Recording name", text: $label).disabled(logger.recording)
                    if logger.recording {
                        Button(logger.stopping ? "Finishing…" : "Stop and save") { logger.stop() }.disabled(logger.stopping)
                        Button("Save as interrupted") { logger.saveInterrupted() }
                        Text("Use interrupted save if the adapter cannot reconnect. Buffered readings may be missing.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Start simulation recording") { logger.start(label: label) }.disabled(!logger.ready)
                    }
                    LabeledContent("Saved samples", value: "\(logger.samples)")
                    LabeledContent("Missing samples", value: "\(logger.missing)")
                }
                Section("Last received · simulated values") {
                    LabeledContent("Engine speed", value: logger.rpm.map { String(format: "%.0f rpm", $0) } ?? "—")
                    LabeledContent("Vehicle speed", value: logger.speed.map { String(format: "%.0f km/h", $0) } ?? "—")
                    if let date = logger.lastReading { Text("Received \(date, style: .relative) ago").font(.caption) }
                    Text("These are last received values, not proof of a live connection.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Saved on this iPhone") {
                    if logger.files.isEmpty { Text("Saved recordings will appear here.") }
                    ForEach(logger.files, id: \.self) { file in
                        ShareLink(item: file) { Label(file.lastPathComponent, systemImage: "square.and.arrow.up") }
                    }
                    Text("Share a file to your Windows laptop, then open Import Phone Recording. No cloud account is required.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Wattune")
        }
    }
}
