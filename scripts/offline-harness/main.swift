import Foundation
import CryptoKit

nonisolated func descendants(of folder: URL, skipsHidden: Bool = false) -> [URL] {
    let options: FileManager.DirectoryEnumerationOptions = skipsHidden ? [.skipsHiddenFiles] : []
    guard let walker = FileManager.default.enumerator(
        at: folder,
        includingPropertiesForKeys: nil,
        options: options
    ) else { return [] }
    return walker.compactMap { $0 as? URL }
}

// A synthetic Drive served through URLProtocol: a folder tree for the scan
// tests, and real file bytes (range requests included) for the download tests.

let latency: UInt64 = 120_000_000 // 120ms per API round trip

struct Node { let id: String; let children: [String]; let files: Int }

var tree: [String: Node] = [:]
var rootKids: [String] = []
for a in 0..<4 {
    let idA = "a\(a)"
    rootKids.append(idA)
    var kidsA: [String] = []
    for b in 0..<3 {
        let idB = "b\(a)_\(b)"
        kidsA.append(idB)
        tree[idB] = Node(id: idB, children: [], files: 5)
    }
    tree[idA] = Node(id: idA, children: kidsA, files: 2)
}
tree["root"] = Node(id: "root", children: rootKids, files: 1)
// A shortcut cycle: the last leaf claims the root as a child.
tree["b3_2"] = Node(id: "b3_2", children: ["root"], files: 5)

// Three files sharing one name inside the root folder. Declared before it is
// used: top level runs in order, and reading it above its own line is a
// use-before-initialisation that segfaults rather than failing to compile.
let duplicateNameIDs = ["dup_c", "dup_a", "dup_b"]
let expectedFiles = 1 + 4 * 2 + 12 * 5 + duplicateNameIDs.count
let fileSize = 1000
let expectedBytes = Int64(expectedFiles * fileSize)

// Deterministic content for a file ID, so a download can be checked byte for byte.
func contents(for id: String, size: Int, offset: Int = 0) -> Data {
    var data = Data(capacity: size)
    let seed = Array(id.utf8)
    for i in offset..<(offset + size) { data.append(seed[i % seed.count] &+ UInt8(i % 251)) }
    return data
}

func md5(for id: String, size: Int) -> String {
    Insecure.MD5.hash(data: contents(for: id, size: size))
        .map { String(format: "%02x", $0) }
        .joined()
}

// The one big file used for the multi-part range test.
let bigID = "bigfile"
// A file whose Drive name carries no extension.
let bareID = "barename"
// A file whose Drive name ends in something that only looks like one.
let timestampID = "timestamped"
// Metadata deliberately disagrees with the served bytes for integrity cleanup.
let corruptID = "corrupt-checksum"
let secondAccountOnlyID = "second-account-only-\(UUID().uuidString)"
let noAccountAccessID = "no-account-access-\(UUID().uuidString)"
let bigSize = 300 * 1024 * 1024 / 1000 // 300 KB stand-in; size is faked in metadata
let bigDeclaredSize = 300 * 1024 * 1024

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var live = 0
    private var peak = 0
    func hit(_ kind: String) { lock.lock(); counts[kind, default: 0] += 1; lock.unlock() }
    func enter() { lock.lock(); live += 1; peak = max(peak, live); lock.unlock() }
    func leave() { lock.lock(); live -= 1; lock.unlock() }
    func count(_ kind: String) -> Int { lock.lock(); defer { lock.unlock() }; return counts[kind] ?? 0 }
    var maxConcurrent: Int { lock.lock(); defer { lock.unlock() }; return peak }
    func reset() { lock.lock(); counts = [:]; live = 0; peak = 0; lock.unlock() }
}
let counter = Counter()
let mediaCounter = Counter()

/// Issues tokens that really expire, and lets the stubbed Drive refuse old ones.
/// Like the login manager, it hands out a new one shortly before that happens.
final class TokenOffice: @unchecked Sendable {
    private let lock = NSLock()
    private let life: TimeInterval
    private var issued: [(token: String, expires: Date)] = []
    init(life: TimeInterval) { self.life = life }
    func current() -> String {
        lock.lock(); defer { lock.unlock() }
        if let last = issued.last, last.expires.timeIntervalSinceNow > life / 2 { return last.token }
        issued.append(("timed-\(issued.count)", Date(timeIntervalSinceNow: life)))
        return issued.last!.token
    }
    func accepts(_ authorization: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return issued.contains { "Bearer \($0.token)" == authorization && $0.expires > Date() }
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return issued.count }
}
nonisolated(unsafe) var tokenOffice: TokenOffice?
nonisolated(unsafe) var mediaDelay: TimeInterval = 0

