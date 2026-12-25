import Foundation

struct CognitoTokenRequestBuilder {
    let configuration: CognitoConfiguration

    func buildAuthorizationCodeRequest(code: String, verifier: String) throws -> URLRequest {
        guard !code.isEmpty, !verifier.isEmpty else {
            throw CognitoTokenClientError.invalidResponse
        }

        var request = URLRequest(url: configuration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([
            ("grant_type", "authorization_code"),
            ("client_id", configuration.clientID),
            ("code", code),
            ("redirect_uri", configuration.redirectURI),
            ("code_verifier", verifier)
        ]).data(using: .utf8)
        return request
    }

    func buildRefreshTokenRequest(refreshToken: String) throws -> URLRequest {
        guard !refreshToken.isEmpty else { throw CognitoTokenClientError.invalidResponse }

        var request = URLRequest(url: configuration.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([
            ("grant_type", "refresh_token"),
            ("client_id", configuration.clientID),
            ("refresh_token", refreshToken)
        ]).data(using: .utf8)
        return request
    }

    func buildRevokeTokenRequest(refreshToken: String) throws -> URLRequest {
        guard !refreshToken.isEmpty else { throw CognitoTokenClientError.invalidResponse }
        var request = URLRequest(url: configuration.revocationEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formEncoded([
            ("token", refreshToken),
            ("client_id", configuration.clientID)
        ]).data(using: .utf8)
        return request
    }

    private func formEncoded(_ values: [(String, String)]) -> String {
        values.map { "\($0.0.urlFormEncoded)=\($0.1.urlFormEncoded)" }.joined(separator: "&")
    }
}

enum CognitoTokenClientError: LocalizedError, Equatable {
    case invalidResponse
    case serverError(statusCode: Int)
    case invalidGrant
    case staleRefresh
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            "Cognito returned an invalid token response."
        case let .serverError(statusCode):
            "Cognito sign-in failed with status \(statusCode)."
        case .invalidGrant:
            "Your session expired. Sign in again to reconnect."
        case .staleRefresh:
            "The saved session changed before it could be refreshed."
        case let .transport(message):
            message
        }
    }
}

struct CognitoTokenClient {
    let configuration: CognitoConfiguration
    let tokenStore: any TokenStore
    let session: URLSession

    init(configuration: CognitoConfiguration, tokenStore: any TokenStore, session: URLSession = .shared) {
        self.configuration = configuration
        self.tokenStore = tokenStore
        self.session = session
    }

    func exchangeAuthorizationCode(code: String, verifier: String) async throws -> AuthTokens {
        let request = try CognitoTokenRequestBuilder(configuration: configuration).buildAuthorizationCodeRequest(code: code, verifier: verifier)

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw CognitoTokenClientError.invalidResponse
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                if httpResponse.statusCode == 400,
                   let payload = try? JSONDecoder().decode(CognitoErrorResponse.self, from: data),
                   payload.error == "invalid_grant" {
                    throw CognitoTokenClientError.invalidGrant
                }
                throw CognitoTokenClientError.serverError(statusCode: httpResponse.statusCode)
            }

            let tokenResponse = try JSONDecoder().decode(CognitoTokenResponse.self, from: data)
            let tokens = try AuthTokens(accessToken: tokenResponse.accessToken, refreshToken: tokenResponse.refreshToken)
            try tokenStore.save(tokens)
            return tokens
        } catch let error as CognitoTokenClientError {
            throw error
        } catch let error as KeychainTokenStoreError {
            throw error
        } catch {
            throw CognitoTokenClientError.transport(error.localizedDescription)
        }
    }

    func refreshAccessToken(using refreshToken: String) async throws -> AuthTokens {
        let request = try CognitoTokenRequestBuilder(configuration: configuration).buildRefreshTokenRequest(refreshToken: refreshToken)

        do {
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw CognitoTokenClientError.invalidResponse
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                if httpResponse.statusCode == 400,
                   let payload = try? JSONDecoder().decode(CognitoErrorResponse.self, from: data),
                   payload.error == "invalid_grant" {
                    throw CognitoTokenClientError.invalidGrant
                }
                throw CognitoTokenClientError.serverError(statusCode: httpResponse.statusCode)
            }

            let tokenResponse = try JSONDecoder().decode(CognitoTokenResponse.self, from: data)
            return try await MainActor.run {
                let currentTokens = try tokenStore.load()
                guard let currentTokens, currentTokens.refreshToken == refreshToken else {
                    throw CognitoTokenClientError.staleRefresh
                }
                let tokens = try AuthTokens(
                    accessToken: tokenResponse.accessToken,
                    refreshToken: tokenResponse.refreshToken ?? refreshToken,
                    sessionID: currentTokens.sessionID
                )
                try tokenStore.save(tokens)
                return tokens
            }
        } catch let error as CognitoTokenClientError {
            throw error
        } catch let error as KeychainTokenStoreError {
            throw error
        } catch {
            throw CognitoTokenClientError.transport(error.localizedDescription)
        }
    }

    func revokeRefreshToken(_ refreshToken: String) async throws {
        let request = try CognitoTokenRequestBuilder(configuration: configuration).buildRevokeTokenRequest(refreshToken: refreshToken)
        let (_, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else { throw CognitoTokenClientError.invalidResponse }
        guard (200...299).contains(httpResponse.statusCode) else {
            throw CognitoTokenClientError.serverError(statusCode: httpResponse.statusCode)
        }
    }
}

protocol CognitoTokenRefreshing {
    func refreshAccessToken(using refreshToken: String) async throws -> AuthTokens
}

protocol CognitoTokenRevoking {
    func revokeRefreshToken(_ refreshToken: String) async throws
}

extension CognitoTokenClient: CognitoTokenRefreshing {}
extension CognitoTokenClient: CognitoTokenRevoking {}

actor CognitoRefreshCoordinator {
    private let refresher: any CognitoTokenRefreshing
    private var inFlight: Task<AuthTokens, Error>?
    private var inFlightRefreshToken: String?

    init(refresher: any CognitoTokenRefreshing) { self.refresher = refresher }

    func refresh(using refreshToken: String) async throws -> AuthTokens {
        if let inFlight, inFlightRefreshToken == refreshToken { return try await inFlight.value }
        let refresher = self.refresher
        let task = Task {
            do {
                let tokens = try await refresher.refreshAccessToken(using: refreshToken)
                await SessionEvent.refreshSucceeded.record()
                return tokens
            } catch {
                let event: SessionEvent
                switch error {
                case CognitoTokenClientError.invalidGrant: event = .refreshRejected
                case CognitoTokenClientError.staleRefresh: event = .discardedRefresh
                default: event = .refreshUnavailable
                }
                await event.record()
                throw error
            }
        }
        inFlight = task
        inFlightRefreshToken = refreshToken
        defer {
            if inFlightRefreshToken == refreshToken {
                inFlight = nil
                inFlightRefreshToken = nil
            }
        }
        return try await task.value
    }
}

private struct CognitoTokenResponse: Decodable {
    let accessToken: String
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
    }
}

private struct CognitoErrorResponse: Decodable {
    let error: String
}

private extension String {
    var urlFormEncoded: String {
        addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&="))) ?? self
    }
}
