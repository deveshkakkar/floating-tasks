import XCTest
@testable import FloatingBrain

final class CognitoTokenClientTests: XCTestCase {
    func testAuthorizationCodeRequestUsesPKCEAndNoClientSecret() throws {
        let configuration = try CognitoConfiguration(
            authorizationEndpoint: URL(string: "https://example.com/authorize")!,
            tokenEndpoint: URL(string: "https://example.com/token")!,
            clientID: "public-client",
            redirectURI: "floatingbrain://oauth/callback"
        )

        let request = try CognitoTokenRequestBuilder(configuration: configuration).buildAuthorizationCodeRequest(code: "code value", verifier: "verifier")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertTrue(body.contains("grant_type=authorization_code"))
        XCTAssertTrue(body.contains("client_id=public-client"))
        XCTAssertTrue(body.contains("code=code%20value"))
        XCTAssertTrue(body.contains("code_verifier=verifier"))
        XCTAssertFalse(body.contains("client_secret"))
    }

    func testEmptyAuthorizationCodeIsRejected() throws {
        let configuration = try CognitoConfiguration(
            authorizationEndpoint: URL(string: "https://example.com/authorize")!,
            tokenEndpoint: URL(string: "https://example.com/token")!,
            clientID: "public-client",
            redirectURI: "floatingbrain://oauth/callback"
        )

        XCTAssertThrowsError(try CognitoTokenRequestBuilder(configuration: configuration).buildAuthorizationCodeRequest(code: "", verifier: "verifier")) { error in
            XCTAssertEqual(error as? CognitoTokenClientError, .invalidResponse)
        }
    }
}

private actor RefreshSpy: CognitoTokenRefreshing {
    private(set) var requests = 0
    func refreshAccessToken(using refreshToken: String) async throws -> AuthTokens {
        requests += 1
        try await Task.sleep(nanoseconds: 50_000_000)
        return try AuthTokens(accessToken: "new", refreshToken: refreshToken)
    }
}

extension CognitoTokenClientTests {
    func testConcurrentRefreshSharesOneResult() async throws {
        let spy = RefreshSpy()
        let coordinator = CognitoRefreshCoordinator(refresher: spy)
        async let a = coordinator.refresh(using: "same")
        async let b = coordinator.refresh(using: "same")
        let (first, second) = try await (a, b)
        XCTAssertEqual(first, second)
        let requests = await spy.requests
        XCTAssertEqual(requests, 1)
    }

    func testRevokeUsesPublicClientAndFormEncodedToken() throws {
        let configuration = try CognitoConfiguration(
            authorizationEndpoint: URL(string: "https://example.com/oauth2/authorize")!,
            tokenEndpoint: URL(string: "https://example.com/oauth2/token")!,
            clientID: "public-client", redirectURI: "floatingbrain://oauth/callback")
        let request = try CognitoTokenRequestBuilder(configuration: configuration)
            .buildRevokeTokenRequest(refreshToken: "one+two&three")
        XCTAssertEqual(request.url?.path, "/oauth2/revoke")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(String(decoding: request.httpBody ?? Data(), as: UTF8.self),
                       "token=one%2Btwo%26three&client_id=public-client")
    }
}
