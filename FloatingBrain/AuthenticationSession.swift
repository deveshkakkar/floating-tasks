import Foundation
import Security

extension AuthenticationStatus {
    static func restoreFailure(_ error: Error) -> AuthenticationStatus {
        if case KeychainTokenStoreError.unexpectedStatus(errSecInteractionNotAllowed) = error {
            return .restoring
        }
        return .storageError
    }
}

enum AuthenticationState: Equatable {
    case signedOut
    case signedIn
}

protocol SignInService {
    func signIn() async throws -> AuthTokens
}

struct UnconfiguredSignInService: SignInService {
    func signIn() async throws -> AuthTokens {
        throw CognitoOAuthError.invalidConfiguration
    }
}

protocol AuthenticationSession {
    var state: AuthenticationState { get }
    var sessionID: UUID? { get }
    func restore() throws -> AuthenticationState
    func signOut() throws
}

final class KeychainAuthenticationSession: AuthenticationSession {
    private(set) var sessionID: UUID?
    var revoker: (any CognitoTokenRevoking)?
    private let tokenStore: any TokenStore
    private(set) var state: AuthenticationState = .signedOut

    init(tokenStore: any TokenStore = KeychainTokenStore()) {
        self.tokenStore = tokenStore
    }

    @discardableResult
    func restore() throws -> AuthenticationState {
        let tokens = try tokenStore.load()
        sessionID = tokens?.sessionID
        if tokenStore is KeychainTokenStore, let tokens {
            WidgetAccess(sessionID: tokens.sessionID, token: tokens.accessToken).save()
        }
        state = sessionID == nil ? .signedOut : .signedIn
        return state
    }

    func signOut() throws {
        let refreshToken = try? tokenStore.load()?.refreshToken
        try tokenStore.clear()
        if let revoker, let refreshToken {
            Task {
                do { try await revoker.revokeRefreshToken(refreshToken) }
                catch { await SessionEvent.revocationFailed.record() }
            }
        }
        sessionID = nil
        state = .signedOut
    }
}

/// Device-local aggregate counts only. Never persist OAuth payloads, identifiers or error strings.
enum SessionEvent: String, CaseIterable {
    case keychainLocked, storageFailure, missingCredentials
    case refreshSucceeded, refreshRejected, refreshUnavailable, discardedRefresh
    case revocationFailed

    @MainActor func record(in defaults: UserDefaults = .standard) {
        let key = "session.events." + rawValue
        defaults.set(defaults.integer(forKey: key) + 1, forKey: key)
    }

    @MainActor static func summary(in defaults: UserDefaults = .standard) -> String {
        allCases.map { event in
            let count = defaults.integer(forKey: "session.events." + event.rawValue)
            return "\(event.rawValue)=\(count)"
        }.joined(separator: ", ")
    }
}
