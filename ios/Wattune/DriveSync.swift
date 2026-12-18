import Foundation
import UIKit
import Combine
import CryptoKit
import GoogleSignIn
import SwiftUI

struct DriveUpload: Codable, Identifiable {
    var id = UUID().uuidString
    var filename: String
    var owner: String
    var sha256: String
    var md5: String
    var size: Int64
    var remoteID: String?
    var folderID: String?
    var sessionURL: String?
    var attempts = 0
    var nextAttempt = Date.distantPast
    var uploaded = false
    var error: String?
}
struct DriveLedger: Codable {
    var enabled = false
    var jobs = [DriveUpload]()
}

@MainActor
final class DriveSync: NSObject, ObservableObject, URLSessionDataDelegate {
    static let shared = DriveSync()
    static let sessionID = "com.wattune.drive.uploads.v2"
    static let legacySessionID = "com.wattune.drive.uploads.v1"
    static let scope = "https://www.googleapis.com/auth/drive.file"
    @Published var status = "Google Drive is not connected."
    @Published var account = ""
    @Published var pending = 0
    @Published var completed = 0
    @Published var automatic = false
    @Published private(set) var cellular = UserDefaults.standard.object(forKey: "Wattune.cellularUploads") as? Bool ?? true
    @Published var coverage: CoverageReport?
    @Published var coverageStatus = "Waiting for laptop analysis."
    private var lastCoverageFetch = Date.distantPast
    var backgroundCompletions = [String: () -> Void]()
    private var ledger = DriveLedger()
    private var healthy = true
    private var busy = false
    private var restored = false
    private var owner: String?
    private var operationOwner: String?
    private var responses = [Int: Data]()
    private var active = Set<String>()
    private var policyCancellations = Set<Int>()
    private var sessionsRestored = 0
    private var timer: Timer?
    private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Wattune Drive", isDirectory: true)
    private var ledgerURL: URL { directory.appendingPathComponent("queue.json") }
    func uploadLabel(for filename: String) -> String {
        guard let owner = owner,
              let job = ledger.jobs.first(where: { $0.filename == filename && $0.owner == owner }) else {
            return "On this iPhone"
        }
        if job.uploaded { return "Uploaded and verified" }
        if !ledger.enabled { return "Uploads paused" }
        if job.error != nil { return "Upload needs attention" }
        return "Waiting to upload"
    }
    var configured: Bool {
        let id = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String ?? ""
        return id.hasSuffix(".apps.googleusercontent.com") && !id.contains("$(")
    }
    private lazy var transfer: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.waitsForConnectivity = true
        // Individual requests enforce the saved switch. A session-wide false
        // would prevent enabling cellular even on a cellular-enabled request.
        c.allowsCellularAccess = true
        c.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()
    private lazy var legacyTransfer: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.legacySessionID)
        c.allowsCellularAccess = false
        return URLSession(configuration: c, delegate: self, delegateQueue: .main)
    }()
    override private init() {
        super.init()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            if FileManager.default.fileExists(atPath: ledgerURL.path) { ledger = try JSONDecoder().decode(DriveLedger.self, from: Data(contentsOf: ledgerURL)) }
        } catch { healthy = false; status = "Upload queue needs recovery. Local recordings are unchanged." }
        automatic = ledger.enabled
        restoreTasks(legacyTransfer, legacy: true)
        restoreTasks(transfer, legacy: false)
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }
        if configured {
            GIDSignIn.sharedInstance.restorePreviousSignIn { user, _ in
                Task { @MainActor in self.use(user); self.refresh() }
            }
        }
    }
    private func restoreTasks(_ session: URLSession, legacy: Bool) {
        session.getAllTasks { tasks in
            DispatchQueue.main.async {
                for task in tasks {
                    guard let id = task.taskDescription, self.ledger.jobs.contains(where: { $0.id == id }), self.ledger.enabled else { task.cancel(); continue }
                    self.active.insert("\(session.configuration.identifier ?? ""):\(task.taskIdentifier)")
                    if legacy || task.originalRequest?.allowsCellularAccess != self.cellular {
                        // Old Wi-Fi-only tasks must be recreated; changing a
                        // URLSession configuration cannot alter an existing task.
                        if !legacy { self.policyCancellations.insert(task.taskIdentifier) }
                        task.cancel()
                    } else if task.state == .suspended { task.resume() }
                }
                self.sessionsRestored += 1
                self.restored = self.sessionsRestored == 2
                self.refresh()
            }
        }
    }
    private func use(_ user: GIDGoogleUser?) {
        if owner != user?.userID { coverage = nil; lastCoverageFetch = .distantPast }
        owner = user?.userID; account = user?.profile?.email ?? ""
        pending = ledger.jobs.filter { $0.owner == owner && !$0.uploaded }.count
        completed = ledger.jobs.filter { $0.owner == owner && $0.uploaded }.count
        if user != nil { status = cellular ? "Connected to Google Drive. Uploads use Wi-Fi or cellular." : "Connected to Google Drive. Uploads use Wi-Fi only." }
    }
    private func save() throws {
        guard healthy else { throw WireError.invalid("Upload queue needs recovery.") }
        try JSONEncoder().encode(ledger).write(to: ledgerURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        automatic = ledger.enabled
        pending = ledger.jobs.filter { $0.owner == owner && !$0.uploaded }.count
        completed = ledger.jobs.filter { $0.owner == owner && $0.uploaded }.count
    }
    func connect() {
        guard configured else { status = "Google app setup is required on the Mac. See GOOGLE_DRIVE_SETUP.txt."; return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first(where: { $0.activationState == .foregroundActive }),
              var presenter = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        while let child = presenter.presentedViewController { presenter = child }
        GIDSignIn.sharedInstance.signIn(withPresenting: presenter, hint: nil, additionalScopes: [Self.scope]) { result, error in
            Task { @MainActor in
                if let error = error { self.status = error.localizedDescription; return }
                guard let user = result?.user, user.grantedScopes?.contains(Self.scope) == true else { self.status = "Allow Wattune's file permission to enable uploads."; return }
                self.use(user); self.setAutomatic(true)
            }
        }
    }
    func setAutomatic(_ value: Bool) {
        guard !value || owner != nil else { connect(); return }
        ledger.enabled = value
        do { try save() } catch { status = error.localizedDescription; return }
        if !value { transfer.getAllTasks { $0.forEach { $0.cancel() } }; status = "Automatic uploads paused. Local files are retained." }
        else { refresh() }
    }
    func disconnect() {
        setAutomatic(false); GIDSignIn.sharedInstance.signOut(); use(nil)
        status = "Signed out. Existing Drive files and local recordings are retained."
    }
    func setCellular(_ value: Bool) {
        guard cellular != value else { return }
        cellular = value
        UserDefaults.standard.set(value, forKey: "Wattune.cellularUploads")
        lastCoverageFetch = .distantPast
        // Keep remote IDs/resumable sessions. Requeue existing transfers with
        // the new request policy rather than restarting uploads from scratch.
        transfer.getAllTasks { tasks in
            DispatchQueue.main.async {
                for task in tasks where task.originalRequest?.allowsCellularAccess != self.cellular {
                    self.policyCancellations.insert(task.taskIdentifier); task.cancel()
                }
                self.retry()
            }
        }
        status = value ? "Cellular uploads enabled." : "Uploads will use Wi-Fi only."
    }
    func retry() {
        for i in ledger.jobs.indices where ledger.jobs[i].owner == owner && !ledger.jobs[i].uploaded { ledger.jobs[i].nextAttempt = .distantPast }
        do { try save(); refresh() } catch { status = error.localizedDescription }
    }
    func checkCoverage() {
        lastCoverageFetch = .distantPast
        refresh()
    }
    func refresh() {
        guard healthy, restored, ledger.enabled, owner != nil, !busy, active.isEmpty else { return }
        busy = true
        Task {
            defer { busy = false }
            do { try await pump() } catch { status = error.localizedDescription }
        }
    }
    private func token() async throws -> (String, String) {
        guard let current = GIDSignIn.sharedInstance.currentUser else { throw WireError.invalid("Reconnect Google Drive to resume uploads.") }
        let user: GIDGoogleUser = try await withCheckedThrowingContinuation { continuation in
            current.refreshTokensIfNeeded { user, error in
                if let user = user { continuation.resume(returning: user) }
                else { continuation.resume(throwing: error ?? WireError.invalid("Google sign-in expired. Reconnect to continue.")) }
            }
        }
        guard let id = user.userID, user.grantedScopes?.contains(Self.scope) == true else { throw WireError.invalid("Reconnect and allow Wattune's Drive file permission.") }
        return (user.accessToken.tokenString, id)
    }
    private func request(_ url: URL, _ method: String, token: String, body: Data? = nil, headers: [String:String] = [:]) async throws -> (Data, HTTPURLResponse) {
        guard ledger.enabled, owner == operationOwner else { throw WireError.invalid("Uploads paused or account changed.") }
        guard url.scheme == "https", url.host == "www.googleapis.com" else { throw WireError.invalid("Unexpected upload server.") }
        var r = URLRequest(url: url); r.httpMethod = method; r.httpBody = body
        r.allowsCellularAccess = cellular
        r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if body != nil { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        for (key,value) in headers { r.setValue(value, forHTTPHeaderField: key) }
        let (data,response) = try await URLSession.shared.data(for: r)
        guard let http = response as? HTTPURLResponse else { throw WireError.invalid("Missing Drive response.") }
        return (data,http)
    }
    private func json(_ data: Data) throws -> [String:Any] { try JSONSerialization.jsonObject(with: data) as? [String:Any] ?? [:] }
    private func requireOK(_ response: HTTPURLResponse) throws {
        guard (200..<300).contains(response.statusCode) else {
            throw WireError.invalid(response.statusCode == 401 || response.statusCode == 403 ? "Google Drive needs attention. Reconnect or check your storage/permissions." : "Drive returned HTTP \(response.statusCode). Upload remains queued.")
        }
    }
    private func folder(_ token: String) async throws -> String {
        var url = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        url.queryItems = [URLQueryItem(name:"q",value:"trashed=false and mimeType='application/vnd.google-apps.folder' and appProperties has { key='wattuneFolder' and value='1' }"),URLQueryItem(name:"fields",value:"files(id)"),URLQueryItem(name:"spaces",value:"drive")]
        let (data,response) = try await request(url.url!, "GET", token: token); try requireOK(response)
        if let id = (try json(data)["files"] as? [[String:Any]])?.first?["id"] as? String { return id }
        let body = try JSONSerialization.data(withJSONObject: ["name":"Wattune Logs","mimeType":"application/vnd.google-apps.folder","appProperties":["wattuneFolder":"1"]])
        let (created,http) = try await request(URL(string:"https://www.googleapis.com/drive/v3/files?fields=id")!, "POST", token: token, body: body); try requireOK(http)
        guard let id = try json(created)["id"] as? String else { throw WireError.invalid("Missing Drive folder identifier.") }; return id
    }
    nonisolated static func fingerprints(_ url: URL) throws -> (String,String,Int64) {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var sha = SHA256(); var md5 = Insecure.MD5(); var size: Int64 = 0
        while let data = try h.read(upToCount: 1048576), !data.isEmpty { sha.update(data:data); md5.update(data:data); size += Int64(data.count) }
        guard size > 0, size <= 64*1024*1024 else { throw WireError.invalid("Recording size is outside the supported range.") }
        return (Data(sha.finalize()).hex,Data(md5.finalize()).hex,size)
    }
    private func verified(_ data: Data, _ job: DriveUpload) throws -> Bool {
        let meta = try json(data)
        return DriveUploadRules.verified(meta,id:job.remoteID,md5:job.md5,size:job.size,folder:job.folderID,sha256:job.sha256)
    }
    private func pump() async throws {
        let (access, accountID) = try await token()
        operationOwner = accountID
        guard ledger.enabled, owner == accountID else { return }
        if Date().timeIntervalSince(lastCoverageFetch) >= 60 {
            lastCoverageFetch = Date()
            do { try await refreshCoverage(access, accountID: accountID) }
            catch { coverageStatus = "Coverage update pending. Last report retained." }
        }
        for file in PhoneJournal.files() where file.lastPathComponent != "Active.wattune" {
            if ledger.jobs.contains(where: { $0.filename == file.lastPathComponent && $0.owner == accountID }) { continue }
            let (sha,md5,size) = try await Task.detached { try Self.fingerprints(file) }.value
            guard ledger.enabled, owner == accountID else { return }
            ledger.jobs.append(DriveUpload(filename:file.lastPathComponent,owner:accountID,sha256:sha,md5:md5,size:size)); try save()
        }
        guard let index = ledger.jobs.firstIndex(where: { $0.owner == accountID && !$0.uploaded && $0.nextAttempt <= Date() }) else { status = pending == 0 ? "All saved recordings uploaded and verified." : "Uploads queued; waiting to retry."; return }
        let jobID = ledger.jobs[index].id
        do {
            var job = ledger.jobs[index]
            let source = PhoneJournal.directory.appendingPathComponent(job.filename)
            let (sha,_,_) = try await Task.detached { try Self.fingerprints(source) }.value
            guard sha == job.sha256 else { throw WireError.invalid("Local recording changed after it was queued. Upload paused for this file.") }
            if job.folderID == nil { job.folderID = try await folder(access) }
            if job.remoteID == nil {
                let (data,http) = try await request(URL(string:"https://www.googleapis.com/drive/v3/files/generateIds?count=1&space=drive&type=files")!,"GET",token:access); try requireOK(http)
                guard let id = (try json(data)["ids"] as? [String])?.first else { throw WireError.invalid("Missing Drive file identifier.") }; job.remoteID = id
            }
            ledger.jobs[index] = job; try save() // fixed ID survives an ambiguous network result
            let metadataURL = URL(string:"https://www.googleapis.com/drive/v3/files/\(job.remoteID!)?fields=id,size,md5Checksum,parents,appProperties,trashed")!
            let (existing,check) = try await request(metadataURL,"GET",token:access)
            if check.statusCode == 200 {
                guard try verified(existing,job) else { throw WireError.invalid("Remote checksum or folder mismatch. Local file retained.") }
                ledger.jobs[index].uploaded = true; ledger.jobs[index].error = nil; try save(); status = "Upload verified: \(job.filename)"; return
            }
            guard check.statusCode == 404 else { try requireOK(check); return }
            var offset: Int64 = 0
            if let session = job.sessionURL, let url = URL(string:session) {
                let (data,http) = try await request(url,"PUT",token:access,body:Data(),headers:["Content-Range":"bytes */\(job.size)","Content-Type":"application/octet-stream"])
                if http.statusCode == 200 || http.statusCode == 201 {
                    if try verified(data,job) { ledger.jobs[index].uploaded = true; ledger.jobs[index].error = nil; try save(); return }
                    throw WireError.invalid("Upload needs metadata verification; it remains queued.")
                } else if http.statusCode == 308 { offset = try DriveUploadRules.resumeOffset(http.value(forHTTPHeaderField:"Range"),size:job.size) }
                else if http.statusCode == 404 || http.statusCode == 410 { job.sessionURL = nil }
                else { try requireOK(http) }
            }
            if job.sessionURL == nil {
                let body = try JSONSerialization.data(withJSONObject:["id":job.remoteID!,"name":job.filename,"parents":[job.folderID!],"appProperties":["wattuneSHA256":job.sha256]])
                let (unused,http) = try await request(URL(string:"https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,size,md5Checksum,parents,appProperties,trashed")!,"POST",token:access,body:body,headers:["X-Upload-Content-Type":"application/octet-stream","X-Upload-Content-Length":String(job.size)])
                _ = unused; try requireOK(http)
                guard let location = http.value(forHTTPHeaderField:"Location"), let url = URL(string:location), url.scheme == "https", url.host == "www.googleapis.com" else { throw WireError.invalid("Invalid Drive upload session.") }
                job.sessionURL = location
            }
            guard offset < job.size, ledger.enabled, owner == accountID else { return }
            let bodyFile = directory.appendingPathComponent(job.id + ".upload")
            let startOffset = offset
            try await Task.detached { try DriveUploadRules.copySuffix(source, to:bodyFile, offset:startOffset) }.value
            guard ledger.enabled, owner == accountID else { return }
            ledger.jobs[index] = job; try save()
            var upload = URLRequest(url:URL(string:job.sessionURL!)!); upload.httpMethod = "PUT"
            upload.allowsCellularAccess = cellular
            upload.setValue("Bearer " + access,forHTTPHeaderField:"Authorization")
            upload.setValue("application/octet-stream",forHTTPHeaderField:"Content-Type")
            upload.setValue("bytes \(offset)-\(job.size-1)/\(job.size)",forHTTPHeaderField:"Content-Range")
            let task = transfer.uploadTask(with:upload,fromFile:bodyFile); task.taskDescription = jobID
            active.insert("\(Self.sessionID):\(task.taskIdentifier)"); status = "Uploading \(job.filename)…"; task.resume()
        } catch {
            fail(jobID,error.localizedDescription); throw error
        }
    }
    private func fail(_ id: String,_ message: String) {
        guard let i = ledger.jobs.firstIndex(where: { $0.id == id }) else { return }
        ledger.jobs[i].attempts += 1; ledger.jobs[i].error = message
        ledger.jobs[i].nextAttempt = Date().addingTimeInterval(DriveUploadRules.delay(ledger.jobs[i].attempts))
        do { try save() } catch { status = "Could not save upload queue. Local recordings retained." }
    }
    private func refreshCoverage(_ access: String, accountID: String) async throws {
        let folderID = try await folder(access)
        var query = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        query.queryItems = [URLQueryItem(name: "q", value: "trashed=false and '\(folderID)' in parents and appProperties has { key='wattuneCoverage' and value='1' }"), URLQueryItem(name: "fields", value: "files(id)"), URLQueryItem(name: "spaces", value: "drive")]
        let (listing, http) = try await request(query.url!, "GET", token: access); try requireOK(http)
        var fileID = (try json(listing)["files"] as? [[String:Any]])?.first?["id"] as? String
        if fileID == nil {
            let metadata = try JSONSerialization.data(withJSONObject: ["name":"Wattune-coverage-v1.json", "mimeType":"application/json", "parents":[folderID], "appProperties":["wattuneCoverage":"1"]])
            let (created, response) = try await request(URL(string:"https://www.googleapis.com/drive/v3/files?fields=id")!, "POST", token:access, body:metadata); try requireOK(response)
            fileID = try json(created)["id"] as? String
        }
        guard let id = fileID else { throw WireError.invalid("Missing coverage file identifier.") }
        let (data, response) = try await request(URL(string:"https://www.googleapis.com/drive/v3/files/\(id)?alt=media")!, "GET", token:access); try requireOK(response)
        if data.isEmpty { coverageStatus = "Coverage file created. Waiting for the Windows laptop."; return }
        let report = try CoverageReport.validated(data)
        guard owner == accountID else { throw WireError.invalid("Drive account changed during analysis.") }
        coverage = report; coverageStatus = "Latest laptop analysis received. Review when parked."
    }
    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        DispatchQueue.main.async {
            guard session.configuration.identifier == Self.sessionID else { return }
            if (self.responses[dataTask.taskIdentifier]?.count ?? 0) + data.count <= 65536 { self.responses[dataTask.taskIdentifier,default:Data()].append(data) }
        }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        DispatchQueue.main.async {
            guard let id = task.taskDescription else { return }
            self.active.remove("\(session.configuration.identifier ?? ""):\(task.taskIdentifier)")
            let legacy = session.configuration.identifier == Self.legacySessionID
            let policyChanged = legacy || self.policyCancellations.remove(task.taskIdentifier) != nil
            let data = legacy ? Data() : (self.responses.removeValue(forKey:task.taskIdentifier) ?? Data())
            defer { try? FileManager.default.removeItem(at:self.directory.appendingPathComponent(id + ".upload")); self.refresh() }
            guard let i = self.ledger.jobs.firstIndex(where: { $0.id == id }) else { return }
            if policyChanged {
                self.ledger.jobs[i].nextAttempt = .distantPast
                self.ledger.jobs[i].error = nil
                try? self.save()
                return // Next attempt verifies remote completion before resuming.
            }
            do {
                if let error = error { throw error }
                guard let response = task.response as? HTTPURLResponse else { throw WireError.invalid("No Drive response.") }
                if (200..<300).contains(response.statusCode), try self.verified(data,self.ledger.jobs[i]) {
                    self.ledger.jobs[i].uploaded = true; self.ledger.jobs[i].error = nil; try self.save(); self.status = "Upload complete and checksum verified."
                } else { self.fail(id,"Drive HTTP \(response.statusCode); verification or retry pending."); self.status = "Upload queued for verification or retry." }
            } catch { self.fail(id,error.localizedDescription); self.status = "Upload interrupted. Retrying automatically when possible." }
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        DispatchQueue.main.async { let done = self.backgroundCompletions.removeValue(forKey: identifier); done?() }
    }
}


private struct CoverageDetails: View {
    let group: CoverageGroup
    var body: some View {
        List {
            Section {
                ForEach(group.rows) { row in
                    DisclosureGroup {
                        Text(row.detail).font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(row.label).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                            if let target = row.goal {
                                ProgressView(value: min(row.value,target), total: target).tint(.teal)
                                    .accessibilityLabel(row.label)
                                    .accessibilityValue("\(row.display(row.value)) of \(row.display(target))")
                                HStack {
                                    Text("\(row.display(row.value)) / \(row.display(target))")
                                    Spacer()
                                    if row.met {
                                        Label("Collected",systemImage:"checkmark").foregroundStyle(.teal)
                                    } else {
                                        Text("\(row.display(target-row.value)) left")
                                    }
                                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            } else {
                                Text("\(row.display(row.value)) observed").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical,5)
                    }
                }
            } footer: {
                Text("Estimates for this baseline. Observations without goals are for review. No driving maneuver is required.")
            }
        }.navigationTitle(group.label).navigationBarTitleDisplayMode(.inline)
    }
}

private struct EngineCoverageGrid: View {
    let plan: CoveragePlan
    @State private var selected: Int?
    private func band(_ edges: [Int], _ index: Int) -> String {
        if index == 0 { return "<\(edges[0])" }
        if index == edges.count { return "\(edges[index-1])+" }
        return "\(edges[index-1])–\(edges[index]-1)"
    }
    private func seconds(_ ms: Int) -> String {
        if ms == 0 { return "–" }
        if ms < 100 { return "<0.1" }
        return String(format: ms >= 100000 ? "%.0f" : "%.1f",Double(ms)/1000)
    }
    private func cell(_ index: Int) -> some View {
        let value = plan.matrix_ms[index]
        let scale = log(1 + Double(value)/1000) / log(1 + Double(max(1,plan.matrix_ms.max() ?? 1))/1000)
        return Button { selected = index } label: {
            Text(seconds(value)).font(.caption.monospacedDigit()).lineLimit(1)
                .frame(minWidth: 55, maxWidth: .infinity, minHeight: 46)
                .foregroundStyle(.primary)
                .background(Color.teal.opacity(value == 0 ? 0.03 : 0.12 + scale * 0.44), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(selected == index ? 0.8 : 0),lineWidth: 1.5))
        }.buttonStyle(.plain)
            .accessibilityLabel("\(band(plan.rpm_edges,index/5)) RPM, \(band(plan.map_edges,index%5)) kilopascals")
            .accessibilityValue(value == 0 ? "No data" : "\(seconds(value)) seconds")
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading,spacing: 16) {
                Text("Warm running time in seconds").font(.headline)
                Text("Rows show RPM. Columns show absolute intake manifold pressure in kPa, a proxy for load.").font(.subheadline).foregroundStyle(.secondary)
                ScrollView(.horizontal,showsIndicators:true) {
                    Grid(horizontalSpacing:4,verticalSpacing:4) {
                        GridRow {
                            Text("RPM").gridColumnAlignment(.trailing)
                            ForEach(0..<5,id:\.self) { j in Text(band(plan.map_edges,j)).fixedSize() }
                        }
                        ForEach(Array((0..<6).reversed()),id:\.self) { i in
                            GridRow {
                                Text(band(plan.rpm_edges,i)).fixedSize()
                                ForEach(0..<5,id:\.self) { j in cell(i*5+j) }
                            }
                        }
                    }.font(.caption.monospacedDigit()).padding(.vertical,6)
                }
                if let i = selected {
                    Text("\(band(plan.rpm_edges,i/5)) rpm · \(band(plan.map_edges,i%5)) kPa")
                        .font(.subheadline.weight(.medium))
                    Text(String(format: "%.3f seconds recorded",Double(plan.matrix_ms[i])/1000)).monospacedDigit()
                }
                Text("Darker cells have more data. A dash means no observations. Empty cells are not driving targets.").font(.callout)
                Text("Only matched speed, RPM, pressure, fueling and ignition observations count. Each interval uses its midpoint. No interpolation across gaps.").font(.caption).foregroundStyle(.secondary)
            }.padding()
        }.navigationTitle("RPM and load").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct CoveragePanel: View {
    @ObservedObject private var drive = DriveSync.shared
    @ObservedObject var logger: PhoneLogger
    private func analysisDate(_ value: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value)?.formatted(date: .abbreviated,time: .shortened) ?? "Time unavailable"
    }
    private func nextStep(_ report: CoverageReport) -> String {
        let pending = report.groups.flatMap(\.goals).filter { !$0.met }
        if pending.contains(where: { $0.id == "cold_starts" }) {
            return "On your next cold start, begin recording while parked with ignition on and engine off. Wait for zero RPM before starting normally."
        }
        if let row = pending.first(where: { $0.id == "warm_cruise" }), let target = row.goal {
            return "Steady warm travel has \(row.display(target-row.value)) left. Normal trips count."
        }
        return pending.isEmpty ? "Review the observations and fault scan before making any decisions." : "Continue normal drives. Open each section for the remaining estimates."
    }
    @ViewBuilder private var scanStatus: some View {
        if let scan = logger.faultReport {
            VStack(alignment:.leading,spacing:5) {
                Text("Latest parked scan").font(.subheadline.weight(.medium))
                if let date = logger.faultReportDate { Text(date.formatted(date:.abbreviated,time:.shortened)).font(.caption) }
                if scan.finished && !scan.truncated && scan.obd.allSatisfy({ $0 == 1 }) {
                    Text("Stored \(scan.codes.filter { $0.kind == 1 }.count) · Pending \(scan.codes.filter { $0.kind == 2 }.count) · Permanent \(scan.codes.filter { $0.kind == 3 }.count)").font(.caption)
                } else { Text("Incomplete scan. Review unread results in Faults.").font(.caption).foregroundStyle(.orange) }
            }
        } else { Text("No saved fault scan. Use Faults when parked with ignition on and engine off.").font(.callout) }
    }
    var body: some View {
        Group {
            if let report = drive.coverage {
                Section {
                    VStack(alignment:.leading,spacing:8) {
                        Text("Jetta GLI · Unitronic baseline").font(.headline)
                        Text("Analyzed \(analysisDate(report.generated_utc))").font(.caption).foregroundStyle(.secondary)
                        Text(nextStep(report)).font(.callout)
                    }.padding(.vertical,4)
                }
                Section("Estimated collection goals") {
                    ForEach(report.groups) { group in
                        NavigationLink {
                            CoverageDetails(group:group)
                        } label: {
                            HStack(spacing:12) {
                                Image(systemName:group.icon).foregroundStyle(.teal).frame(width:24)
                                VStack(alignment:.leading,spacing:6) {
                                    Text(group.label).font(.subheadline.weight(.medium))
                                    Text("\(group.collected) of \(group.goals.count) goals collected").font(.caption).foregroundStyle(.secondary)
                                    if let first = group.goals.first(where: { !$0.met }), let target = first.goal {
                                        Text("\(first.label) · \(first.display(target - first.value)) left")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.padding(.vertical,4)
                        }
                    }
                    if let plan = report.plan {
                        NavigationLink { EngineCoverageGrid(plan:plan) } label: {
                            Label("RPM and load",systemImage:"square.grid.3x3")
                        }
                    } else {
                        Text("Waiting for the expanded laptop report. The original timers are still available.").font(.caption)
                    }
                }
                Section("Review separately") {
                    scanStatus
                    DisclosureGroup("Observations and open checks") {
                        ForEach(Array(report.review_notes.enumerated()),id:\.offset) { _, note in
                            if report.plan == nil || !report.groups.contains(where: { note.hasPrefix($0.label + " · ") }) {
                                Text(note).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    DisclosureGroup("Analysis details") {
                        LabeledContent("Included files",value:String(report.accepted_recordings))
                        LabeledContent("Excluded files",value:String(report.excluded_recordings))
                        Text("Simulations, incomplete recordings and mismatched software are excluded. Keep future calibrations separate.").font(.caption)
                        Text(drive.coverageStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Section("Your driving checklist") {
                    Text(drive.account.isEmpty ? "Connect Google Drive in Settings, then upload a recording to begin." : "Upload a recording and keep the Windows laptop awake with Google Drive running.")
                    Text(drive.coverageStatus).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Review when parked. These estimates measure data collected. They cannot establish engine health or approve a tune.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
final class WattuneAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        guard [DriveSync.sessionID, DriveSync.legacySessionID].contains(identifier) else { completionHandler(); return }
        DriveSync.shared.backgroundCompletions[identifier] = completionHandler
    }
}


@MainActor
struct DriveSyncPanel: View {
    @ObservedObject var drive = DriveSync.shared
    @State private var confirmDisconnect = false
    var body: some View {
        Section {
            if !drive.configured {
                Label("Drive setup needed", systemImage: "icloud.slash")
                Text("Complete the one-time Google Drive setup on your Mac, then rebuild Wattune.").font(.callout).foregroundStyle(.secondary)
                DisclosureGroup("Setup instructions") {
                    Text("Open GOOGLE_DRIVE_SETUP.txt in the Wattune project on your Mac.").font(.caption)
                }
            } else if drive.account.isEmpty {
                Button { drive.connect() } label: {
                    Label("Connect Google Drive", systemImage: "icloud.and.arrow.up")
                }
                Text("Connect to automatically upload saved recordings and receive your coverage checklist.").font(.caption).foregroundStyle(.secondary)
            } else {
                Label(drive.account, systemImage: "person.crop.circle").font(.subheadline)
                Toggle("Automatic uploads", isOn: Binding(get: { drive.automatic }, set: { drive.setAutomatic($0) }))
                Toggle("Automatic uploads on cellular data", isOn: Binding(get: { drive.cellular }, set: { drive.setCellular($0) })).disabled(!drive.automatic)
                DisclosureGroup("Upload status & help") {
                    Text(drive.status).font(.callout)
                    LabeledContent("Waiting to upload", value: String(drive.pending))
                    LabeledContent("Verified uploads", value: String(drive.completed))
                    Button("Retry uploads") { drive.retry() }.disabled(!drive.automatic)
                    Text("Uploads begin after a recording saves. Network availability and iPhone background scheduling can delay them.").font(.caption).foregroundStyle(.secondary)
                }
                Button("Disconnect account", role: .destructive) { confirmDisconnect = true }
                    .confirmationDialog("Disconnect Google Drive?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) { drive.disconnect() }
                        Button("Cancel", role: .cancel) { }
                    } message: {
                        Text("Automatic uploads will pause. Recordings on your iPhone and Google Drive will stay saved.")
                    }
            }
        } header: {
            Text("Google Drive")
        } footer: {
            Text("Your recordings stay on this iPhone after upload. Cellular uploads use your mobile data plan.")
        }
    }
}
