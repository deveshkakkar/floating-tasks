import XCTest
@testable import FloatingBrain

final class KeychainTokenStoreTests: XCTestCase {
    func testOnlyLockedKeychainSuggestsUnlocking() {
        XCTAssertEqual(AuthenticationStatus.restoreFailure(KeychainTokenStoreError.unexpectedStatus(-25308)), .restoring)
        XCTAssertEqual(AuthenticationStatus.restoreFailure(KeychainTokenStoreError.unexpectedStatus(-34018)), .storageError)
    }

    func testEmptyAccessTokensAreRejected() {
        XCTAssertThrowsError(try AuthTokens(accessToken: "")) { error in
            XCTAssertEqual(error as? KeychainTokenStoreError, .invalidToken)
        }
    }

    func testAuthenticationRestoresSignedOutWhenStoreIsEmpty() throws {
        let store = InMemoryTokenStore()
        let session = KeychainAuthenticationSession(tokenStore: store)

        XCTAssertEqual(try session.restore(), .signedOut)
        XCTAssertEqual(session.state, .signedOut)
    }

    func testAuthenticationSignsOutAndClearsStoredTokens() throws {
        let store = InMemoryTokenStore()
        try store.save(AuthTokens(accessToken: "access", refreshToken: "refresh"))
        let session = KeychainAuthenticationSession(tokenStore: store)

        XCTAssertEqual(try session.restore(), .signedIn)
        try session.signOut()

        XCTAssertEqual(session.state, .signedOut)
        XCTAssertNil(store.load())
    }
}

private final class InMemoryTokenStore: TokenStore {
    private var tokens: AuthTokens?

    func save(_ tokens: AuthTokens) { self.tokens = tokens }
    func load() -> AuthTokens? { tokens }
    func clear() { tokens = nil }
}

private final class RefreshReply: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"access_token":"late"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension KeychainTokenStoreTests {
    @MainActor func testLateRefreshCannotRestoreSignedOutOrReplacedAccount() async throws {
        let store = InMemoryTokenStore()
        let config = try CognitoConfiguration(authorizationEndpoint: URL(string: "https://example.invalid/authorize")!,
                                              tokenEndpoint: URL(string: "https://example.invalid/token")!,
                                              clientID: "test", redirectURI: "floatingbrain://oauth/callback")
        let transport = URLSessionConfiguration.ephemeral
        transport.protocolClasses = [RefreshReply.self]
        let client = CognitoTokenClient(configuration: config, tokenStore: store, session: URLSession(configuration: transport))
        for replacement in [nil, try AuthTokens(accessToken: "other", refreshToken: "new")] {
            store.clear()
            if let replacement { store.save(replacement) }
            do {
                _ = try await client.refreshAccessToken(using: "old")
                XCTFail("Late refresh wrote to a different session")
            } catch {
                XCTAssertEqual(error as? CognitoTokenClientError, .staleRefresh)
            }
            XCTAssertEqual(store.load(), replacement)
        }
    }

    @MainActor func testDiagnosticsPersistOnlyFixedReasonCounts() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        SessionEvent.refreshRejected.record(in: defaults)
        SessionEvent.refreshRejected.record(in: defaults)
        XCTAssertEqual(defaults.persistentDomain(forName: suite) as? [String: Int], ["session.events.refreshRejected": 2])
        XCTAssertTrue(SessionEvent.summary(in: defaults).contains("refreshRejected=2"))
    }
}