final class DriveStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "www.googleapis.com"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = self.request
        let url = request.url!
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let query = components.queryItems ?? []
        let isMedia = query.contains { $0.name == "alt" && $0.value == "media" }
        let rangeHeader = request.value(forHTTPHeaderField: "Range")

        if url.path.contains("coordinator-test") {
            let mode = url.lastPathComponent
            let header = mode == "wrong-range" ? "bytes 1-4/5" : mode == "slow" ? "bytes 0-1048575/1048576" : "bytes 0-3/4"
            let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: ["Content-Range": header])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if mode == "slow" {
                client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 128 * 1024))
                return // connected but stalled: the watchdog must cancel it
            }
            client?.urlProtocol(self, didLoad: Data([1, 2, 3, 4, 5]))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if let tokenOffice, !tokenOffice.accepts(request.value(forHTTPHeaderField: "Authorization")) {
            counter.hit("expired")
            let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("expired".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        if isMedia {
            counter.hit("media")
            if rangeHeader != nil { counter.hit("range") }
            let id = url.lastPathComponent
            let size = id == bigID ? bigDeclaredSize : fileSize

            if let rangeHeader, let spec = rangeHeader.split(separator: "=").last {
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                let lower = Int(parts[0]) ?? 0
                let upper = parts.count > 1 ? (Int(parts[1]) ?? size - 1) : size - 1
                let slice = contents(for: id, size: min(upper, size - 1) - lower + 1, offset: lower)
                let response = HTTPURLResponse(
                    url: url, statusCode: 206, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes \(lower)-\(upper)/\(size)",
                                   "Content-Length": "\(slice.count)"])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if counter.count("inject-disconnect") > 0 && id == bigID && lower == 0 && upper > 1 {
                    counter.hit("interrupted-range")
                    client?.urlProtocol(self, didLoad: slice.prefix(slice.count / 2))
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [self] in
                        client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                    return
                }
                if lower == 4 * 1024 * 1024 { counter.hit("resumed-range-suffix") }
                client?.urlProtocol(self, didLoad: Data(slice))
                client?.urlProtocolDidFinishLoading(self)
                return
            }

            let body = contents(for: id, size: size)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Length": "\(body.count)"])!
            let respond = { [self] in
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: body)
                client?.urlProtocolDidFinishLoading(self)
            }
            guard mediaDelay > 0 else { return respond() }
            // Held briefly so overlap is observable.
            mediaCounter.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + mediaDelay) { mediaCounter.leave(); respond() }
            return
        }

        counter.enter()
        Task {
            try? await Task.sleep(nanoseconds: latency)
            counter.leave()

            let body: [String: Any]
            if let q = query.first(where: { $0.name == "q" })?.value,
               let start = q.range(of: "'"), let end = q.range(of: "' in parents") {
                counter.hit("list")
                let folderID = String(q[start.upperBound..<end.lowerBound])
                let node = tree[folderID]!
                var files: [[String: Any]] = []
                for c in node.children {
                    files.append(["id": c, "name": c, "mimeType": "application/vnd.google-apps.folder"])
                }
                for f in 0..<node.files {
                    let id = "\(folderID)_f\(f)"
                    files.append(["id": id, "name": "\(id).jpg",
                                  "mimeType": "image/jpeg", "size": "\(fileSize)",
                                  "md5Checksum": md5(for: id, size: fileSize),
                                  "thumbnailLink": "https://lh3.googleusercontent.com/\(id)",
                                  "thumbnailVersion": "1"])
                }
                // Drive identifies files by id, so one folder really can hold
                // several files with identical names. Only the root carries
                // them, to keep the counts elsewhere unchanged.
                if folderID == "root" {
                    for (index, id) in duplicateNameIDs.enumerated() {
                        files.append(["id": id, "name": "invoice.pdf",
                                      "mimeType": "application/pdf", "size": "\(fileSize)",
                                      "md5Checksum": md5(for: id, size: fileSize)])
                        _ = index
                    }
                }
                body = ["files": files]
            } else {
                counter.hit("metadata")
                let id = url.lastPathComponent
                let authorization = request.value(forHTTPHeaderField: "Authorization")
                if (id == secondAccountOnlyID && authorization != "Bearer second-token") || id == noAccountAccessID {
                    let errorBody = try! JSONSerialization.data(withJSONObject: [
                        "error": ["code": 404, "message": "File not found"]
                    ])
                    let response = HTTPURLResponse(
                        url: url,
                        statusCode: 404,
                        httpVersion: "HTTP/1.1",
                        headerFields: nil
                    )!
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: errorBody)
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
                if id == bigID {
                    body = ["id": id, "name": "big.bin", "mimeType": "application/octet-stream",
                            "size": "\(bigDeclaredSize)"]
                } else if tree[id] != nil {
                    body = ["id": id, "name": id, "mimeType": "application/vnd.google-apps.folder"]
                } else if id == bareID {
                    // A real case from Drive: a clip uploaded under a name with no
                    // extension at all, its type known only from the metadata.
                    body = ["id": id, "name": "Vo", "mimeType": "video/mp4", "size": "\(fileSize)",
                            "md5Checksum": md5(for: id, size: fileSize)]
                } else if id == timestampID {
                    // The other real shape: a name whose trailing ".549Z" is part
                    // of a timestamp, which macOS reads as an unknown extension.
                    body = ["id": id, "name": "ไฟล์ - 2026-08-10T05:03:42.549Z",
                            "mimeType": "video/quicktime", "size": "\(fileSize)",
                            "md5Checksum": md5(for: id, size: fileSize)]
                } else if id == corruptID {
                    body = ["id": id, "name": "corrupt.bin", "mimeType": "application/octet-stream",
                            "size": "\(fileSize)", "md5Checksum": String(repeating: "0", count: 32)]
                } else {
                    body = ["id": id, "name": "\(id).jpg", "mimeType": "image/jpeg", "size": "\(fileSize)",
                            "md5Checksum": md5(for: id, size: fileSize)]
                }
            }

            let data = try! JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

EphemeralConfigPatch.protocolClass = DriveStub.self
EphemeralConfigPatch.install()
let config = URLSessionConfiguration.ephemeral
config.protocolClasses = [DriveStub.self]
let session = URLSession(configuration: config)
let service = GoogleDriveDownloadService(loginManager: StubLogin(), urlSession: session)

var failures = 0
func check(_ label: String, _ actual: Any, _ expected: Any) {
    let ok = "\(actual)" == "\(expected)"
    print("\(ok ? "PASS" : "FAIL") \(label): got \(actual), expected \(expected)")
    if !ok { failures += 1 }
}
func pass(_ label: String, _ condition: Bool, _ detail: String = "") {
    print("\(condition ? "PASS" : "FAIL") \(label)\(detail.isEmpty ? "" : ": \(detail)")")
    if !condition { failures += 1 }
}

// MARK: - 0. Multi-account access routing

print("--- multi-account access routing")
let multiAccountService = GoogleDriveDownloadService(
    loginManager: StubLogin(tokens: [
        GoogleAccessToken(accountID: "account-1", token: "first-token"),
        GoogleAccessToken(accountID: "account-2", token: "second-token")
    ]),
    urlSession: session
)
let routedResult = try await multiAccountService.analyzeLink(itemID: secondAccountOnlyID, resourceKey: nil)
if case .success(let routedAnalysis) = routedResult {
    check("falls through to the account with access", routedAnalysis.accessAccountID ?? "nil", "account-2")
} else {
    pass("falls through to the account with access", false, "got \(routedResult)")
}

let deniedResult = try await multiAccountService.analyzeLink(itemID: noAccountAccessID, resourceKey: nil)
pass("reports when no connected account has access", deniedResult == .noAccountAccess)

let signedOutService = GoogleDriveDownloadService(loginManager: StubLogin(tokens: []), urlSession: session)
let signedOutResult = try await signedOutService.analyzeLink(
    itemID: "signed-out-\(UUID().uuidString)",
    resourceKey: nil
)
pass("asks for sign-in when no account is connected", signedOutResult == .needsAuthentication)

// MARK: - 1. Folder analysis

print("--- folder analysis")
let started = Date()
let result = try await service.analyzeLink(itemID: "root", resourceKey: nil)
let elapsed = Date().timeIntervalSince(started)

guard case .success(let analysis) = result else {
    print("FAIL: analysis did not succeed: \(result)")
    exit(1)
}
check("fileCount", analysis.fileCount ?? -1, expectedFiles)
check("totalBytes", analysis.totalBytes ?? -1, expectedBytes)
check("images in breakdown", analysis.categoryBreakdown?.images ?? -1, expectedFiles - duplicateNameIDs.count)
check("documents in breakdown", analysis.categoryBreakdown?.documents ?? -1, duplicateNameIDs.count)
check("folder manifest", analysis.folderItems?.count ?? -1, expectedFiles)
let imageOnly = analysis.selectingFolderItems(Set(["root_f0", "a0_f0"]))
check("selected analysis fileCount", imageOnly.fileCount ?? -1, 2)
check("selected analysis bytes", imageOnly.totalBytes ?? -1, Int64(fileSize * 2))
check("folder listings", counter.count("list"), 17)
let sequentialFloor = 18 * 0.12
pass("parallel scan", elapsed < sequentialFloor * 0.6,
     String(format: "%.2fs vs %.2fs sequential", elapsed, sequentialFloor))
pass("concurrency cap respected", counter.maxConcurrent <= 6, "peak \(counter.maxConcurrent)")
pass("terminated despite a folder cycle", true)

// MARK: - 2. Folder download

print("--- folder download")
let sandbox = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dd-harness-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: sandbox) }

