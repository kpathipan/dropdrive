import Foundation

// Drives the real queue (DropDriveViewModel) with a fake download engine whose
// transfers finish only when the test says so.

func check(_ name: String, _ condition: Bool) {
    guard condition else { print("FAIL \(name)"); exit(1) }
    print("PASS \(name)")
}

nonisolated final class FakeEngine: DownloadServicing, @unchecked Sendable {
    private let lock = NSLock()
    private var live: [String] = [], released: Set<String> = [], failures: [String: Error] = [:]
    private var names: [String: String] = [:], sizes: [String: Int64] = [:], highest = 0
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    var running: Set<String> { locked { Set(live) } }
    var peak: Int { locked { highest } }
    func release(_ ids: [String]) { locked { released.formUnion(ids) } }
    func fail(_ id: String, with error: Error) { locked { failures[id] = error } }
    func describe(_ id: String, name: String? = nil, size: Int64? = nil) { locked { names[id] = name; sizes[id] = size } }

    func analyzeLink(itemID: String, resourceKey: String?) async throws -> LinkAnalysisResult {
        .success(locked { DriveLinkAnalysis(
            itemID: itemID, name: names[itemID] ?? "\(itemID).mp4", type: .file, isPublic: true, requiresAuthentication: false,
            totalBytes: sizes[itemID] ?? 1000, fileCount: nil, ownerName: nil, categoryBreakdown: nil) })
    }
    func clearAnalysisCache() async {}
    func download(_ request: DownloadRequest, progress: @escaping @Sendable (DownloadProgress) -> Void) async throws -> URL {
        let id = request.itemID
        locked { live.append(id); highest = max(highest, live.count) }
        defer { locked { live.remove(at: live.firstIndex(of: id)!) } }
        progress(DownloadProgress(currentFileName: id, bytesDownloaded: 500, totalBytes: 1000, bytesPerSecond: 10))
        while !locked({ released.contains(id) }) {
            if let error = locked({ failures.removeValue(forKey: id) }) { throw error }
            try await Task.sleep(for: .milliseconds(5))
        }
        return request.destinationURL.appendingPathComponent(id)
    }
}

struct NoPanel: FolderSelectionServicing { func chooseDestinationFolder() async -> URL? { nil } }

