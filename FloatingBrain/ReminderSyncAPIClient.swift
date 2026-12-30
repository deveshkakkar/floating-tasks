import Foundation

struct ReminderSyncAPIRequestBuilder {
    let baseURL: URL

    func build(
        reminders: [SyncReminder],
        listName: String,
        accessToken: String,
        syncID: UUID = UUID(),
        generatedAt: Date = Date()
    ) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/sync")
        let activeReminders = reminders.filter { !$0.completed }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try SyncPayloadEncoder().encode(
            ReminderSyncRequest(
                syncID: syncID,
                generatedAt: generatedAt,
                listName: listName,
                items: activeReminders,
                completedItems: reminders.filter(\.completed)
            )
        )
        return request
    }

    func buildActiveRequest(accessToken: String, limit: Int = 25, cursor: String? = nil, allTasks: Bool = false) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/active")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        var queryItems = [URLQueryItem(name: "limit", value: String(min(max(limit, 1), allTasks ? 500 : 50)))]
        if allTasks {
            queryItems.append(URLQueryItem(name: "view", value: "allTasks"))
        }
        if let cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }
        components?.queryItems = queryItems
        guard let url = components?.url else { throw ReminderSyncAPIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    func buildArchivedRequest(accessToken: String) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/archived")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    func buildRestoreRequest(externalID: String, accessToken: String) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/restore")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["externalId": externalID])
        return request
    }

    func buildCompleteRequest(externalID: String, accessToken: String) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/complete")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(["externalId": externalID])
        return request
    }

    func buildDailyRequest(accessToken: String) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/reminders/daily")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        return request
    }

    func buildCaptureRequest(tasks: [CapturedTask], accessToken: String) throws -> URLRequest {
        guard !accessToken.isEmpty else { throw ReminderSyncAPIError.missingAccessToken }
        let endpoint = baseURL.appendingPathComponent("v1/items/capture")
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        request.httpBody = try encoder.encode(CaptureRequest(items: tasks))
        return request
    }
}

private struct CaptureRequest: Encodable {
    let items: [CapturedTask]
}

enum ReminderSyncAPIError: LocalizedError, Equatable {
    case missingAccessToken
    case completeInAppleReminders
    case invalidResponse
    case serverError(statusCode: Int)
    case transport(String)

    var isRetryable: Bool {
        switch self {
        case .invalidResponse, .transport:
            true
        case let .serverError(statusCode):
            statusCode == 408 || statusCode == 409 || statusCode == 429 || (500...599).contains(statusCode)
        case .missingAccessToken, .completeInAppleReminders:
            false
        }
    }

    var errorDescription: String? {
        switch self {
        case .completeInAppleReminders:
            "Complete this task in Apple Reminders."
        case .missingAccessToken:
            "Sign in before syncing."
        case .invalidResponse:
            "The sync service returned an invalid response."
        case let .serverError(statusCode):
            statusCode == 409
                ? "Sync conflicted with another request. Trying again should resolve it."
                : "Sync failed with status \(statusCode)."
        case let .transport(message):
            message
        }
    }
}

struct SyncRetryPolicy: Equatable {
    let maxAttempts: Int
    let baseDelayNanoseconds: UInt64

    init(maxAttempts: Int = 3, baseDelayNanoseconds: UInt64 = 500_000_000) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelayNanoseconds = baseDelayNanoseconds
    }

    func delay(forRetryNumber retryNumber: Int) -> UInt64 {
        baseDelayNanoseconds * UInt64(max(0, retryNumber - 1))
    }
}

struct ReminderSyncAPIClient: ReminderSyncService {
    let baseURL: URL
    let tokenStore: any TokenStore
    let refreshCoordinator: CognitoRefreshCoordinator?
    let session: URLSession
    let retryPolicy: SyncRetryPolicy