counter.reset()
let folderRequest = DownloadRequest(driveLink: "x", itemID: "root", destinationURL: sandbox,
                                    resourceKey: nil, resumeID: UUID())

// While the download runs, sample how long the main actor stays blocked. The
// engine creates directories, stats every planned file and sweeps stale staging
// files; when that ran main-actor-isolated the sampler below starved.
final class Stall: @unchecked Sendable {
    private let lock = NSLock()
    private var worst: Double = 0
    func record(_ gap: Double) { lock.lock(); worst = max(worst, gap); lock.unlock() }
    var worstGap: Double { lock.lock(); defer { lock.unlock() }; return worst }
}
let stall = Stall()
let sampling = Task { @MainActor in
    var last = Date()
    while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000)
        let now = Date()
        stall.record(now.timeIntervalSince(last))
        last = now
    }
}

let folderURL = try await service.download(folderRequest) { _ in }
sampling.cancel()
pass("main actor stayed responsive during the download",
     stall.worstGap < 0.25, String(format: "worst stall %.0f ms", stall.worstGap * 1000))

var downloaded = 0
var corrupt: [String] = []
for url in descendants(of: folderURL, skipsHidden: true) {
    guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
    downloaded += 1
    // The same-name files are checked on their own below: their id can't be
    // recovered from a filename they had to be renamed out of.
    guard !url.lastPathComponent.hasPrefix("invoice") else { continue }
    let id = url.deletingPathExtension().lastPathComponent
    let onDisk = try Data(contentsOf: url)
    if onDisk != contents(for: id, size: fileSize) { corrupt.append(url.lastPathComponent) }
}
check("files written", downloaded, expectedFiles)
pass("every file byte-identical", corrupt.isEmpty, corrupt.isEmpty ? "" : "\(corrupt.count) wrong: \(corrupt.prefix(3))")
let leftovers = descendants(of: folderURL).filter { $0.pathExtension == "dddownload" }.count
check("no .dddownload left behind", leftovers, 0)

