import Foundation

// Stand-ins for everything the queue touches outside itself. The real stores
// would write to the user's saved queue, history and preferences.

func tr(_ english: String, _ thai: String) -> String { english }

protocol LoginManaging: Sendable {
    func restoreSavedAccounts() async -> GoogleAccountSnapshot
    func refreshSavedAccounts() async -> GoogleAccountSnapshot
    func signIn() async throws -> GoogleAccountSnapshot
    func removeAccount(userID: String) -> GoogleAccountSnapshot
    func setDefaultAccount(userID: String) -> GoogleAccountSnapshot
    func validAccessToken(for accountID: String?) async throws -> GoogleAccessToken
    func cachedAccessTokens(preferredAccountID: String?) async -> GoogleAccessTokenSet
}
/// Never consulted: the fake engine needs no account.
final class LoginManager: LoginManaging {
    static let shared = LoginManager()
    func restoreSavedAccounts() async -> GoogleAccountSnapshot { fatalError() }
    func refreshSavedAccounts() async -> GoogleAccountSnapshot { fatalError() }
    func signIn() async throws -> GoogleAccountSnapshot { fatalError() }
    func removeAccount(userID: String) -> GoogleAccountSnapshot { fatalError() }
    func setDefaultAccount(userID: String) -> GoogleAccountSnapshot { fatalError() }
    func validAccessToken(for accountID: String?) async throws -> GoogleAccessToken { fatalError() }
    func cachedAccessTokens(preferredAccountID: String?) async -> GoogleAccessTokenSet { fatalError() }
}
enum QueueStore {
    static func save(_ items: [QueueItem]) {}
    static func load() -> [QueueItem]? { nil }
    static func clear() {}
}
nonisolated struct ResumeEnvelope: Codable { let fileName: String; let data: Data }
nonisolated enum ResumeEnvelopeStore {
    nonisolated(unsafe) static var cleared: Set<UUID> = []
    static func save(_ envelope: ResumeEnvelope, for id: UUID) {}
    static func load(for id: UUID) -> ResumeEnvelope? { nil }
    static func clear(for id: UUID) { cleared.insert(id) }
}
@MainActor final class DownloadHistoryStore {
    static let shared = DownloadHistoryStore()
    func hasCompleted(itemID: String) -> Bool { false }
    func record(_ item: DownloadHistoryItem) {}
    var items: [DownloadHistoryItem] { [] }
}
@MainActor final class PreferencesStore {
    static let shared = PreferencesStore()
    var bandwidthLimitBytesPerSecond: Double?
    var preferCompatibleVideo = false
    var openFinderWhenComplete = false
    var playNotificationSound = false
    var defaultDownloadFolderURL: URL?
}
enum DestinationStore {
    static func restore() -> URL? { nil }
    static func save(_ url: URL) {}
    static func category(for analysis: DriveLinkAnalysis) -> DriveLinkAnalysis.FolderItem.Category? { nil }
    static func destinationRule(forLink link: String) -> URL? { nil }
    static func destinationRule(forCategory category: DriveLinkAnalysis.FolderItem.Category) -> URL? { nil }
}
@MainActor final class DriveFolderSnapshotStore {
    static let shared = DriveFolderSnapshotStore()
    func recordCompletedFolder(_ analysis: DriveLinkAnalysis, selectedIDs: Set<String>?) {}
}
@MainActor final class MediaCollectionSnapshotStore {
    static let shared = MediaCollectionSnapshotStore()
    func recordCompleted(collectionID: String, items: [DriveLinkAnalysis.MediaItem], selectedIndexes: Set<Int>?) {}
}
@MainActor final class FileStatusCache {
    static let shared = FileStatusCache()
    func invalidate() {}
}
@MainActor final class AutomationBridge {
    static let shared = AutomationBridge()
    func update(_ item: QueueItem) {}
    func userRemoved(_ id: UUID) {}
}
@MainActor final class UploadCoordinator {
    static let shared = UploadCoordinator()
    var hasActiveJobs: Bool { false }
}
enum NotificationService {
    static func notify(title: String, body: String) {}
    static func notifyDownloadComplete(name: String, folderURL: URL, playSound: Bool) {}
    static func notifyAttention(itemID: UUID, name: String, kind: QueueItem.AttentionKind) {}
    static func clearAttention(itemID: UUID) {}
}
enum SystemAlert {
    static func inform(title: String, message: String, confirmTitle: String, secondaryTitle: String? = nil) -> Bool { false }
    static func confirmChoice(title: String, message: String, confirmTitle: String, cancelTitle: String) -> Bool? { nil }
}
@MainActor final class StatusItemController {
    static let current: StatusItemController? = nil
    func hidePopoverForExternalPanel() -> Bool { false }
    func restorePopoverAfterExternalPanel(if restore: Bool) {}
}
