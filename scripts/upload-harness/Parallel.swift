@preconcurrency import Foundation

/// Drive fixture that keeps every file separate, so uploads can overlap.
nonisolated final class ParallelDrive: @unchecked Sendable {
    let lock = NSLock()
    let size: Int64, md5: String
    var names: [String: String] = [:], complete: Set<String> = [], uploading: Set<String> = []
    var generated = 0, peak = 0
    init(size: Int64, md5: String) { self.size = size; self.md5 = md5 }

    /// A cancelled upload no longer counts as running.
    func stopped(_ request: URLRequest) {
        guard request.httpMethod == "PUT", !request.value(forHTTPHeaderField: "Content-Range")!.hasPrefix("bytes */") else { return }
        lock.lock(); defer { lock.unlock() }
        uploading.remove(String(request.url!.query!.dropFirst("upload_id=".count)))
    }

    func handle(_ request: URLRequest) -> (Int, [String: String], [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        let url = request.url!, path = url.path
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        if path.hasSuffix("/generateIds") { generated += 1; return (200, [:], ["ids": ["file\(generated)"]]) }
        if path == "/drive/v3/files/parent" {
            return (200, [:], ["id": "parent", "name": "Test", "mimeType": "application/vnd.google-apps.folder", "capabilities": ["canAddChildren": true]])
        }
        if path == "/drive/v3/files" {
            let taken = complete.filter { query["q"]!.contains("name='\(names[$0]!)'") }
            return (200, [:], ["files": taken.map { ["id": $0] }])
        }
        if path == "/upload/drive/v3/files", request.httpMethod == "POST" {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer.prefix(count)) }
            }
            let metadata = try! JSONSerialization.jsonObject(with: body) as! [String: Any]
            let id = metadata["id"] as! String
            names[id] = (metadata["name"] as! String)
            return (200, ["Location": "https://www.googleapis.com/upload/drive/v3/files?upload_id=\(id)"], [:])
        }
        if request.httpMethod == "PUT" {
            let id = query["upload_id"]!
            if request.value(forHTTPHeaderField: "Content-Range")!.hasPrefix("bytes */") {
                uploading.insert(id); peak = max(peak, uploading.count)
                return (308, [:], [:])
            }
            uploading.remove(id); complete.insert(id)
            return (200, [:], [:])
        }
        let id = url.lastPathComponent
        guard complete.contains(id) else { return (404, [:], [:]) }
        return (200, [:], ["id": id, "name": names[id]!, "size": String(size), "md5Checksum": md5, "parents": ["parent"], "trashed": false])
    }
}

nonisolated final class ParallelProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var drive: ParallelDrive!
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        // Holding data PUTs open is what makes overlap observable.
        let isData = request.httpMethod == "PUT" && !request.value(forHTTPHeaderField: "Content-Range")!.hasPrefix("bytes */")
        let thread = CFRunLoopGetCurrent()
        DispatchQueue.global().asyncAfter(deadline: .now() + (isData ? 0.3 : 0)) {
            CFRunLoopPerformBlock(thread, CFRunLoopMode.defaultMode.rawValue) {
                guard !self.stopped else { return }
                let (code, headers, body) = Self.drive.handle(self.request)
                self.client?.urlProtocol(self, didReceive: HTTPURLResponse(url: self.request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
                self.client?.urlProtocolDidFinishLoading(self)
            }
            CFRunLoopWakeUp(thread)
        }
    }
    override func stopLoading() { stopped = true; Self.drive.stopped(request) }
}

@MainActor func parallelUploadChecks(directory: URL) async throws {
    let file = directory.appendingPathComponent("parallel.bin")
    try Data(repeating: 0x33, count: 65_536).write(to: file)
    let source = try UploadSource(path: file.path)
    let drive = ParallelDrive(size: source.identity.size, md5: try source.md5())
    ParallelProtocol.drive = drive
    let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ParallelProtocol.self]
    let engine = DriveUploadEngine(session: URLSession(configuration: config), tokens: { account, _ in GoogleAccessToken(accountID: account, token: "fixture-secret") })
    let uploads = UploadCoordinator(engine: engine, store: UploadStore(root: directory.appendingPathComponent("parallel-store")))
    func submit(_ name: String, path: String = file.path) throws -> UUID {
        try uploads.submit(AutomationCommand(id: UUID(), action: "upload", name: name, sourcePath: path, driveFolder: "parent", accountID: "test-account")).command.id
    }
    func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<1500 { if condition() { return }; try await Task.sleep(for: .milliseconds(20)) }
        fatalError("FAIL timed out: \(what)")
    }
    func state(_ id: UUID) -> String { uploads.job(id)!.state }

    let batch = try (1...12).map { try submit("clip\($0).mp4") }
    // Retry is not blocked by submit's duplicate check, so two same-name jobs can both be queued.
    let first = try submit("same.mp4")
    _ = try uploads.cancel(first)
    let second = try submit("same.mp4")
    _ = try uploads.retry(first, newName: nil)
    try await wait("first upload starts") { state(batch[0]) == "uploading" }
    _ = try uploads.cancel(batch[0])
    try await wait("batch settles") { !uploads.hasActiveJobs }
    check("uploads overlap up to the limit (peak \(drive.peak))", drive.peak == UploadCoordinator.maxConcurrentUploads)
    check("cancelling one upload leaves the others running", state(batch[0]) == "cancelled" && batch.dropFirst().allSatisfy { state($0) == "completed" })
    check("each upload gets its own Drive file", Set(batch.dropFirst().map { uploads.job($0)!.upload!.remoteFileID! }).count == 11)
    check("same-name uploads never both land on Drive", Set([state(first), state(second)]) == ["completed", "failed"]
        && [first, second].contains { uploads.job($0)!.errorCode == "name_conflict" })

    let big = directory.appendingPathComponent("big.bin")
    _ = FileManager.default.createFile(atPath: big.path, contents: nil)
    let handle = try FileHandle(forWritingTo: big); try handle.truncate(atOffset: 8 << 30); try handle.close()
    let hashing = try submit("big.mp4", path: big.path), small = try submit("small.mp4")
    try await wait("small upload finishes") { state(small) == "completed" }
    check("a large file being hashed does not stall other uploads", state(hashing) == "hashing")
    _ = try uploads.cancel(hashing)
    try await wait("hashing stops on cancel") { state(hashing) == "cancelled" }
    check("cancel stops hashing", true)
}
