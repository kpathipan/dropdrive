import Foundation

/// Which queued downloads may not run side by side.
enum DownloadQueuePolicy {
    static let maxConcurrentDownloads = 5

    /// Both destinations must already be resolved by the caller.
    static func conflicts(_ a: QueueItem, in first: URL, _ b: QueueItem, in second: URL, speedLimited: Bool) -> Bool {
        // yt-dlp enforces the user's limit per process, so a video has to run alone to respect it.
        if speedLimited, a.analysis.isVideo == true || b.analysis.isVideo == true { return true }
        // Trimming re-encodes inside yt-dlp, outside the conversion slot.
        if a.clipSection != nil, b.clipSection != nil { return true }
        guard first.standardizedFileURL.path == second.standardizedFileURL.path else { return false }
        // Same-name downloads would share one final path and one partial file.
        return !names(a).isDisjoint(with: names(b)) || fills(first, a) || fills(second, b)
    }

    /// With and without extension: a typed name gets its extension only once the download starts.
    private static func names(_ item: QueueItem) -> Set<String> {
        let name = normalized(item.displayName)
        return [name, (name as NSString).deletingPathExtension]
    }

    /// A folder saved into a destination of the same name writes straight into it.
    private static func fills(_ destination: URL, _ item: QueueItem) -> Bool {
        item.analysis.type == .folder && normalized(item.displayName) == normalized(destination.lastPathComponent)
    }

    private static func normalized(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
            .lowercased().replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
    }
}
