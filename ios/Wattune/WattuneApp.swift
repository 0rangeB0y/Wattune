import SwiftUI
import GoogleSignIn

@main
@MainActor
struct WattuneApp: App {
    @UIApplicationDelegateAdaptor(WattuneAppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var logger = PhoneLogger()
    var body: some Scene {
        WindowGroup {
            LoggerView(logger: logger)
                .onOpenURL { url in if DriveSync.shared.configured { _ = GIDSignIn.sharedInstance.handle(url) } }
                .onChange(of: scenePhase) { phase in if phase == .active { DriveSync.shared.refresh() } }
        }
    }
}

@MainActor
struct LoggerView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var label = "Phone drive"
    @State private var stressRate: UInt32 = 200
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(!logger.adapterStatusConfirmed ? "Wireless adapter · awaiting status" : (logger.simulated ? "Wireless prototype · simulation" : "Wireless car logger · all supported channels"), systemImage: !logger.adapterStatusConfirmed ? "antenna.radiowaves.left.and.right" : (logger.simulated ? "testtube.2" : "car"))
                        .foregroundStyle(.orange)
                    Text("Jetta GLI · 62 defined measurements").font(.headline)
                    Text(logger.message).font(.callout)
                    Text("Unavailable channels stay blank. Unverified values keep their warnings. First car test: parked.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Adapter") {
                    Button("Find Wattune adapter") { logger.scan() }.disabled(logger.recording)
                    ForEach(logger.devices, id: \.identifier) { device in
                        Button(device.name ?? "Wattune adapter") { logger.connect(device) }.disabled(logger.recording)
                    }
                    Text(logger.connectionStatus)
                    Text(logger.identityStatus).font(.caption)
                }
                Section("Recording") {
                    Toggle("Automatically save and continue", isOn: $logger.automaticSegments).disabled(logger.recording || logger.rolloverPending)
                    TextField("Recording name", text: $label).disabled(logger.recording)
                    LabeledContent("Current segment", value: String(logger.segmentNumber))
                    if logger.rolloverPending {
                        Text("Saved. Waiting for the adapter to start the next segment.")
                        Button("End continuous recording") { logger.stop() }
                    }
                    if logger.recording {
                        Button(logger.stopTimedOut ? "Retry stop" : (logger.stopping ? "Finishing…" : "Stop and save")) { logger.stop() }.disabled(logger.stopping && !logger.stopTimedOut)
                        if logger.stopping && logger.automaticSegments {
                            Button("End recording after this save") { logger.stop() }
                        }
                        Button("Save as interrupted") { logger.saveInterrupted() }
                        Text("Use interrupted save if the adapter cannot reconnect. Buffered readings may be missing.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button("Record all supported car measurements") { logger.start(label: label) }.disabled(!logger.ready || logger.rolloverPending)
                    }
                    LabeledContent("Saved samples", value: "\(logger.samples)")
                    LabeledContent("Missing samples", value: "\(logger.missing)")
                }
                Section("Recording throughput") {
                    LabeledContent("Received readings / second", value: String(format: "%.1f", logger.receivedRate))
                    LabeledContent("Acquired readings / second", value: String(format: "%.1f", logger.acquiredRate))
                    LabeledContent("Recording size", value: String(format: "%.1f / 64 MB", logger.storageMB))
                    Text("After 10% file usage, saves at a confirmed 3-second stop. Near the size limit, saves automatically with room reserved to drain the adapter, then continues. Brief gaps between segments are retained. Yellow means a segment is nearly full; you do not need to stop driving.").font(.caption).foregroundStyle(.secondary)
                    LabeledContent("Adapter buffer", value: "\(logger.buffered) / 2048")
                    LabeledContent("Read failures (up to 255)", value: "\(logger.readErrors)")
                    LabeledContent("Longest receipt pause", value: String(format: "%.2f s", logger.maxReceiptGap))
                    LabeledContent("Latest save time", value: String(format: "%.1f ms", logger.saveLatencyMs))
                    if logger.throttled { Text("Collection slowed while the phone catches up.").foregroundStyle(.orange) }
                    Text("Rates count individual readings across all channels. Each channel shows its own update interval.").font(.caption).foregroundStyle(.secondary)
                }
                if !logger.recording {
                    Section("Simulated throughput test") {
                        Picker("Combined readings / second", selection: $stressRate) {
                            Text("200 / second").tag(UInt32(200))
                            Text("400 / second").tag(UInt32(400))
                        }
                        Button("Test Bluetooth throughput") { logger.start(label: "SIMULATION throughput", stressRate: stressRate) }.disabled(!logger.ready)
                        Text("Sends all 62 channels with simulated values. This test makes no phone-initiated car requests. Test with the screen locked, then export the recording for analysis.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Measurements · \(logger.readings.count) / 62 received") {
                    ForEach(MeasurementDefinition.all) { definition in
                        DisclosureGroup {
                            Text(definition.note).font(.caption)
                            Text("Definition: \(definition.quality)").font(.caption).foregroundStyle(.secondary)
                            if let reading = logger.readings[definition.id] {
                                Text(String(format: "Reading age: %.2f s", logger.age(of: reading))).font(.caption)
                                if let interval = reading.interval { Text(String(format: "Latest acquisition interval: %.3f s", interval)).font(.caption) }
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(definition.label).font(.subheadline)
                                if let reading = logger.readings[definition.id] {
                                    Text(String(format: "%.3g %@", reading.value, definition.unit)).font(.headline)
                                    if logger.age(of: reading) > max(2, definition.period * 3) {
                                        Text("Stale reading").font(.caption).foregroundStyle(.orange)
                                    }
                                } else { Text("Not received").font(.caption).foregroundStyle(.secondary) }
                                if ["unverified", "unmapped", "sensor-status-unverified"].contains(definition.quality) {
                                    Text("Unverified interpretation — expand for details").font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
                DriveSyncPanel()
                CoveragePanel()
                Section("Saved on this iPhone") {
                    if logger.files.isEmpty { Text("Saved recordings will appear here.") }
                    ForEach(logger.files, id: \.self) { file in
                        ShareLink(item: file) { Label(file.lastPathComponent, systemImage: "square.and.arrow.up") }
                    }
                    Text("Connected Google Drive uploads saved files automatically. Share remains available for manual export.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Wattune")
        }
    }
}