// Drive lets one folder hold several files with the same name; downloaded
// as-is they all take the same path and silently overwrite each other.
let sameName = ((try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil))  ?? [])
    .filter { $0.lastPathComponent.hasPrefix("invoice") }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
check("every same-named file kept", sameName.count, duplicateNameIDs.count)
// The lowest file id keeps the unsuffixed name — that is what makes the
// assignment reproducible on a resume, and it is not the order Drive listed
// them in (the stub lists dup_c first).
let plainName = sameName.first { $0.lastPathComponent == "invoice.pdf" }
pass("the plain name went to the lowest file id",
     plainName.flatMap { try? Data(contentsOf: $0) } == contents(for: duplicateNameIDs.sorted()[0], size: fileSize),
     "expected \(duplicateNameIDs.sorted()[0])'s bytes in invoice.pdf")
let sameNameBytes = Set(sameName.compactMap { try? Data(contentsOf: $0) })
check("each holds its own file's bytes, none overwritten", sameNameBytes.count, duplicateNameIDs.count)
// Suffixes are assigned in file-id order so a resume finds the same names.
check("suffixes assigned deterministically by id",
      sameName.map(\.lastPathComponent).joined(separator: ","),
      "invoice (2).pdf,invoice (3).pdf,invoice.pdf")

// MARK: - 2b. Selective folder download