let destination = FileManager.default.temporaryDirectory.appendingPathComponent("dd-queue-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

func makeQueue() -> (DropDriveViewModel, FakeEngine) {
    let engine = FakeEngine()
    let model = DropDriveViewModel(loginManager: LoginManager.shared, downloadService: engine, folderSelectionService: NoPanel())
    model.selectedDestinationURL = destination
    return (model, engine)
}
func add(_ ids: [String], to model: DropDriveViewModel) async {
    _ = await model.receiveExternalLinks(ids.map { "https://drive.google.com/file/d/\($0)/view" }, sourceLabel: "", notify: false)
}
func wait(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<2000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
    check(what, false)
}
func item(_ id: String, _ model: DropDriveViewModel) -> QueueItem { model.queue.first { $0.itemID == id }! }
func ids(_ range: ClosedRange<Int>) -> [String] { range.map { "clip-number-\($0)" } }

// 1. Five at once, refilled as slots free up.
do {
    let (model, engine) = makeQueue()
    await add(ids(1...3), to: model)
    await wait("three start") { engine.running.count == 3 }
    await add(ids(4...8), to: model)
    await wait("free slots fill while others run") { engine.running == Set(ids(1...5)) }
    check("links added mid-download use the free slots", model.queue.filter { $0.status == .downloading }.count == 5)
    await wait("progress arrives") { model.activeDownloads.values.allSatisfy { $0.totalBytes == 1000 } }
    check("header adds the transfers together", model.activeProgress?.bytesPerSecond == 50 && model.activeProgress?.activeDisplayPercentage == 50)

    let victim = item("clip-number-2", model).id
    model.cancelDownload(victim)
    await wait("next item takes the slot") { engine.running == Set(["1", "3", "4", "5", "6"].map { "clip-number-\($0)" }) }
    check("cancelling one row leaves the others running", item("clip-number-2", model).status == .cancelled)

    model.pauseDownload(item("clip-number-3", model).id)
    await wait("paused row frees its slot") { engine.running.contains("clip-number-7") && !engine.running.contains("clip-number-3") }
    check("pausing one row leaves the queue running", item("clip-number-3", model).status == .paused && !model.isQueuePaused)
    engine.release(["clip-number-1"])
    await wait("eighth starts") { engine.running.contains("clip-number-8") }
    check("a paused row is not restarted on its own", item("clip-number-3", model).status == .paused)
    model.resumeDownload(item("clip-number-3", model).id)
    check("a resumed row waits for a slot", item("clip-number-3", model).status == .ready)
    engine.release(ids(1...8))
    await wait("queue drains") { !model.isQueueProcessing }
    check("everything else completes", !model.queue.contains { ![.completed, .cancelled].contains($0.status) })
    check("never more than five at once", engine.peak == 5)
}

// 2. Pause all keeps every download resumable.
do {
    let (model, engine) = makeQueue()
    await add(ids(1...7), to: model)
    await wait("five start") { engine.running.count == 5 }
    let started = ids(1...5).map { item($0, model).id }
    model.pauseQueue()
    await wait("all stop") { !model.isQueueProcessing }
    check("pause all pauses every active download", ids(1...5).allSatisfy { item($0, model).status == .paused })
    check("pause all keeps resume data", ResumeEnvelopeStore.cleared.isDisjoint(with: started))
    check("pause all starts nothing new", engine.running.isEmpty && item("clip-number-6", model).status == .ready)
    model.resumeDownload(started[1])
    await wait("one row resumes") { engine.running == ["clip-number-2"] }
    check("resuming one row leaves the rest paused", item("clip-number-1", model).status == .paused && model.isQueuePaused)
    model.resumeQueue()
    await wait("resume all fills the slots") { engine.running.count == 5 }
    model.pauseQueue(); model.resumeQueue() // Before the tasks have unwound.
    engine.release(ids(1...7))
    await wait("resumed queue drains") { !model.isQueueProcessing }
    check("pausing and resuming at once loses nothing", model.queue.allSatisfy { $0.status == .completed })
}

// Resuming the only paused row must not leave the queue paused behind it.
do {
    let (model, engine) = makeQueue()
    await add(["clip-number-1"], to: model)
    await wait("it starts") { engine.running.count == 1 }
    model.pauseQueue()
    await wait("it pauses") { item("clip-number-1", model).status == .paused }
    model.resumeDownload(item("clip-number-1", model).id)
    await add(["clip-number-2"], to: model)
    await wait("a new link starts beside it") { engine.running.count == 2 }
    engine.release(ids(1...2))
    await wait("both finish") { !model.isQueueProcessing }
    await add(["clip-number-3"], to: model)
    await wait("a later link starts") { engine.running == ["clip-number-3"] }
    model.pauseQueue()
    await wait("it pauses again") { !model.isQueueProcessing }
    model.removeQueueItem(item("clip-number-3", model).id)
    check("the queue is not left paused with nothing to resume", !model.isQueuePaused)
}

// 3. Same-name files never share a partial file.
do {
    let (model, engine) = makeQueue()
    engine.describe("same-name-a", name: "Final.mp4"); engine.describe("same-name-b", name: "final.MP4")
    await add(["same-name-a", "same-name-b", "clip-number-1"], to: model)
    await wait("others go ahead") { engine.running.count == 2 }
    check("same-name downloads take turns", engine.running == ["same-name-a", "clip-number-1"])
    // "Clip 1" is a name prefix of the "Clip 10" that is still downloading.
    let keep = destination.appendingPathComponent("clip-number-1.mp4.dddownload")
    engine.describe("clip-prefix", name: "clip")
    await add(["clip-prefix"], to: model)
    await wait("prefix starts") { engine.running.contains("clip-prefix") }
    try Data([1]).write(to: keep)
    model.cancelDownload(item("clip-prefix", model).id)
    await wait("prefix stops") { item("clip-prefix", model).status == .cancelled }
    check("cancelling keeps another download's partial file", FileManager.default.fileExists(atPath: keep.path))
    engine.release(["same-name-a", "same-name-b", "clip-number-1"])
    await wait("same names drain") { !model.isQueueProcessing }
    check("the second same-name file follows", item("same-name-b", model).status == .completed)
}

// 4. Slots come back after every kind of failure.
do {
    let (model, engine) = makeQueue()
    guard case .available(let free) = DestinationCapacity.inspect(destination) else { fatalError("no capacity") }
    engine.describe("half-disk-a", size: free * 6 / 10); engine.describe("half-disk-b", size: free * 6 / 10)
    engine.describe("too-big", size: free * 2)
    await add(["clip-number-1", "too-big", "clip-number-2"], to: model)
    await wait("small ones run") { engine.running == ["clip-number-1", "clip-number-2"] }
    check("an item that lacks space waits while others run", item("too-big", model).status == .ready)
    engine.fail("clip-number-1", with: CocoaError(.fileReadUnknown))
    engine.release(["clip-number-2"])
    await wait("slots return") { !model.isQueueProcessing }
    check("a failure frees its slot", item("clip-number-1", model).status == .failed)
    check("an item that can never fit fails", item("too-big", model).status == .failed)

    await add(["clip-number-3"], to: model)
    await wait("flaky starts") { engine.running == ["clip-number-3"] }
    engine.fail("clip-number-3", with: URLError(.networkConnectionLost))
    await wait("backoff") { item("clip-number-3", model).status == .waiting }
    check("a retry keeps its slot", model.activeDownloads.count == 1)
    await add(["clip-number-4"], to: model)
    await wait("others continue") { engine.running == ["clip-number-4"] }
    model.removeQueueItem(item("clip-number-3", model).id)
    await wait("waiting item cancels") { item("clip-number-3", model).status == .cancelled }
    engine.fail("clip-number-4", with: URLError(.networkConnectionLost))
    await wait("second backoff") { item("clip-number-4", model).status == .waiting }
    try FileManager.default.removeItem(at: destination)
    await wait("retry finds no destination") { !model.isQueueProcessing }
    check("a destination lost during a retry frees the slot", item("clip-number-4", model).status == .waiting
        && item("clip-number-4", model).attentionKind == .destination)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
}

// 5. Rules that need no queue.
do {
    func video(_ name: String, clip: String? = nil) -> QueueItem {
        QueueItem(driveLink: "x", analysis: DriveLinkAnalysis(itemID: name, name: name, type: .file, isPublic: true,
            requiresAuthentication: false, totalBytes: nil, fileCount: nil, ownerName: nil, categoryBreakdown: nil, isVideo: true), clipSection: clip)
    }
    let folder = QueueItem(driveLink: "x", analysis: DriveLinkAnalysis(itemID: "f", name: "Raw", type: .folder, isPublic: true,
        requiresAuthentication: false, totalBytes: nil, fileCount: nil, ownerName: nil, categoryBreakdown: nil))
    let here = destination, there = destination.appendingPathComponent("Raw")
    func conflict(_ a: QueueItem, _ b: QueueItem, _ second: URL? = nil, limited: Bool = false) -> Bool {
        DownloadQueuePolicy.conflicts(a, in: second ?? here, b, in: second ?? here, speedLimited: limited)
    }
    check("a numbered copy waits for its original", conflict(video("A.mp4"), video("A (1).mp4")))
    let long = String(repeating: "ที่", count: 30)
    check("titles that only differ past the filename limit take turns", conflict(video(long + "หนึ่ง"), video(long + "สอง")))
    check("different names run together", !conflict(video("Clip 1"), video("Clip 10")))
    check("same name in another folder runs together", !DownloadQueuePolicy.conflicts(video("A"), in: here, video("A"), in: there, speedLimited: false))
    check("a speed limit keeps videos apart", conflict(video("A"), video("B"), limited: true))
    check("trimmed clips take turns", conflict(video("A", clip: "0-5"), video("B", clip: "0-5")))
    check("a folder filling its destination runs alone there", conflict(folder, video("A"), there) && !conflict(folder, video("A")))
}

// 6. A cancelled video cleans up after itself only.
do {
    let mine = destination.appendingPathComponent("Clip 1.mp4.part"), other = destination.appendingPathComponent("Clip 10.mp4.part")
    try Data([1]).write(to: mine); try Data([1]).write(to: other)
    VideoDownloadService.cleanupPartials(title: "Clip 1", in: destination, keeping: ["Clip 10"])
    check("a cancelled video keeps another video's partial file",
          !FileManager.default.fileExists(atPath: mine.path) && FileManager.default.fileExists(atPath: other.path))
}

try? FileManager.default.removeItem(at: destination)
print("ALL DOWNLOAD QUEUE CHECKS PASS")
exit(0)
