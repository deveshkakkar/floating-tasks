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
        sessionID = try tokenStore.load()?.sessionID
        state = sessionID == nil ? .signedOut : .signedIn
        return state
    }

    func signOut() throws {
        let refreshToken = try? tokenStore.load()?.refreshToken
        try tokenStore.clear()
        if let revoker, let refreshToken {
            Task { try? await revoker.revokeRefreshToken(refreshToken) }
        }
        sessionID = nil
        state = .signedOut
    }
}