print("--- selective folder download")
let selectiveDestination = sandbox.appendingPathComponent("selective")
try FileManager.default.createDirectory(at: selectiveDestination, withIntermediateDirectories: true)
let selectiveIDs: Set<String> = ["root_f0", "a0_f0"]
let selectiveMediaBefore = counter.count("media")
let selectiveListingsBefore = counter.count("list")
let selectedManifest = analysis.folderItems?.filter { selectiveIDs.contains($0.id) } ?? []
pass("selected manifest keeps Drive checksums", selectedManifest.allSatisfy { $0.md5Checksum != nil })
pass("folder manifest keeps Google thumbnails", selectedManifest.allSatisfy {
    $0.thumbnailLink?.contains($0.id) == true && $0.thumbnailVersion == "1"
})
let selectiveURL = try await service.download(
    DownloadRequest(
        driveLink: "x",
        itemID: "root",
        destinationURL: selectiveDestination,
        resourceKey: nil,
        resumeID: UUID(),
        selectedFileIDs: selectiveIDs,
        selectedFolderItems: selectedManifest
    )
) { _ in }
let selectiveFiles = descendants(of: selectiveURL, skipsHidden: true).filter {
    (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
}
check("only selected files fetched", counter.count("media") - selectiveMediaBefore, selectiveIDs.count)
check("selected files skip a second folder scan", counter.count("list") - selectiveListingsBefore, 0)
check("only selected files written", selectiveFiles.count, selectiveIDs.count)
let emptyDirectories = descendants(of: selectiveURL, skipsHidden: true).filter { url in
    guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
    return (try? FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty) == true
}
check("no empty unselected folders left", emptyDirectories.count, 0)

// MARK: - 3. Resume: an interrupted folder only re-fetches what's missing
//
// A *completed* folder has its in-progress marker cleared, so downloading the
// same link again is deliberately a fresh copy ("root (1)"). To exercise the
// resume path, put the marker back and delete a few files, the state a killed
// run leaves behind.

print("--- folder resume")
try "root".write(to: folderURL.appendingPathComponent(".dropdrive-inprogress"),
                 atomically: true, encoding: .utf8)
let deleted = Array(descendants(of: folderURL, skipsHidden: true).filter { $0.pathExtension == "jpg" }.prefix(3))
for url in deleted { try FileManager.default.removeItem(at: url) }

let mediaBefore = counter.count("media")
// Simulate a disk that fits only the missing files plus the normal reserve,
// not another copy of the entire folder. Use the production planning engine.
let tightFree = DownloadSpaceBudget.reserveBytes + Int64(deleted.count * fileSize)
let tightService = GoogleDriveDownloadService(loginManager: StubLogin(), urlSession: session,
    destinationCapacity: { _ in .available(tightFree) })
pass("resume fixture cannot fit the whole folder again", tightFree < DownloadSpaceBudget.required(forRemainingBytes: expectedBytes))
let secondRoot = try await tightService.download(
    DownloadRequest(driveLink: "x", itemID: "root", destinationURL: sandbox,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("resumed into the same folder", secondRoot.path, folderURL.path)
check("only the missing files re-downloaded", counter.count("media") - mediaBefore, deleted.count)
pass("deleted files restored", deleted.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

let freshDestination = sandbox.appendingPathComponent("tight-fresh", isDirectory: true)
try FileManager.default.createDirectory(at: freshDestination, withIntermediateDirectories: true)
let freshMediaBefore = counter.count("media")
do {
    _ = try await tightService.download(DownloadRequest(driveLink: "x", itemID: "root",
        destinationURL: freshDestination, resourceKey: nil, resumeID: UUID())) { _ in }
    pass("fresh folder rejects insufficient capacity", false)
} catch {
    pass("fresh folder rejects insufficient capacity", (error as NSError).domain == NSCocoaErrorDomain &&
        (error as NSError).code == CocoaError.fileWriteOutOfSpace.rawValue)
}
check("insufficient capacity starts no file transfers", counter.count("media") - freshMediaBefore, 0)

// MARK: - 4. Multi-part ranged download of a large file

print("--- selected same-name destination")
// Finder allows trailing spaces; treat the visually identical name as the
// chosen folder too, without renaming the user's folder on disk.
let selectedRoot = sandbox.appendingPathComponent("selected/root ", isDirectory: true)
try FileManager.default.createDirectory(at: selectedRoot, withIntermediateDirectories: true)
let existingInvoice = selectedRoot.appendingPathComponent("invoice.pdf")
let originalInvoice = Data("User's existing document".utf8)
try originalInvoice.write(to: existingInvoice)
let unrelatedPartial = selectedRoot.appendingPathComponent("other.dddownload")
try originalInvoice.write(to: unrelatedPartial)
let emptyUserFolder = selectedRoot.appendingPathComponent("Keep Empty", isDirectory: true)
try FileManager.default.createDirectory(at: emptyUserFolder, withIntermediateDirectories: true)
let borrowedFiles = analysis.folderItems!.filter { duplicateNameIDs.contains($0.id) }
let borrowedID = UUID()
let borrowedRequest = DownloadRequest(
    driveLink: "x", itemID: "root", destinationURL: selectedRoot,
    resumeID: borrowedID, selectedFileIDs: Set(duplicateNameIDs), selectedFolderItems: borrowedFiles)
let borrowedResult = try await service.download(borrowedRequest) { _ in }
check("selected folder used directly", borrowedResult.path, selectedRoot.path)
pass(
    "no nested folder with same name",
    !FileManager.default.fileExists(atPath: selectedRoot.appendingPathComponent("root").path))
check("existing document unchanged", try Data(contentsOf: existingInvoice), originalInvoice)
pass("existing empty directory preserved", FileManager.default.fileExists(atPath: emptyUserFolder.path))
pass("unrelated staging file preserved", FileManager.default.fileExists(atPath: unrelatedPartial.path))
var reservedPaths: [String: String] = [:]
for id in duplicateNameIDs {
    let expected = contents(for: id, size: fileSize)
    let match = descendants(of: selectedRoot).first { (try? Data(contentsOf: $0)) == expected }
    pass("collision-safe file saved: \(id)", match != nil)
    reservedPaths[id] = match!.lastPathComponent
}
let manifestURL = selectedRoot.appendingPathComponent(".dropdrive-resume-\(borrowedID.uuidString).json")
let manifest = try JSONSerialization.data(withJSONObject: ["itemID": "root", "paths": reservedPaths])
try manifest.write(to: manifestURL)
let missingBorrowed = selectedRoot.appendingPathComponent(reservedPaths[duplicateNameIDs[0]]!)
try FileManager.default.removeItem(at: missingBorrowed)
let borrowedBefore = counter.count("media")
_ = try await service.download(borrowedRequest) { _ in }
check("selected-folder resume only fetches missing file", counter.count("media") - borrowedBefore, 1)
check("selected-folder resume preserves existing document", try Data(contentsOf: existingInvoice), originalInvoice)
try manifest.write(to: manifestURL)
let ownedStage = missingBorrowed.appendingPathExtension("dddownload")
try originalInvoice.write(to: ownedStage)
GoogleDriveDownloadService.removePartialFolderArtifact(itemID: "root", in: selectedRoot, resumeID: borrowedID)
pass("cancellation preserves chosen directory", FileManager.default.fileExists(atPath: selectedRoot.path))
check("cancellation preserves user document", try Data(contentsOf: existingInvoice), originalInvoice)
pass("cancellation preserves finished file", FileManager.default.fileExists(atPath: missingBorrowed.path))
pass(
    "cancellation only removes owned staging",
    !FileManager.default.fileExists(atPath: ownedStage.path)
        && FileManager.default.fileExists(atPath: unrelatedPartial.path))

print("--- collision-suffixed folder resume")
let suffixedID = UUID()
let suffixedRequest = DownloadRequest(
    driveLink: "x", itemID: "root", destinationURL: sandbox,
    resumeID: suffixedID, selectedFileIDs: Set(duplicateNameIDs), selectedFolderItems: borrowedFiles)
let suffixed = try await service.download(suffixedRequest) { _ in }
pass("new download avoids completed folder", suffixed != folderURL)
try JSONSerialization.data(withJSONObject: ["itemID": "root", "resumeID": suffixedID.uuidString])
    .write(to: suffixed.appendingPathComponent(".dropdrive-inprogress"))
let missingSuffixed = descendants(of: suffixed, skipsHidden: true).first!
try FileManager.default.removeItem(at: missingSuffixed)
let suffixedBefore = counter.count("media")
let resumedSuffix = try await service.download(suffixedRequest) { _ in }
check("resume reuses collision-suffixed folder", resumedSuffix.path, suffixed.path)
check("suffixed resume only fetches missing file", counter.count("media") - suffixedBefore, 1)

print("--- multi-part download")
// Regression for the production pause deadlock: task cancellation acquires
// Swift's task-status lock while a URLSession completion resumes that task.
// A wall-clock watchdog fails the process even if the cooperative pool deadlocks.
let cancellationDeadline = DispatchSource.makeTimerSource(queue: .global())
cancellationDeadline.schedule(deadline: .now() + 30)
cancellationDeadline.setEventHandler { print("FAIL cancellation/completion deadlocked"); exit(1) }
cancellationDeadline.resume()
for round in 0..<200 {
    let target = sandbox.appendingPathComponent("cancel-race-\(round)")
    FileManager.default.createFile(atPath: target.path, contents: nil)
    let coordinator = try RangedStreamCoordinator(
        fileHandle: FileHandle(forWritingTo: target), startOffset: 0, expectedBytes: 4,
        onBytes: { _ in })
    let session = URLSession(configuration: .ephemeral, delegate: coordinator, delegateQueue: nil)
    let transfer = Task.detached {
        try await coordinator.run(session: session, request: URLRequest(
            url: URL(string: "https://www.googleapis.com/coordinator-test/overflow")!))
    }
    DispatchQueue.global().asyncAfter(deadline: .now() + Double(round % 5) / 1000) {
        transfer.cancel()
    }
    _ = await transfer.result
    session.invalidateAndCancel()
}
cancellationDeadline.cancel()
pass("200 concurrent cancellation/completion races settle without deadlock", true)
for mode in ["slow", "wrong-range", "overflow"] {
    let target = sandbox.appendingPathComponent("coordinator-\(mode)")
    FileManager.default.createFile(atPath: target.path, contents: nil)
    let handle = try FileHandle(forWritingTo: target)
    let coordinator = try RangedStreamCoordinator(fileHandle: handle, startOffset: 0, expectedBytes: mode == "slow" ? 1048576 : 4,
        onBytes: { _ in }, slowWindow: 0.5)
    let session = URLSession(configuration: .ephemeral, delegate: coordinator, delegateQueue: nil)
    do {
        try await coordinator.run(session: session, request: URLRequest(url: URL(string: "https://www.googleapis.com/coordinator-test/\(mode)")!))
        pass("\(mode) rejected", false)
    } catch {
        pass("\(mode) rejected", true)
        if mode == "slow" {
            pass("slow stream produces retryable timeout", (error as? URLError)?.code == .timedOut)
            check("slow stream preserves received prefix", coordinator.receivedBytes, 128 * 1024)
        } else {
            check("invalid range cannot write outside its slice", try Data(contentsOf: target).count, 0)
        }
    }
    session.invalidateAndCancel()
}
counter.reset()
let bigDest = sandbox.appendingPathComponent("big")
try FileManager.default.createDirectory(at: bigDest, withIntermediateDirectories: true)
let bigURL = try await service.download(
    DownloadRequest(driveLink: "x", itemID: bigID, destinationURL: bigDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
let bigOnDisk = try Data(contentsOf: bigURL)
check("large file size", bigOnDisk.count, bigDeclaredSize)
pass("large file byte-identical", bigOnDisk == contents(for: bigID, size: bigDeclaredSize))
// 300 MB -> 38 bounded 8 MB chunks claimed by six workers, plus one probe.
pass("bounded chunks avoid a large slow tail", counter.count("range") == 39, "\(counter.count("range")) ranged requests (38 + 1 probe)")

// MARK: - 5. The range probe is cached per host

print("--- range probe caching")
let rangeBefore = counter.count("range")
counter.hit("inject-disconnect")
let retriedBig = try await service.download(
    DownloadRequest(driveLink: "x", itemID: bigID, destinationURL: bigDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("second large file: one interrupted chunk retries only its suffix", counter.count("range") - rangeBefore, 39)
check("partial range bytes retained", counter.count("resumed-range-suffix"), 1)
pass("retried chunk is byte-identical", try Data(contentsOf: retriedBig) == contents(for: bigID, size: bigDeclaredSize))

// MARK: - 6. A single file never overwrites something already there

print("--- single-file overwrite protection")
let singleDest = sandbox.appendingPathComponent("single")
try FileManager.default.createDirectory(at: singleDest, withIntermediateDirectories: true)
// A file of the user's that happens to share the name Drive will hand back.
let collision = singleDest.appendingPathComponent("solo.jpg")
let precious = Data("do not lose me".utf8)
try precious.write(to: collision)

let soloURL = try await service.download(
    DownloadRequest(driveLink: "x", itemID: "solo", destinationURL: singleDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("downloaded alongside, not over", soloURL.lastPathComponent, "solo (1).jpg")
check("the existing file is untouched", try Data(contentsOf: collision), precious)
pass("the new file has the downloaded bytes",
     (try Data(contentsOf: soloURL)) == contents(for: "solo", size: fileSize))

// Google supplies md5Checksum for uploaded binary files. A mismatch must never
// leave a file that Finder or a resume pass could mistake for completed.
do {
    _ = try await service.download(
        DownloadRequest(driveLink: "x", itemID: corruptID, destinationURL: singleDest,
                        resourceKey: nil, resumeID: UUID())) { _ in }
    pass("checksum mismatch is rejected", false)
} catch DriveDownloadError.integrityMismatch {
    pass("checksum mismatch is rejected", true)
}
pass("checksum mismatch removes the bad file",
     !FileManager.default.fileExists(atPath: singleDest.appendingPathComponent("corrupt.bin").path))

// MARK: - 7. Renaming before the download starts

print("--- rename before download")
let renameDest = sandbox.appendingPathComponent("renamed")
try FileManager.default.createDirectory(at: renameDest, withIntermediateDirectories: true)

let renamedFile = try await service.download(
    DownloadRequest(driveLink: "x", itemID: "solo", destinationURL: renameDest,
                    resourceKey: nil, resumeID: UUID(), customName: "holiday clip")) { _ in }
check("file saved under the typed name", renamedFile.lastPathComponent, "holiday clip.jpg")
pass("renamed file has the downloaded bytes",
     (try Data(contentsOf: renamedFile)) == contents(for: "solo", size: fileSize))

// Typing the extension in as well must not double it up.
let withExtension = try await service.download(
    DownloadRequest(driveLink: "x", itemID: "solo", destinationURL: renameDest,
                    resourceKey: nil, resumeID: UUID(), customName: "beach.JPG")) { _ in }
check("a typed extension isn't doubled", withExtension.lastPathComponent, "beach.JPG")

// A "/" would otherwise silently turn the name into a subfolder path.
let slashed = try await service.download(
    DownloadRequest(driveLink: "x", itemID: "solo", destinationURL: renameDest,
                    resourceKey: nil, resumeID: UUID(), customName: "a/b")) { _ in }
check("a slash can't escape the destination folder", slashed.lastPathComponent, "a-b.jpg")
check("and nothing was written outside it", slashed.deletingLastPathComponent().path, renameDest.path)

let renamedFolder = try await service.download(
    DownloadRequest(driveLink: "x", itemID: "root", destinationURL: renameDest,
                    resourceKey: nil, resumeID: UUID(), customName: "My Folder")) { _ in }
check("folder created under the typed name", renamedFolder.lastPathComponent, "My Folder")
let renamedCount = descendants(of: renamedFolder, skipsHidden: true).filter {
    (try? $0.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
}.count
check("renaming a folder doesn't rename what's inside it", renamedCount, expectedFiles)

// MARK: - 8. A file Drive names without an extension

print("--- extension from the file's declared type")
let bareDest = sandbox.appendingPathComponent("bare")
try FileManager.default.createDirectory(at: bareDest, withIntermediateDirectories: true)

let bareURL = try await service.download(
    DownloadRequest(driveLink: "x", itemID: bareID, destinationURL: bareDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("extension taken from the mime type", bareURL.lastPathComponent, "Vo.mp4")
pass("bytes are the file's own", (try Data(contentsOf: bareURL)) == contents(for: bareID, size: fileSize))

// Renaming one of these still can't strip the type back off.
let bareRenamed = try await service.download(
    DownloadRequest(driveLink: "x", itemID: bareID, destinationURL: bareDest,
                    resourceKey: nil, resumeID: UUID(), customName: "intro shot")) { _ in }
check("a renamed one keeps the type too", bareRenamed.lastPathComponent, "intro shot.mp4")

// ".549Z" is a timestamp fragment, not a type — macOS shows the same blank
// "?" document for it as for no extension at all.
let stampedURL = try await service.download(
    DownloadRequest(driveLink: "x", itemID: timestampID, destinationURL: bareDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("an extension that types nothing gets a real one appended",
      stampedURL.lastPathComponent, "ไฟล์ - 2026-08-10T05-03-42.549Z.mov")

// A real extension is left alone even where the declared type disagrees:
// "big.bin" is served as application/octet-stream and must stay as it is.
let untouched = try await service.download(
    DownloadRequest(driveLink: "x", itemID: bigID, destinationURL: bareDest,
                    resourceKey: nil, resumeID: UUID())) { _ in }
check("a name with a real extension is left alone", untouched.lastPathComponent, "big.bin")

// MARK: - 9. Several downloads share one file cap

print("--- parallel downloads share the file slots")
nonisolated final class Tally: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0, highest = 0, order: [String] = []
    func enter() { lock.lock(); live += 1; highest = max(highest, live); lock.unlock() }
    func leave() { lock.lock(); live -= 1; lock.unlock() }
    func finish(_ name: String) { lock.lock(); order.append(name); lock.unlock() }
    var peak: Int { lock.lock(); defer { lock.unlock() }; return highest }
    var finished: [String] { lock.lock(); defer { lock.unlock() }; return order }
}
mediaDelay = 0.03
let finishes = Tally()
try await withThrowingTaskGroup(of: Void.self) { group in
    for index in 0..<4 {
        let destination = sandbox.appendingPathComponent("parallel-\(index)")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        group.addTask {
            let folder = try await service.download(
                DownloadRequest(driveLink: "x", itemID: "root", destinationURL: destination,
                                resourceKey: nil, resumeID: UUID())) { _ in }
            finishes.finish("folder")
            let files = descendants(of: folder, skipsHidden: true).filter { $0.pathExtension == "jpg" }
            guard files.count == expectedFiles - duplicateNameIDs.count, files.allSatisfy({
                (try? Data(contentsOf: $0)) == contents(for: $0.deletingPathExtension().lastPathComponent, size: fileSize)
            }) else { throw DriveDownloadError.invalidResponse }
        }
    }
    group.addTask {
        // Joins once the folders are already busy.
        try await Task.sleep(for: .seconds(1))
        _ = try await service.download(
            DownloadRequest(driveLink: "x", itemID: "solo", destinationURL: sandbox.appendingPathComponent("parallel-0"),
                            resourceKey: nil, resumeID: UUID())) { _ in }
        finishes.finish("solo")
    }
    try await group.waitForAll()
}
mediaDelay = 0
pass("four folders finish byte-identical side by side", finishes.finished.count == 5)
check("a single file is not stuck behind the folders", finishes.finished.first ?? "", "solo")
// Five shared slots, plus the first file each late joiner is always allowed.
pass("files in flight stay capped", (2...9).contains(mediaCounter.maxConcurrent), "peak \(mediaCounter.maxConcurrent)")

let one = TransferSlots(limit: 1, alwaysAdmitsFirst: false), conversions = Tally()
await withTaskGroup(of: Void.self) { group in
    for _ in 0..<6 {
        group.addTask {
            try? await one.run(owner: UUID()) {
                conversions.enter(); try await Task.sleep(for: .milliseconds(10)); conversions.leave()
            }
        }
    }
}
check("conversions run one at a time", conversions.peak, 1)

let holder = Task { try await one.run(owner: UUID()) { try await Task.sleep(for: .seconds(30)) } }
try await Task.sleep(for: .milliseconds(50))
let queued = Task { try await one.run(owner: UUID()) { conversions.finish("ran") } }
try await Task.sleep(for: .milliseconds(50))
queued.cancel()
let abandoned = await queued.result
holder.cancel()
_ = await holder.result
if case .failure(let error) = abandoned { pass("cancelling a waiting task ends it at once", error is CancellationError) }
else { pass("cancelling a waiting task ends it at once", false) }
try await one.run(owner: UUID()) { conversions.finish("next") }
check("a cancelled holder gives its slot back", conversions.finished, ["next"])

// MARK: - 10. Downloads that outlive their Google token

print("--- token renewal")
func freshFolder(_ name: String) throws -> URL {
    let url = sandbox.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
func timedService(_ office: TokenOffice) -> GoogleDriveDownloadService {
    GoogleDriveDownloadService(loginManager: StubLogin(tokens: [GoogleAccessToken(accountID: "account-1", token: office.current())],
                                                       renew: { _ in office.current() }),
                               urlSession: session, tokenRecheck: .milliseconds(50))
}
func timedRequest(_ id: String, _ folder: URL, _ resumeID: UUID = UUID()) -> DownloadRequest {
    DownloadRequest(driveLink: "x", itemID: id, destinationURL: folder, resourceKey: nil, accessAccountID: "account-1", resumeID: resumeID)
}
do {
    let office = TokenOffice(life: 0.8)
    tokenOffice = office; mediaDelay = 0.15; counter.reset()
    let folder = try await timedService(office).download(timedRequest("root", try freshFolder("timed-folder"))) { _ in }
    let files = descendants(of: folder, skipsHidden: true).filter { !$0.hasDirectoryPath }
    check("a folder outliving its token finishes", files.count, expectedFiles)
    pass("the token was renewed along the way", office.count >= 3, "\(office.count) tokens")
    check("no request went out with an expired token", counter.count("expired"), 0)
    mediaDelay = 0
}
do {
    // Building each 8 MB chunk keeps the stub busy, so a request can wait a while
    // before its token is looked at; the slack has to cover that.
    let office = TokenOffice(life: 1.2), began = Date()
    tokenOffice = office; counter.reset()
    let url = try await timedService(office).download(timedRequest(bigID, try freshFolder("timed-big"))) { _ in }
    pass("a large file outliving its token is byte-identical", try Data(contentsOf: url) == contents(for: bigID, size: bigDeclaredSize))
    let took = Date().timeIntervalSince(began)
    pass("large file outlived its first token", took > 1.2 && office.count >= 3, String(format: "%.1fs, %d tokens", took, office.count))
    check("large file never fell back to one slow stream", counter.count("media"), counter.count("range"))
}
tokenOffice = nil

let offline = GoogleDriveDownloadService(loginManager: StubLogin(renew: { _ in throw URLError(.notConnectedToInternet) }), urlSession: session)
do {
    _ = try await offline.download(timedRequest("solo", try freshFolder("timed-offline"))) { _ in }
    pass("being offline at renewal is a network error", false)
} catch { pass("being offline at renewal is a network error", (error as? URLError)?.code == .notConnectedToInternet, "\(error)") }

let gone = GoogleDriveDownloadService(loginManager: StubLogin(renew: { _ in throw CocoaError(.userCancelled) }), urlSession: session)
_ = try await gone.download(timedRequest("solo", try freshFolder("timed-gone"))) { _ in }
pass("a removed account falls back to one that can open the item", true)

// Real resume data from a real server, which replays the token it began with.
do {
    let server = try StaleServer()
    let port = try await server.start()
    var original = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/file")!)
    original.setValue("Bearer stale", forHTTPHeaderField: "Authorization")
    let task = URLSession.shared.downloadTask(with: original)
    task.resume()
    for _ in 0..<500 where task.countOfBytesReceived < 500_000 { try await Task.sleep(for: .milliseconds(10)) }
    let resumeData = await task.cancelByProducingResumeData()
    pass("the paused download can be resumed", resumeData != nil)
    let id = UUID()
    ResumeEnvelopeStore.save(ResumeEnvelope(fileName: "paused.jpg", data: resumeData ?? Data()), for: id)
    let url = try await service.download(timedRequest("paused", try freshFolder("timed-resume"), id)) { _ in }
    check("resuming replays the old token", server.resumedWith ?? "nothing", "Bearer stale")
    pass("a file paused past its token starts over and finishes", try Data(contentsOf: url) == contents(for: "paused", size: fileSize))
    pass("the stale resume data is gone", ResumeEnvelopeStore.load(for: id) == nil)
}

print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
// exit() does not unwind top-level defer blocks.
try? FileManager.default.removeItem(at: sandbox)
exit(failures == 0 ? 0 : 1)
