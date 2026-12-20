import SwiftUI

@MainActor
struct DashboardView: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @ObservedObject var logger: PhoneLogger
    @ObservedObject private var drive = DriveSync.shared
    @State private var showStart = false
    @State private var showRecovery = false
    @State private var driveName = ""
    private var statusTitle: String {
        if logger.stopping { return "Saving your recording" }
        if logger.rolloverPending { return "Starting next segment" }
        if logger.recording { return logger.ready ? "Recording" : "Recording · connection interrupted" }
        if logger.checkingVIN { return "Checking VIN" }
        if logger.faultScanning { return "Scanning for faults" }
        if logger.otherCar != nil { return logger.savedCarName == nil ? "New car detected" : "Profile selected" }
        if logger.ready && logger.profile == nil { return "Vehicle identification required" }
        return logger.ready ? "Ready to record" : "Connect your adapter"
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("YOUR CAR").font(.caption.weight(.semibold)).tracking(2).foregroundStyle(.secondary)
                    Text(logger.vehicleName).font(.largeTitle.weight(.bold))
                    Text(logger.vehicleDetail).font(.subheadline).foregroundStyle(.secondary)
                }.padding(.top, 4)
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label(statusTitle, systemImage: logger.recording ? "record.circle" : (logger.ready ? "checkmark.circle" : "antenna.radiowaves.left.and.right"))
                            .font(.headline).foregroundStyle(logger.ready && !logger.stopping ? Color.teal : Color.primary)
                        Spacer(minLength: 0)
                        if logger.stopping || logger.rolloverPending { ProgressView() }
                    }
                    if logger.simulated && (logger.recording || !logger.readings.isEmpty) {
                        Label("SIMULATION · values are not from the car", systemImage: "testtube.2").font(.caption.weight(.semibold)).foregroundStyle(.orange)
                    }
                    if logger.message != logger.vehicleDetail && !logger.checkingVIN {
                        Text(logger.message).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    recordingControls
                    if logger.recording || logger.rolloverPending {
                        HStack { Text("Segment \(logger.segmentNumber)"); Spacer(); Text("\(logger.samples.formatted()) readings") }.font(.caption).foregroundStyle(.secondary)
                        if logger.missing > 0 { Label("\(logger.missing) lost packets", systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                        if logger.speedStale {
                            Label("Waiting for current speed data", systemImage: "clock").font(.caption).foregroundStyle(.orange)
                        }
                        if logger.continuity.speedGaps > 0 {
                            Label("Speed gaps · \(logger.continuity.summary)", systemImage: "waveform.path.ecg").font(.caption).foregroundStyle(.orange)
                        }
                        if logger.warmingUp {
                            Label("Warming up · Oil or coolant below the 80°C baseline target", systemImage: "thermometer.medium").font(.caption).foregroundStyle(.orange)
                        }
                    }
                }.dashboardCard()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(logger.recording && logger.ready ? "Live readings" : "Latest readings").font(.headline)
                        Spacer()
                        NavigationLink { MeasurementsView(logger: logger) } label: { Text("View all").font(.subheadline) }
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: textSize.isAccessibilitySize ? 260 : 145), spacing: 12)], spacing: 12) {
                        readingCard("Engine speed", id: 1, unit: "rpm", icon: "gauge")
                        readingCard("Speed", id: 2, unit: "mph", icon: "speedometer", scale: 0.621371)
                        readingCard("Coolant", id: 6, unit: "°C", icon: "thermometer.medium")
                        readingCard("Oil", id: 49, unit: "°C", icon: "drop")
                    }
                }
                VStack(spacing: 14) {
                    NavigationLink { AdapterView(logger: logger) } label: { dashboardLink("Adapter", detail: logger.connectionStatus, icon: "antenna.radiowaves.left.and.right") }
                    Text(logger.identityStatus).font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                    NavigationLink { DiagnosticsView(logger: logger) } label: { dashboardLink("Recording details", detail: logger.throttled ? "Phone is catching up" : "Delivery, storage and missing data", icon: "waveform.path.ecg") }
                }.dashboardCard()
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: drive.pending > 0 ? "icloud.and.arrow.up" : "icloud")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(drive.account.isEmpty ? "Uploads not connected" : (drive.pending > 0 ? "\(drive.pending) uploads waiting" : "Google Drive connected")).font(.subheadline.weight(.medium))
                        Text(drive.account.isEmpty ? "Connect Google Drive in Settings." : (drive.automatic ? (drive.cellular ? "Wi-Fi and cellular enabled" : "Waiting for Wi-Fi when needed") : "Automatic uploads paused")).font(.caption).foregroundStyle(.secondary)
                    }
                }.foregroundStyle(.secondary).padding(.horizontal, 4)
            }.padding(20)
        }.background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Wattune").navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showStart) {
            NavigationStack {
                Form {
                    Section("New recording") {
                        TextField("Optional drive name", text: $driveName).textInputAutocapitalization(.sentences)
                        Text(logger.vehicleName + " · " + logger.vehicleDetail).foregroundStyle(.secondary)
                    }
                    Section {
                        Label(logger.automaticSegments ? "Continuous recording is on" : "Single recording", systemImage: "repeat")
                        Text("Start while parked. You can lock the screen. For a confirmed save, tap Stop & save before switching off the ignition. If the ECU goes quiet after a parked shutdown, Wattune also tries to save automatically.").font(.callout)
                    }
                    Button("Start recording") {
                        let label = driveName.trimmingCharacters(in: .whitespacesAndNewlines)
                        logger.start(label: label.isEmpty ? logger.vehicleName + " drive" : label); showStart = false
                    }.disabled(!logger.canIdentify || logger.profile == nil)
                }.navigationTitle("New recording").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showStart = false } } }
            }.presentationDetents([.medium, .large])
        }
        .confirmationDialog("Save the readings already on your phone?", isPresented: $showRecovery, titleVisibility: .visible) {
            Button("Save available data") { logger.saveInterrupted() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("The adapter may still hold readings that have not arrived. This will end continuous recording and mark the saved file as interrupted.") }
    }
    @ViewBuilder private var recordingControls: some View {
        if logger.rolloverPending {
            Button("End recording") { logger.stop() }.buttonStyle(.borderedProminent).controlSize(.large)
        } else if logger.recording {
            Button(logger.stopping ? (logger.stopTimedOut ? "Retry save" : "End after this save") : "Stop & save") { logger.stop() }.buttonStyle(.borderedProminent).controlSize(.large)
            if logger.stopTimedOut || !logger.ready {
                if !logger.ready { Button("Reconnect adapter") { logger.scan() }.font(.subheadline) }
                Button("Save available data…") { showRecovery = true }.font(.subheadline)
            } else {
                Menu("Recovery options") { Button("Save available data…") { showRecovery = true } }.font(.caption)
            }
        } else if logger.ready && logger.profile == nil {
            if logger.checkingVIN { ProgressView("Verifying VIN…") }
            else if logger.otherCar != nil {
                if logger.canAddCar {
                    Button("Add this car") { logger.showAddCar() }.buttonStyle(.borderedProminent)
                }
                Button("Check VIN again") { logger.retryVIN() }.disabled(!logger.canIdentify)
            } else { Button("Retry VIN check") { logger.retryVIN() }.buttonStyle(.borderedProminent).disabled(!logger.canIdentify) }
        } else if logger.ready {
            Button { showStart = true } label: { Label("Start recording", systemImage: "record.circle").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large).disabled(!logger.canIdentify)
        } else {
            NavigationLink { AdapterView(logger: logger) } label: { Label("Connect adapter", systemImage: "antenna.radiowaves.left.and.right").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
        }
    }
    private func dashboardLink(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(.teal)
            VStack(alignment: .leading, spacing: 3) { Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary); Text(detail).font(.caption).foregroundStyle(.secondary) }
            Spacer(); Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }.multilineTextAlignment(.leading)
    }
    private func readingCard(_ title: String, id: UInt8, unit: String, icon: String, scale: Double = 1) -> some View {
        let reading = logger.readings[id]
        let age = reading.map { logger.age(of: $0) }
        let stale = age.map { $0 > max(2, (MeasurementDefinition.byID[id]?.period ?? 1) * 3) } ?? false
        return VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(reading.map { String(format: "%.0f", $0.value * scale) } ?? "—").font(.system(.largeTitle, design: .rounded).weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            Text(reading == nil ? "Not received" : (stale ? "Stale · \(Int(age ?? 0))s ago" : "Latest reading")).font(.caption2).foregroundStyle(stale ? Color.orange : Color.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).dashboardCard()
    }
}