    init(baseURL: URL, tokenStore: any TokenStore, tokenRefresher: (any CognitoTokenRefreshing)? = nil, session: URLSession = .shared, retryPolicy: SyncRetryPolicy = SyncRetryPolicy()) {
        self.baseURL = baseURL
        self.tokenStore = tokenStore
        self.refreshCoordinator = tokenRefresher.map(CognitoRefreshCoordinator.init)
        self.session = session
        self.retryPolicy = retryPolicy
    }

    func sync(reminders: [SyncReminder], listName: String) async -> SyncResult {
        await sendSnapshot(reminders: reminders, listName: listName) { request in
            try await session.data(for: request).1
        }
    }

    func sendSnapshot(
        reminders: [SyncReminder],
        listName: String,
        send: (URLRequest) async throws -> URLResponse
    ) async -> SyncResult {
        do {
            guard let tokens = try tokenStore.load() else {
                throw ReminderSyncAPIError.missingAccessToken
            }
            // A lost response may follow a committed sync. Reuse the exact payload
            // so retries cannot count as new omissions during reconciliation.
            var request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).build(
                reminders: reminders, listName: listName, accessToken: tokens.accessToken
            )
            var didRefreshToken = false
            for attempt in 1...retryPolicy.maxAttempts {
                do {
                    let response = try await send(request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw ReminderSyncAPIError.invalidResponse
                    }
                    guard (200...299).contains(httpResponse.statusCode) else {
                        throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode)
                    }
                    return .succeeded(date: Date())
                } catch let error as ReminderSyncAPIError {
                    if case .serverError(401) = error,
                       !didRefreshToken,
                       let refreshToken = tokens.refreshToken,
                       let refreshCoordinator {
                        let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                        request.setValue("Bearer \(refreshedTokens.accessToken)", forHTTPHeaderField: "Authorization")
                        didRefreshToken = true
                        continue
                    }
                    // The server rejects stale or conflicting snapshots until the client reads fresh data.
                    if case .serverError(409) = error { throw error }
                    guard error.isRetryable, attempt < retryPolicy.maxAttempts else { throw error }
                    try? await Task.sleep(nanoseconds: retryPolicy.delay(forRetryNumber: attempt))
                } catch {
                    guard attempt < retryPolicy.maxAttempts else {
                        throw ReminderSyncAPIError.transport(error.localizedDescription)
                    }
                    try? await Task.sleep(nanoseconds: retryPolicy.delay(forRetryNumber: attempt))
                }
            }
            throw ReminderSyncAPIError.invalidResponse
        } catch let error as ReminderSyncAPIError {
            return .failed(message: error.localizedDescription)
        } catch {
            return .failed(message: error.localizedDescription)
        }
    }

    func fetchDailyReminders() async throws -> [SyncReminder] {
        try await fetchDailySelection().items.sorted { $0.slot < $1.slot }.map { $0.reminder }
    }

    func checkBackend() async -> BackendDiagnostics {
        let startedAt = Date()
        do {
            let selection = try await fetchDailySelection()
            return BackendDiagnostics(
                state: .configured,
                message: "Authenticated API responded successfully.",
                checkedAt: Date(),
                latencyMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000),
                selectionDate: selection.date,
                selectionTaskCount: selection.items.count
            )
        } catch let error as ReminderSyncAPIError {
            let state: BackendDiagnostics.State
            switch error {
            case .missingAccessToken:
                state = .unauthenticated
            case .serverError(401):
                state = .unauthenticated
            case .invalidResponse:
                state = .invalidResponse
            default:
                state = .unavailable
            }
            return BackendDiagnostics(
                state: state,
                message: error.localizedDescription,
                checkedAt: Date(),
                latencyMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000),
                selectionDate: nil,
                selectionTaskCount: nil
            )
        } catch {
            return BackendDiagnostics(
                state: .unavailable,
                message: error.localizedDescription,
                checkedAt: Date(),
                latencyMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000),
                selectionDate: nil,
                selectionTaskCount: nil
            )
        }
    }

    func fetchDailySelection() async throws -> DailySelectionResponse {
        guard let tokens = try tokenStore.load() else {
            throw ReminderSyncAPIError.missingAccessToken
        }

        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildDailyRequest(accessToken: accessToken)
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ReminderSyncAPIError.invalidResponse
            }
            if httpResponse.statusCode == 401,
               !didRefreshToken,
               let refreshToken = tokens.refreshToken,
               let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode)
            }

            let decoder = JSONDecoder.reminderResponse()
            return try decoder.decode(DailySelectionResponse.self, from: data)
        }
    }

    func fetchActiveRemindersPage(limit: Int, cursor: String?, allTasks: Bool) async throws -> ReminderPage {
        guard let tokens = try tokenStore.load() else {
            throw ReminderSyncAPIError.missingAccessToken
        }

        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildActiveRequest(
                accessToken: accessToken,
                limit: limit,
                cursor: cursor,
                allTasks: allTasks
            )
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ReminderSyncAPIError.invalidResponse
            }
            if httpResponse.statusCode == 401,
               !didRefreshToken,
               let refreshToken = tokens.refreshToken,
               let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode)
            }
            return try decodeReminderPage(data)
        }
    }

    func fetchArchivedReminders() async throws -> [ArchivedReminder] {
        guard let tokens = try tokenStore.load() else { throw ReminderSyncAPIError.missingAccessToken }
        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildArchivedRequest(accessToken: accessToken)
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { throw ReminderSyncAPIError.invalidResponse }
            if httpResponse.statusCode == 401, !didRefreshToken, let refreshToken = tokens.refreshToken, let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }
            guard (200...299).contains(httpResponse.statusCode) else { throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode) }
            struct Response: Decodable { let items: [ArchivedReminder] }
            let decoder = JSONDecoder.reminderResponse()
            return try decoder.decode(Response.self, from: data).items
        }
    }

    func restoreReminder(withID externalID: String) async throws {
        guard let tokens = try tokenStore.load() else { throw ReminderSyncAPIError.missingAccessToken }
        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildRestoreRequest(externalID: externalID, accessToken: accessToken)
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { throw ReminderSyncAPIError.invalidResponse }
            if httpResponse.statusCode == 401, !didRefreshToken, let refreshToken = tokens.refreshToken, let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }
            guard (200...299).contains(httpResponse.statusCode) else { throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode) }
            return
        }
    }

    func completeReminder(withID externalID: String) async throws {
        guard let tokens = try tokenStore.load() else { throw ReminderSyncAPIError.missingAccessToken }
        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildCompleteRequest(externalID: externalID, accessToken: accessToken)
            let (data, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else { throw ReminderSyncAPIError.invalidResponse }
            if httpResponse.statusCode == 401, !didRefreshToken, let refreshToken = tokens.refreshToken, let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }
            if httpResponse.statusCode == 409,
               let payload = try? JSONDecoder().decode([String: String].self, from: data),
               payload["error"] == "complete_in_apple_reminders" {
                throw ReminderSyncAPIError.completeInAppleReminders
            }
            guard (200...299).contains(httpResponse.statusCode) else { throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode) }
            return
        }
    }

    private func decodeReminderPage(_ data: Data) throws -> ReminderPage {
        struct ActiveReminderResponse: Decodable {
            let items: [SyncReminder]
            let nextCursor: String?
        }
        let decoder = JSONDecoder.reminderResponse()
        let response = try decoder.decode(ActiveReminderResponse.self, from: data)
        return ReminderPage(items: response.items, nextCursor: response.nextCursor)
    }

    func capture(tasks: [CapturedTask]) async throws {
        guard !tasks.isEmpty else { return }
        guard let tokens = try tokenStore.load() else {
            throw ReminderSyncAPIError.missingAccessToken
        }

        var accessToken = tokens.accessToken
        var didRefreshToken = false
        while true {
            let request = try ReminderSyncAPIRequestBuilder(baseURL: baseURL).buildCaptureRequest(
                tasks: tasks,
                accessToken: accessToken
            )
            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw ReminderSyncAPIError.invalidResponse
            }

            if httpResponse.statusCode == 401,
               !didRefreshToken,
               let refreshToken = tokens.refreshToken,
               let refreshCoordinator {
                let refreshedTokens = try await refreshCoordinator.refresh(using: refreshToken)
                accessToken = refreshedTokens.accessToken
                didRefreshToken = true
                continue
            }

            guard (200...299).contains(httpResponse.statusCode) else {
                throw ReminderSyncAPIError.serverError(statusCode: httpResponse.statusCode)
            }
            return
        }
    }
}

