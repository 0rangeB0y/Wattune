import SwiftUI

@MainActor
struct RecordingLibraryView: View {
    @ObservedObject var logger: PhoneLogger
    @ObservedObject private var drive = DriveSync.shared
    @State private var groups = [RecordingGroup]()
    @State private var query = ""
    @State private var filter = "All"
    @State private var visibleCount = 30
    @State private var loading = true
    @State private var scanID = UUID()
    @State private var scanTask: Task<[RecordingGroup], Never>?
    private let filters = ["All", "Car drives", "Simulations", "Needs upload"]
    private var filtered: [RecordingGroup] {
        groups.filter { group in
            let category = filter == "All" || (filter == "Car drives" && group.source == .car) ||
                (filter == "Simulations" && group.source == .simulation) ||
                (filter == "Needs upload" && group.recordings.contains { drive.uploadLabel(for: $0.url.lastPathComponent) != "Uploaded and verified" })
            let matches = query.isEmpty || group.label.localizedCaseInsensitiveContains(query) ||
                dateLabel(group.date).localizedCaseInsensitiveContains(query) ||
                group.recordings.contains { $0.url.lastPathComponent.localizedCaseInsensitiveContains(query) || $0.label.localizedCaseInsensitiveContains(query) || dateLabel($0.date).localizedCaseInsensitiveContains(query) }
            return category && matches
        }
    }
    var body: some View {
        let matches = filtered
        List {
            Section {
                Picker("Show", selection: $filter) { ForEach(filters, id: \.self) { Text($0).tag($0) } }
                HStack {
                    Label("\(matches.count) recordings", systemImage: "tray.full")
                    Spacer()
                    if loading { ProgressView() }
                }.font(.caption).foregroundStyle(.secondary)
            }
            if !loading && groups.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "tray").font(.largeTitle).foregroundStyle(.teal)
                        Text("Your drives, organized").font(.headline)
                        Text("Finished recordings appear here by date. Automatic segments from the same drive stay together.").font(.callout).foregroundStyle(.secondary)
                    }.padding(.vertical, 16)
                }
            } else if !loading && matches.isEmpty {
                Section { Text("No recordings match this search or filter.").foregroundStyle(.secondary) }
            }
            Section {
                ForEach(Array(matches.prefix(visibleCount))) { group in
                    NavigationLink {
                        if group.recordings.count == 1, let file = group.recordings.first { RecordingDetailView(recording: file) }
                        else { RecordingGroupView(group: group) }
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: group.source == .simulation ? "testtube.2" : (group.source == .car ? "car" : "doc.questionmark"))
                                .font(.title3).foregroundStyle(group.source == .simulation ? Color.orange : Color.teal)
                                .frame(width: 28).padding(.top, 3)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(group.label).font(.headline).lineLimit(2)
                                Text(dateLabel(group.date)).font(.subheadline).foregroundStyle(.secondary)
                                Text("\(group.recordings.count) \(group.recordings.count == 1 ? "segment" : "segments") · \(fileSize(group.sizeBytes))").font(.caption).foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    if group.source != .car { Text(group.source.rawValue).foregroundStyle(.orange) }
                                    Text(uploadSummary(group)).foregroundStyle(.secondary)
                                }.font(.caption)
                                if group.recordings.contains(where: { ($0.continuity?.speedGaps ?? 0) > 0 || ($0.lostPackets ?? 0) > 0 || $0.continuity?.reduced == true }) {
                                    Label("Gaps or reduced sampling", systemImage: "waveform.path.ecg").font(.caption).foregroundStyle(.orange)
                                }
                                if group.recordings.contains(where: { $0.ending != .stopped }) {
                                    Label("Saved status needs review", systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }.padding(.vertical, 5)
                    }
                }
                if matches.count > visibleCount {
                    Button("Show next \(min(30, matches.count-visibleCount)) recordings") { visibleCount += 30 }.frame(maxWidth: .infinity)
                }
            } footer: {
                if !groups.isEmpty { Text("Newest first. Upload status confirms delivery to Drive, not analysis or measurement accuracy.") }
            }
        }.navigationTitle("Recordings")
            .searchable(text: $query, prompt: "Search names or dates")
            .onChange(of: query) { _ in visibleCount = 30 }
            .onChange(of: filter) { _ in visibleCount = 30 }
            .task(id: logger.files) { await reload() }
            .refreshable { logger.refreshFiles(); await reload() }
    }
    private func reload() async {
        scanTask?.cancel()
        let token = UUID(); scanID = token
        loading = true
        let directory = PhoneJournal.directory
        let worker = Task.detached(priority: .utility) { RecordingCatalog.groups(RecordingCatalog.scan(directory: directory)) }
        scanTask = worker
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, scanID == token else { return }
        groups = result; loading = false; scanTask = nil
    }
    private func uploadSummary(_ group: RecordingGroup) -> String {
        let verified = group.recordings.filter { drive.uploadLabel(for: $0.url.lastPathComponent) == "Uploaded and verified" }.count
        if verified == group.recordings.count { return "Uploaded and verified" }
        if group.recordings.count == 1 { return drive.uploadLabel(for: group.recordings[0].url.lastPathComponent) }
        return "\(verified) of \(group.recordings.count) uploaded"
    }
}