extension View {
    func dashboardCard() -> some View { padding(16).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20, style: .continuous)) }
}

@MainActor
struct MeasurementsView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var query = ""
    @State private var receivedOnly = false
    private var definitions: [MeasurementDefinition] {
        MeasurementDefinition.all.filter { (!receivedOnly || logger.readings[$0.id] != nil) && (query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) || $0.key.localizedCaseInsensitiveContains(query)) }
    }
    var body: some View {
        List {
            Section {
                if logger.simulated { Label("Simulation values", systemImage: "testtube.2").foregroundStyle(.orange) }
                Toggle("Only received channels", isOn: $receivedOnly)
                Text("\(logger.readings.count) of 62 channels received. Values use each channel's definition units.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(definitions) { definition in
                DisclosureGroup {
                    Text(definition.note).font(.callout)
                    Text("Definition: \(definition.quality)").font(.caption).foregroundStyle(.secondary)
                    if let reading = logger.readings[definition.id] {
                        Text(String(format: "Age: %.2f seconds", logger.age(of: reading))).font(.caption)
                        if let interval = reading.interval { Text(String(format: "Last update interval: %.3f seconds", interval)).font(.caption) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(definition.label).font(.subheadline)
                        if let reading = logger.readings[definition.id] {
                            if definition.id == 43 && !logger.simulated && abs(reading.value - 6.666) < 0.0005 {
                                Text("Unavailable · fixed 6.666 reading").font(.subheadline).foregroundStyle(.orange)
                            } else {
                                Text(String(format: "%.3g %@", reading.value, definition.unit)).font(.headline).monospacedDigit()
                            }
                            if logger.age(of: reading) > max(2, definition.period * 3) { Text("Stale reading").font(.caption).foregroundStyle(.orange) }
                        } else { Text("Not received").font(.caption).foregroundStyle(.secondary) }
                        if ["unverified", "unmapped", "sensor-status-unverified"].contains(definition.quality) { Text("Interpretation unverified").font(.caption).foregroundStyle(.orange) }
                    }.foregroundStyle(.primary)
                }
            }
            if definitions.isEmpty { Text("No matching measurements").foregroundStyle(.secondary) }
        }.navigationTitle("All measurements").navigationBarTitleDisplayMode(.inline).searchable(text: $query, prompt: "Search measurements")
    }
}
