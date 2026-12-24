import Foundation

// Stand-ins for the app-only dependencies DownloadService.swift refers to, so
// the real file can be compiled and exercised outside the app bundle.

struct GoogleAccount: Sendable { let userID: String; let name = ""; let email = "" }
struct GoogleAccountSnapshot: Sendable {
    let accounts: [GoogleAccount]
    let defaultAccountID: String?
    let reconnectAccountIDs: Set<String>
}
struct GoogleAccessToken: Sendable { let accountID: String; let token: String }
struct GoogleAccessTokenSet: Sendable { let hasAccounts: Bool; let tokens: [GoogleAccessToken] }

protocol LoginManaging: Sendable {
    func restoreSavedAccounts() async -> GoogleAccountSnapshot
    func refreshSavedAccounts() async -> GoogleAccountSnapshot
    func signIn() async throws -> GoogleAccountSnapshot
    func removeAccount(userID: String) -> GoogleAccountSnapshot
    func setDefaultAccount(userID: String) -> GoogleAccountSnapshot
    func validAccessToken(for accountID: String) async throws -> GoogleAccessToken
    func cachedAccessTokens(preferredAccountID: String?) async -> GoogleAccessTokenSet
}

struct StubLogin: LoginManaging {
    var tokens = [GoogleAccessToken(accountID: "account-1", token: "test-token")]
    var renew: (@Sendable (String) async throws -> String)?
    private var snapshot: GoogleAccountSnapshot {
        GoogleAccountSnapshot(
            accounts: tokens.map { GoogleAccount(userID: $0.accountID) },
            defaultAccountID: tokens.first?.accountID,
            reconnectAccountIDs: []
        )
    }
    func restoreSavedAccounts() async -> GoogleAccountSnapshot { snapshot }
    func refreshSavedAccounts() async -> GoogleAccountSnapshot { snapshot }
    func signIn() async throws -> GoogleAccountSnapshot { snapshot }
    func removeAccount(userID: String) -> GoogleAccountSnapshot { snapshot }
    func setDefaultAccount(userID: String) -> GoogleAccountSnapshot { snapshot }
    func validAccessToken(for accountID: String) async throws -> GoogleAccessToken {
        if let renew { return GoogleAccessToken(accountID: accountID, token: try await renew(accountID)) }
        guard let token = tokens.first(where: { $0.accountID == accountID }) else { throw CocoaError(.userCancelled) }
        return token
    }
    func cachedAccessTokens(preferredAccountID: String?) async -> GoogleAccessTokenSet {
        var ordered = tokens
        if let preferredAccountID, let index = ordered.firstIndex(where: { $0.accountID == preferredAccountID }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return GoogleAccessTokenSet(hasAccounts: !tokens.isEmpty, tokens: ordered)
    }
}

func tr(_ english: String, _ thai: String) -> String { english }

nonisolated final class BandwidthLimiter: @unchecked Sendable {
    static let shared = BandwidthLimiter()
    var isLimited: Bool { false }
    func throttle(bytes count: Int64) {}
}

// MARK: - Test-only seam
//
// The download path deliberately builds its own `URLSession(configuration:
// .ephemeral, delegate:)` per transfer, which `URLProtocol.registerClass` does
// not reach. Swizzling the ephemeral-configuration factory is how the harness
// gets its stub protocol in front of those internal sessions. Harness only —
// nothing in the app does this.
import ObjectiveC

enum EphemeralConfigPatch {
    nonisolated(unsafe) static var protocolClass: AnyClass?

    static func install() {
        let cls: AnyClass = URLSessionConfiguration.self
        let selector = Selector(("ephemeralSessionConfiguration"))
        guard let original = class_getClassMethod(cls, selector),
              let replacement = class_getClassMethod(cls, #selector(URLSessionConfiguration.harness_ephemeral)) else {
            fatalError("could not find ephemeralSessionConfiguration")
        }
        method_exchangeImplementations(original, replacement)
    }
}

extension URLSessionConfiguration {
    @objc class func harness_ephemeral() -> URLSessionConfiguration {
        // Swizzled: this call reaches the real implementation.
        let config = harness_ephemeral()
        if let stub = EphemeralConfigPatch.protocolClass {
            config.protocolClasses = [stub]
        }
        return config
    }
}

import Network

/// Serves the start of a file, then answers any resumed request with 401.
nonisolated final class StaleServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "stale-server")
    private var authorization: String?
    var resumedWith: String? { queue.sync { authorization } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, _, _ in
                let lines = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")
                func header(_ name: String) -> String? {
                    lines.first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
                }
                if header("range") != nil {
                    authorization = header("authorization")
                    connection.send(content: Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8), completion: .idempotent)
                } else {
                    let head = "HTTP/1.1 200 OK\r\nContent-Length: 5000000\r\nAccept-Ranges: bytes\r\nETag: \"v1\"\r\n\r\n"
                    connection.send(content: Data(head.utf8) + Data(count: 1_000_000), completion: .idempotent)
                }
            }
        }
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: listener.stateUpdateHandler = nil; continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error): listener.stateUpdateHandler = nil; continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }
}
