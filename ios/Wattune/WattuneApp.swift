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
                .onChange(of: scenePhase) { phase in if phase == .active { DriveSync.shared.refresh(); logger.refreshFiles() } }
        }
    }
}

@MainActor
struct LoggerView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var tab = 0
    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { DashboardView(logger: logger) }
                .tabItem { Label("Dashboard", systemImage: "speedometer") }.tag(0)
            NavigationStack { RecordingLibraryView(logger: logger) }
                .tabItem { Label("Recordings", systemImage: "tray.full") }.tag(1)
            NavigationStack {
                List {
                    if logger.otherCar != nil {
                        Section(logger.vehicleName) {
                            Text("Coverage tracking isn’t configured for this car yet.")
                            Text("Your Jetta GLI baseline is saved separately.").font(.caption).foregroundStyle(.secondary)
                        }
                    } else { CoveragePanel(logger: logger) }
                }.navigationTitle("Coverage")
                    .toolbar { Button { DriveSync.shared.checkCoverage() } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Check for coverage updates") }
            }.tabItem { Label("Coverage", systemImage: "chart.bar.xaxis") }.tag(2)
            NavigationStack { FaultsView(logger: logger) }
                .tabItem { Label("Faults", systemImage: "exclamationmark.triangle") }.tag(4)
            NavigationStack { SettingsView(logger: logger) }
                .tabItem { Label("Settings", systemImage: "gearshape") }.tag(3)
        }.tint(.teal)
        .sheet(item: $logger.carToAdd) { car in
            AddCarView(logger: logger, car: car)
                .presentationDetents([.medium, .large])
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if tab != 0 && (logger.recording || logger.rolloverPending) {
                HStack(spacing: 12) {
                    Image(systemName: logger.simulated ? "testtube.2" : "record.circle").foregroundStyle(.orange)
                    VStack(alignment: .leading) {
                        Text(logger.stopping ? "Finishing recording" : (logger.rolloverPending ? "Starting next segment" : (logger.simulated ? "Simulation recording" : "Recording in progress"))).font(.subheadline.weight(.semibold))
                        Text("Segment \(logger.segmentNumber)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button("Controls") { tab = 0 }.buttonStyle(.bordered)
                }.padding(.horizontal).padding(.vertical, 8).background(.regularMaterial)
            }
        }
    }
}

@MainActor
private struct AddCarView: View {
    @ObservedObject var logger: PhoneLogger
    let car: CarIdentity
    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label("New car detected", systemImage: "car.fill").font(.headline)
                    Text("Wattune doesn’t recognize this VIN. Save a profile to select this car automatically the next time you connect this A0.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    TextField("For example, 2021 Golf GTI", text: $name)
                        .textInputAutocapitalization(.words).autocorrectionDisabled()
                    if !name.isEmpty, let problem = logger.savedCars.nameError(name) {
                        Text(problem).font(.caption).foregroundStyle(.orange)
                    }
                } header: {
                    Text("Car name")
                } footer: {
                    Text("Saved on this iPhone. Recording and fault scans will stay off until this model has a compatible measurement plan.")
                }
                Button("Add car") { logger.addCar(car, name: name) }
                    .disabled(!logger.canAddCar || logger.otherCar != car || logger.savedCars.nameError(name) != nil)
            }
            .navigationTitle("Add this car?").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Not now") { logger.carToAdd = nil }
                }
            }
        }
    }
}

@MainActor
struct SettingsView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var removing: CarIdentity?
    var body: some View {
        Form {
            Section("Car") {
                LabeledContent("Profile", value: logger.vehicleName)
                Text(logger.vehicleDetail).font(.caption).foregroundStyle(.secondary)
                if logger.canAddCar {
                    Button("Add this car") { logger.showAddCar() }
                } else if let car = logger.otherCar, logger.savedCarName != nil {
                    Button("Forget this car", role: .destructive) { removing = car }
                        .confirmationDialog("Remove this profile from this iPhone?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { selected in
                                Button("Forget car", role: .destructive) { logger.forgetCar(selected) }
                                Button("Cancel", role: .cancel) { }
                            }
                }
                if !logger.savedCars.names.isEmpty {
                    DisclosureGroup("Saved profiles") {
                        Text(VehicleProfile.gli.name)
                        ForEach(logger.savedCars.names.values.sorted(), id: \.self) { name in Text(name) }
                    }
                }
                NavigationLink { AdapterView(logger: logger) } label: { Label("Adapter connection", systemImage: "antenna.radiowaves.left.and.right") }
            }
            Section("Recording") {
                Toggle("Continuous recording", isOn: $logger.automaticSegments).disabled(logger.recording || logger.rolloverPending)
                Text("Saves a segment and starts the next automatically. Change this setting before starting a recording.").font(.caption).foregroundStyle(.secondary)
                DisclosureGroup("When are segments saved?") {
                    Text("After the file is 10% full, three seconds at a confirmed stop allows a save. Near 64 MB, it saves automatically with space reserved for buffered data. Brief gaps between segments are retained.")
                    Text("Yellow on the adapter means the file is nearly full. No driving action is required.")
                }.font(.callout)
            }
            DriveSyncPanel()
            Section("Advanced") {
                NavigationLink { DiagnosticsView(logger: logger) } label: { Label("Recording diagnostics", systemImage: "waveform.path.ecg") }
                NavigationLink { SimulationView(logger: logger) } label: { Label("Bluetooth simulation test", systemImage: "testtube.2") }
            }
            Section {
                LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("Build", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—")
                Text("Vehicle measurements are read-only. Unverified channels keep their labels; successful logging does not validate a tune.").font(.caption).foregroundStyle(.secondary)
            }
        }.navigationTitle("Settings")
    }
}

