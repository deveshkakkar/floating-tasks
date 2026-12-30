import XCTest
@testable import FloatingBrain

final class ReminderSyncAPIClientTests: XCTestCase {
    func testRequestUsesAuthenticatedSyncEndpointAndPayload() throws {
        let reminder = SyncReminder(externalID: "id", text: "Think", completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).build(
            reminders: [reminder],
            listName: "Floating Brain",
            accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/reminders/sync")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
        XCTAssertTrue(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("Think"))
    }

    func testRequestSeparatesActiveRemindersFromCompletionHistory() throws {
        let active = SyncReminder(externalID: "active", text: "Keep", completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let completed = SyncReminder(externalID: "completed", text: "Done", completed: true, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).build(
            reminders: [active, completed], listName: "Floating Brain", accessToken: "access-token"
        )

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let body = try decoder.decode(ReminderSyncRequest.self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body.items, [active])
        XCTAssertEqual(body.completedItems, [completed])
    }

    func testRequestSeparatesActiveAndCompletedReminders() throws {
        let active = SyncReminder(externalID: "active", text: "Keep", completed: false, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let completed = SyncReminder(externalID: "completed", text: "Done", completed: true, createdAt: nil, modifiedAt: nil, dueAt: nil, priority: 0)
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).build(
            reminders: [active, completed], listName: "Floating Brain", accessToken: "access-token"
        )

        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let activeItems = try XCTUnwrap(payload["items"] as? [[String: Any]])
        let completedItems = try XCTUnwrap(payload["completedItems"] as? [[String: Any]])

        XCTAssertEqual(activeItems.compactMap { $0["externalId"] as? String }, ["active"])
        XCTAssertEqual(completedItems.compactMap { $0["externalId"] as? String }, ["completed"])
    }

    func testRequestPreservesSuppliedSyncIdentityAcrossRetries() throws {
        let syncID = UUID(uuidString: "AE1D5D14-F717-4E70-B30C-5D53C24977FE")!
        let generatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let builder = ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!)

        let first = try builder.build(
            reminders: [],
            listName: "Floating Brain",
            accessToken: "access-token",
            syncID: syncID,
            generatedAt: generatedAt
        )
        let retry = try builder.build(
            reminders: [],
            listName: "Floating Brain",
            accessToken: "access-token",
            syncID: syncID,
            generatedAt: generatedAt
        )

        XCTAssertEqual(first.httpBody, retry.httpBody)
        XCTAssertTrue(String(decoding: first.httpBody ?? Data(), as: UTF8.self).contains(syncID.uuidString))
    }

    func testEmptyAccessTokenIsRejectedBeforeCreatingRequest() {
        XCTAssertThrowsError(
            try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).build(
                reminders: [], listName: "Floating Brain", accessToken: ""
            )
        ) { error in
            XCTAssertEqual(error as? ReminderSyncAPIError, .missingAccessToken)
        }
    }

    func testActiveRequestUsesAuthenticatedReadEndpoint() throws {
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildActiveRequest(
            accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/reminders/active?limit=25")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
    }

    func testDailyRequestUsesAuthenticatedReadEndpoint() throws {
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildDailyRequest(
            accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/reminders/daily")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
    }

    func testOnlyAllTasksRequestsLargerActivePages() throws {
        let builder = ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!)
        let regular = try builder.buildActiveRequest(accessToken: "token", limit: 999)
        XCTAssertEqual(regular.url?.query, "limit=50")
        let bulk = try builder.buildActiveRequest(accessToken: "token", limit: 999, cursor: "abc", allTasks: true)
        XCTAssertEqual(bulk.url?.query, "limit=500&view=allTasks&cursor=abc")
    }

    func testActiveRequestSupportsPaginationParameters() throws {
        let cursor = "cursor/value?part=1&next=%23#section with space"
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildActiveRequest(
            accessToken: "access-token",
            limit: 25,
            cursor: cursor
        )

        let components = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.path, "/v1/reminders/active")
        XCTAssertEqual(components.queryItems, [
            URLQueryItem(name: "limit", value: "25"),
            URLQueryItem(name: "cursor", value: cursor)
        ])
        XCTAssertNil(components.fragment)
    }

