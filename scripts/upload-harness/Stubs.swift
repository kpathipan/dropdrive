import Foundation

@MainActor final class LoginManager {
    static let shared = LoginManager()
    func uploadAccessToken(accountID: String, forceRefresh: Bool = false) async throws -> GoogleAccessToken {
        fatalError("Offline upload tests must inject fixture tokens; no real credentials are read.")
    }
    func uploadAccountID(preferred: String?) throws -> String { preferred! }
    func authorizeUploads(accountID: String?) async throws -> String { fatalError("Not used offline.") }
}

// UploadCoordinator's UI collaborators; the offline tests never call them.
@MainActor final class DropDriveViewModel {
    static let shared = DropDriveViewModel()
    func restoreLogin() {}
}
@MainActor final class StatusItemController {
    static let current: StatusItemController? = nil
    func hidePopoverForExternalPanel() -> Bool { false }
    func restorePopoverAfterExternalPanel(if restore: Bool) {}
}
func tr(_ english: String, _ thai: String) -> String { english }