struct Integration: Decodable, Identifiable {
    let id: String
    let name: String
    let scopes: [String]
    let status: String
    let expiresAt: Date
    let lastUsedAt: Date?
}

struct IntegrationList: Decodable {
    let items: [Integration]
}

struct NewCredential: Decodable {
    let token: String
}

struct Revocation: Decodable {
    let revoked: Bool
}

protocol OwnerAPI {
    func ownerRequest<Result: Decodable>(_ path: String, body: Data?, cursor: String?) async throws -> Result
}

extension ReminderSyncAPIClient: OwnerAPI {
    func ownerRequest<Result: Decodable>(_ path: String, body: Data? = nil, cursor: String? = nil) async throws -> Result {
        let data = try await ownerData(path, body: body, cursor: cursor)
        return try JSONDecoder.reminderResponse().decode(Result.self, from: data)
    }

    func exportData(sessionID: UUID) async throws -> Data {
        try await AccountExport.collect { cursor in
            try await ownerData("account/export", cursor: cursor, expectedSession: sessionID)
        }
    }

    private func ownerData(_ path: String, body: Data? = nil, cursor: String? = nil,
                           expectedSession: UUID? = nil) async throws -> Data {
        guard let tokens = try tokenStore.load() else { throw ReminderSyncAPIError.missingAccessToken }
        if let expectedSession, tokens.sessionID != expectedSession { throw CancellationError() }
        var url = baseURL.appendingPathComponent("v1/" + path)
        if let cursor { url.append(queryItems: [URLQueryItem(name: "cursor", value: cursor)]) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer " + tokens.accessToken, forHTTPHeaderField: "Authorization")
        for attempt in 0...1 {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw ReminderSyncAPIError.invalidResponse }
            if http.statusCode == 401, attempt == 0, let refreshCoordinator, let refresh = tokens.refreshToken {
                let fresh = try await refreshCoordinator.refresh(using: refresh)
                request.setValue("Bearer " + fresh.accessToken, forHTTPHeaderField: "Authorization")
                continue
            }
            guard (200...299).contains(http.statusCode) else {
                throw ReminderSyncAPIError.serverError(statusCode: http.statusCode)
            }
            return data
        }
        throw ReminderSyncAPIError.invalidResponse
    }
}

enum AccountExport {
    static func collect(page: (String?) async throws -> Data) async throws -> Data {
        var records: [[String: Any]] = []
        var cursor: String?
        var seen = Set<String>()
        repeat {
            try Task.checkCancellation()
            let data = try await page(cursor)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = object["items"] as? [[String: Any]],
                  object["nextCursor"] is NSNull || object["nextCursor"] is String else {
                throw ReminderSyncAPIError.invalidResponse
            }
            records.append(contentsOf: items)
            cursor = object["nextCursor"] as? String
            if let cursor, cursor.isEmpty || !seen.insert(cursor).inserted {
                throw ReminderSyncAPIError.invalidResponse
            }
        } while cursor != nil
        try Task.checkCancellation()
        return try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1, "exportedAt": Date().ISO8601Format(), "items": records
        ], options: [.prettyPrinted, .sortedKeys])
    }
}