@MainActor
struct RecordingGroupView: View {
    let group: RecordingGroup
    @State private var visibleCount = 30
    var body: some View {
        List {
            Section {
                Text(group.label).font(.title2.weight(.semibold))
                Text("\(group.recordings.count) segments · \(fileSize(group.sizeBytes))").foregroundStyle(.secondary)
                Text("Continuous recording saves a drive in separate files. Open a segment to view its status or share it.").font(.callout).foregroundStyle(.secondary)
            }
            Section("Segments") {
                ForEach(Array(group.recordings.prefix(visibleCount))) { recording in
                    NavigationLink { RecordingDetailView(recording: recording) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(recording.segmentIndex.map { "Segment \($0)" } ?? recording.label).font(.headline)
                            Text(dateLabel(recording.date)).font(.subheadline).foregroundStyle(.secondary)
                            Text(fileSize(recording.sizeBytes)).font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 3)
                    }
                }
                if group.recordings.count > visibleCount { Button("Show more segments") { visibleCount += 30 } }
            }
        }.navigationTitle("Drive recording").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct RecordingDetailView: View {
    let recording: RecordingSummary
    @ObservedObject private var drive = DriveSync.shared
    var body: some View {
        List {
            Section {
                Text(recording.label).font(.title2.weight(.semibold))
                Text(dateLabel(recording.date)).foregroundStyle(.secondary)
            }
            Section("Saved file") {
                LabeledContent("Source", value: recording.source.rawValue)
                if recording.source == .car {
                    LabeledContent("Vehicle", value: recording.verifiedProfile.map { $0.name + " · VIN verified" } ?? "VIN unverified")
                }
                if let index = recording.segmentIndex { LabeledContent("Segment", value: String(index)) }
                LabeledContent("Size", value: fileSize(recording.sizeBytes))
                if let loss = recording.lostPackets { LabeledContent("Lost packets", value: String(loss)) }
                if let quality = recording.continuity {
                    LabeledContent("Speed gaps", value: quality.summary)
                    if let gaps = quality.rpm { LabeledContent("RPM gaps", value: gaps.summary) }
                    if let gaps = quality.boost { LabeledContent("Boost gaps", value: gaps.summary) }
                    if let gaps = quality.lambda { LabeledContent("Lambda gaps", value: gaps.summary) }
                    if let gaps = quality.rail { LabeledContent("Rail pressure gaps", value: gaps.summary) }
                    if quality.reduced { Text("Adapter reported reduced sampling.").foregroundStyle(.orange) }
                }
                LabeledContent("Ending", value: recording.ending == .stopped ? "Stop recorded" : recording.ending.rawValue)
                if recording.stopTrigger == "parked_link_lost" {
                    Text("Auto-saved after parking. Bluetooth disconnected before the final readings could be confirmed.").font(.caption).foregroundStyle(.orange)
                } else if recording.stopTrigger == "parked_ecu_silent" {
                    Text("Auto-saved after engine shutdown.").font(.caption).foregroundStyle(.secondary)
                }
                Text(recording.ending == .stopped ? "The file has a saved ending. Completeness and accuracy are checked by the laptop analysis." : "This file may be incomplete. Keep it available for review; do not assume every reading was saved.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Google Drive") {
                Label(drive.uploadLabel(for: recording.url.lastPathComponent), systemImage: "icloud")
                Text("Upload and analysis are separate. Check the Coverage tab for the latest analysis report.").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                ShareLink(item: recording.url) { Label("Share recording", systemImage: "square.and.arrow.up") }
                DisclosureGroup("File details") { Text(recording.url.lastPathComponent).font(.caption.monospaced()).textSelection(.enabled) }
            }
        }.navigationTitle("Recording").navigationBarTitleDisplayMode(.inline)
    }
}

private func dateLabel(_ date: Date) -> String {
    date == .distantPast ? "Date unavailable" : date.formatted(date: .abbreviated, time: .shortened)
}
private func fileSize(_ size: Int64) -> String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
