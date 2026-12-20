import SwiftUI

struct FaultsView: View {
    @ObservedObject var logger: PhoneLogger
    var body: some View {
        List {
            Section {
                Label("Read-only vehicle scan", systemImage: "checkmark.shield")
                Text("Checks supported engine, safety, body and assistance modules automatically. Park with ignition on and engine off. No codes are cleared.").font(.subheadline).foregroundStyle(.secondary)
                Text(logger.vehicleDetail).font(.caption).foregroundStyle(.secondary)
                if logger.ready && logger.profile == nil {
                    if logger.canAddCar { Button("Add this car") { logger.showAddCar() } }
                    Button("Check VIN again") { logger.retryVIN() }.disabled(!logger.canIdentify)
                }
                Button(logger.faultScanning ? "Scanning…" : "Scan vehicle") { logger.startFaultScan() }
                    .disabled(!logger.canIdentify || !logger.faultSupported || logger.profile == nil)
                if logger.faultScanning { ProgressView(value: logger.faultProgress) }
                if logger.otherCar == nil { Text(logger.faultMessage).font(.footnote).foregroundStyle(.secondary) }
                if logger.ready && !logger.faultSupported { Text("This adapter needs the fault-scanning firmware update.").foregroundStyle(.orange) }
            }
            if logger.otherCar == nil, let report = logger.faultReport {
                Section("Latest saved scan") {
                    Text("\(report.readModules) of \(report.modules.count) candidate modules read")
                    Text("\(report.activeCount) records with test-failed status · \(report.codes.count) fault-related records")
                    if let date = logger.faultReportDate { Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption) }
                    Text("Saved results are a snapshot, not a live vehicle-health assessment.").font(.caption).foregroundStyle(.secondary)
                    if !report.finished || report.truncated { Text("Incomplete report. Do not treat missing results as no faults.").foregroundStyle(.orange) }
                    ShareLink(item: FaultReport.savedURL) { Label("Share scan report", systemImage: "square.and.arrow.up") }
                }
                Section("Engine emissions") {
                    Text(report.mil == 1 ? "Check-engine light requested" : report.mil == 0 ? "Check-engine light not requested" : "Light status unavailable")
                    ForEach(0..<3, id: \.self) { index in
                        let names = ["Stored", "Pending", "Permanent"]
                        let count = report.codes.filter { $0.kind == index + 1 }.count
                        LabeledContent(names[index], value: report.obd[index] == 1 ? "\(count) codes" : "Not read")
                    }
                    ForEach(Array(report.codes.filter { $0.kind != 0 }.enumerated()), id: \.offset) { _, code in
                        LabeledContent(code.identifier, value: code.stateLabel)
                    }
                }
                ForEach(Array(report.modules.enumerated()), id: \.offset) { index, module in
                    let codes = report.codes.filter { $0.module == index && $0.kind == 0 }
                    if !codes.isEmpty {
                    Section(module.name.replacingOccurrences(of: "_", with: " ")) {
                        ForEach(Array(codes.enumerated()), id: \.offset) { _, code in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(code.identifier).font(.headline).foregroundStyle(code.active ? .orange : .primary)
                                Text(code.stateLabel).font(.subheadline)
                                Text(code.reference ?? "Manufacturer-specific definition not yet verified.").font(.caption).foregroundStyle(.secondary)
                                if let url = code.referenceURL { Link("Definition reference", destination: url).font(.caption) }
                            }.padding(.vertical, 3)
                        }
                    }
                    }
                }
                Section {
                    DisclosureGroup("Scan coverage · \(report.readModules)/27 read") {
                        ForEach(Array(report.modules.enumerated()), id: \.offset) { _, module in
                            VStack(alignment: .leading) {
                                Text(module.name.replacingOccurrences(of: "_", with: " "))
                                Text(module.state == 1 ? "Fault list read" : module.state == 2 ? "No response — absent or inaccessible" : "Not successfully read")
                                    .font(.caption).foregroundStyle(module.state == 1 ? Color.secondary : Color.orange)
                            }
                        }
                    }
                }
            }
            Section {
                Text("This profile checks 27 candidate addresses. It cannot guarantee every installed module or explain every warning light. Unavailable modules and unsupported status flags are not a clean bill of health.").font(.footnote).foregroundStyle(.secondary)
                Text("Reference matches come from published scans of related modules. They do not establish the failed part or replace a matching factory definition.").font(.footnote).foregroundStyle(.secondary)
            }
        }.navigationTitle("Faults")
    }
}