@MainActor
struct AdapterView: View {
    @ObservedObject var logger: PhoneLogger
    var body: some View {
        List {
            Section("Connection") {
                Label(logger.connectionStatus, systemImage: "antenna.radiowaves.left.and.right")
                LabeledContent("Vehicle", value: logger.vehicleName)
                Text(logger.vehicleDetail).font(.caption).foregroundStyle(.secondary)
                if logger.canAddCar { Button("Add this car") { logger.showAddCar() } }
                Button("Check VIN again") { logger.retryVIN() }.disabled(!logger.canIdentify)
                Text(logger.identityStatus).font(.callout).foregroundStyle(.secondary)
                Button(logger.recording || logger.rolloverPending ? "Reconnect adapter" : "Find adapter") { logger.scan() }
                    .disabled((logger.recording || logger.rolloverPending) && logger.ready)
            }
            Section("Available adapters") {
                if logger.devices.isEmpty { Text("Power the A0, then tap Find adapter.").foregroundStyle(.secondary) }
                ForEach(logger.devices, id: \.identifier) { device in
                    Button { logger.connect(device) } label: { Label(device.name ?? "Wattune adapter", systemImage: "cable.connector") }
                        .disabled((logger.recording || logger.rolloverPending) && logger.ready)
                }
            }
            Section { Text(logger.message).font(.callout) }
            Section("Indicator light") {
                Label("Slow blue · waiting for a secure connection", systemImage: "circle.fill").foregroundStyle(.blue)
                Label("Green · secure Bluetooth connection", systemImage: "circle.fill").foregroundStyle(.green)
                Label("Yellow · recording file nearly full", systemImage: "circle.fill").foregroundStyle(.orange)
                Text("Yellow requires the updated adapter firmware. A connected light does not confirm ECU identity or active recording.").font(.caption).foregroundStyle(.secondary)
            }
        }.navigationTitle("Adapter").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct DiagnosticsView: View {
    @ObservedObject var logger: PhoneLogger
    var body: some View {
        Form {
            Section("Recording") {
                Text(logger.message).font(.callout)
                LabeledContent("Readings recorded", value: logger.samples.formatted())
                LabeledContent("Lost packets", value: String(logger.missing))
                LabeledContent("Speed gaps", value: logger.continuity.summary)
                if let gaps = logger.continuity.rpm { LabeledContent("RPM gaps", value: gaps.summary) }
                if let gaps = logger.continuity.boost { LabeledContent("Boost gaps", value: gaps.summary) }
                if let gaps = logger.continuity.lambda { LabeledContent("Lambda gaps", value: gaps.summary) }
                if let gaps = logger.continuity.rail { LabeledContent("Rail pressure gaps", value: gaps.summary) }
                if logger.continuity.reduced { Label("Adapter reported reduced sampling", systemImage: "clock").foregroundStyle(.orange) }
                Text("Packet counts only cover readings the adapter produced. Speed gaps use its measurement clock, even when every packet arrived.").font(.caption).foregroundStyle(.secondary)
                LabeledContent("File size", value: String(format: "%.1f / 64 MB", logger.storageMB))
            }
            Section("Delivery") {
                LabeledContent("Received per second", value: String(format: "%.1f", logger.receivedRate))
                LabeledContent("Acquired per second", value: String(format: "%.1f", logger.acquiredRate))
                LabeledContent("Adapter buffer", value: "\(logger.buffered) / 2048")
                LabeledContent("Read failures", value: "\(logger.readErrors)\(logger.readErrors == 255 ? "+" : "")")
                LabeledContent("Longest delivery gap", value: String(format: "%.2f s", logger.maxReceiptGap))
                LabeledContent("Latest save time", value: String(format: "%.1f ms", logger.saveLatencyMs))
                if logger.throttled { Label("Collection slowed while the phone catches up.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                Text("Rates combine all channels. Each channel has its own update rate. Values describe the current or most recently saved segment.").font(.caption).foregroundStyle(.secondary)
            }
        }.navigationTitle("Diagnostics").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct SimulationView: View {
    @ObservedObject var logger: PhoneLogger
    @State private var rate: UInt32 = 200
    var body: some View {
        Form {
            Section {
                Label("Simulated data only", systemImage: "testtube.2").foregroundStyle(.orange)
                Text("Checks Bluetooth and phone logging with generated values. These recordings are excluded from car coverage.")
                Text("Use this with the adapter unplugged from the car.").font(.callout.weight(.medium))
            }
            Section("Test") {
                Picker("Readings per second", selection: $rate) {
                    Text("200").tag(UInt32(200)); Text("400").tag(UInt32(400))
                }.pickerStyle(.segmented)
                Button("Start simulation") { logger.start(label: "SIMULATION throughput", stressRate: rate) }
                    .disabled(!logger.canIdentify)
                Text("The recording controls on Dashboard also stop simulations. You can lock the screen to test background collection.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Status") { Text(logger.message).font(.callout) }
        }.navigationTitle("Bluetooth test").navigationBarTitleDisplayMode(.inline)
    }
}