    func testArchivedRequestUsesAuthenticatedReadEndpoint() throws {
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildArchivedRequest(
            accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/reminders/archived")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
    }

    func testRestoreRequestCarriesExternalIDAndAuthentication() throws {
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildRestoreRequest(
            externalID: "old-task", accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/reminders/restore")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
        XCTAssertTrue(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("old-task"))
    }

    func testCaptureRequestUsesAuthenticatedEndpointAndISO8601Date() throws {
        let capture = CapturedTask(text: "Capture this")
        let request = try ReminderSyncAPIRequestBuilder(baseURL: URL(string: "https://api.example.com")!).buildCaptureRequest(
            tasks: [capture],
            accessToken: "access-token"
        )

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/items/capture")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer access-token")
        XCTAssertTrue(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("capturedAt"))
    }

    func testRetryPolicyRetriesTransientFailuresOnly() {
        let policy = SyncRetryPolicy(maxAttempts: 3, baseDelayNanoseconds: 10)

        XCTAssertTrue(ReminderSyncAPIError.serverError(statusCode: 503).isRetryable)
        XCTAssertTrue(ReminderSyncAPIError.serverError(statusCode: 409).isRetryable)
        XCTAssertTrue(ReminderSyncAPIError.serverError(statusCode: 429).isRetryable)
        XCTAssertTrue(ReminderSyncAPIError.transport("offline").isRetryable)
        XCTAssertFalse(ReminderSyncAPIError.serverError(statusCode: 400).isRetryable)
        XCTAssertFalse(ReminderSyncAPIError.missingAccessToken.isRetryable)
        XCTAssertEqual(policy.delay(forRetryNumber: 1), 0)
        XCTAssertEqual(policy.delay(forRetryNumber: 2), 10)
    }
}

final class SnapshotRetryTests: XCTestCase {
    func testTransportRetryAndTokenRefreshReuseOneEncodedSnapshot() async throws {
        let auth = FixtureTokens()
        let client = ReminderSyncAPIClient(
            baseURL: try XCTUnwrap(URL(string: "https://example.invalid")),
            tokenStore: auth,
            tokenRefresher: auth,
            retryPolicy: SyncRetryPolicy(maxAttempts: 4, baseDelayNanoseconds: 0)
        )
        var requests: [URLRequest] = []
        let result = await client.sendSnapshot(reminders: [], listName: "Floating Brain") { request in
            requests.append(request)
            if requests.count == 1 { throw URLError(.networkConnectionLost) }
            let status = requests.count == 2 ? 503 : requests.count == 3 ? 401 : 200
            return try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                httpVersion: nil, headerFields: nil))
        }
        guard case .succeeded = result else { return XCTFail("Expected a successful retry") }
        XCTAssertEqual(requests.count, 4)
        let body = try XCTUnwrap(requests.first?.httpBody)
        for request in requests { XCTAssertEqual(request.httpBody, body) }
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer first", "Bearer first", "Bearer first", "Bearer second"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let original = try decoder.decode(ReminderSyncRequest.self, from: body)
        let next = try ReminderSyncAPIRequestBuilder(baseURL: client.baseURL).build(
            reminders: [], listName: "Floating Brain", accessToken: "first"
        )
        let another = try decoder.decode(ReminderSyncRequest.self, from: XCTUnwrap(next.httpBody))
        XCTAssertNotEqual(original.syncID, another.syncID)
    }

    func testSameSecondEditsKeepTheirOrderAlongsideWholeSecondTimestamps() throws {
        let items = [0.125, 0.750].map { fraction in
            SyncReminder(externalID: "example", text: "Synthetic", completed: false,
                         createdAt: Date(timeIntervalSince1970: 0),
                         modifiedAt: Date(timeIntervalSince1970: 42 + fraction), dueAt: nil, priority: 0)
        }
        let request = ReminderSyncRequest(syncID: UUID(), generatedAt: Date(timeIntervalSince1970: 42),
                                          listName: "Floating Brain", items: items)
        let body = try SyncPayloadEncoder().encode(request)
        let restored = try JSONDecoder.reminderResponse().decode(ReminderSyncRequest.self, from: body)
        XCTAssertEqual(restored, request)
    }

    func testConflictingSnapshotIsNeverRetried() async throws {
        let client = ReminderSyncAPIClient(baseURL: try XCTUnwrap(URL(string: "https://example.invalid")),
                                           tokenStore: FixtureTokens())
        var count = 0
        let result = await client.sendSnapshot(reminders: [], listName: "Floating Brain") { request in
            count += 1
            return try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 409,
                                                httpVersion: nil, headerFields: nil))
        }
        guard case .failed = result else { return XCTFail("Expected a conflict") }
        XCTAssertEqual(count, 1)
    }

    private struct FixtureTokens: TokenStore, CognitoTokenRefreshing {
        func load() throws -> AuthTokens? { try AuthTokens(accessToken: "first", refreshToken: "renew") }
        func refreshAccessToken(using refreshToken: String) async throws -> AuthTokens {
            try AuthTokens(accessToken: "second")
        }
        func save(_ tokens: AuthTokens) throws { XCTFail() }
        func clear() throws { XCTFail() }
    }
}

final class AccountExportTests: XCTestCase {
    func testCollectsPagesWithoutWritingCursorsIntoExport() async throws {
        let data = try await AccountExport.collect { cursor in
            if cursor == nil { return Data(#"{"items":[],"nextCursor":"private-cursor"}"#.utf8) }
            XCTAssertEqual(cursor, "private-cursor")
            return Data(#"{"items":[{"type":"task","title":"Café","priority":1}],"nextCursor":null}"#.utf8)
        }
        let file = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((file["items"] as? [[String: Any]])?.first?["title"] as? String, "Café")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-cursor"))
    }

    func testRepeatedCursorFailsInsteadOfReturningPartialData() async throws {
        do {
            _ = try await AccountExport.collect { _ in Data(#"{"items":[],"nextCursor":"loop"}"#.utf8) }
            XCTFail("Expected repeated cursor to fail")
        } catch {
            XCTAssertEqual(error as? ReminderSyncAPIError, .invalidResponse)
        }
    }
}
