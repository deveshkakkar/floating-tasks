import SwiftUI

enum LocalRemoval {
    static func clear(owner: UUID, shares: SharedDropInbox?, directory: URL = .applicationSupportDirectory) throws {
        let history = ThoughtStore(owner: owner, directory: directory).file
        var paths = [history, history.deletingPathExtension().appendingPathExtension("edits"),
                     directory.appendingPathComponent("research-" + owner.uuidString + ".json")]
        if let shares {
            if shares.activeOwner == owner { try shares.bind(nil) }
            paths.append(shares.directory.appendingPathComponent(owner.uuidString))
        }
        for path in paths {
            do { try FileManager.default.removeItem(at: path) }
            catch CocoaError.fileNoSuchFile { continue }
        }
    }
}

// Reauthentication never replaces the signed-in account's Keychain session.
private final class RemovalSession: TokenStore {
    private var current: AuthTokens?
    func load() throws -> AuthTokens? { current }
    func save(_ tokens: AuthTokens) throws { current = tokens }
    func clear() throws { current = nil }
}

private struct RemovalResponse: Decodable {
    let accepted: Bool
    let challenge: String?
}

@MainActor
struct AccountRemovalView: View {
    @ObservedObject var viewModel: DashboardViewModel
    @State private var confirmation = ""
    @State private var message: String?
    @State private var busy = false
    @State private var asking = false
    @State private var accepted = false
    @State private var operation: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Permanent deletion") {
                Text("Export your data first. Deletion removes this account, cloud tasks, integrations, archive versions and local Brain data on this phone. Original Apple reminders and exported copies remain.")
                Text("Other devices can retain local files. Remove those copies separately. This cannot be undone.")
                TextField("Type DELETE to confirm", text: $confirmation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.characters)
            }
            if let message { Text(message) }
            if busy { ProgressView() }
            Button(accepted ? "Retry clearing this phone" : "Continue to deletion", role: .destructive) {
                asking = true
            }
            .disabled(confirmation != "DELETE" || busy)
        }
        .navigationTitle("Delete account")
        .confirmationDialog("Permanently delete this account?", isPresented: $asking) {
            Button(accepted ? "Clear this phone" : "Sign in again and delete", role: .destructive) {
                guard let owner = viewModel.memoryOwner, !busy else { return }
                busy = true
                operation = Task { await remove(owner) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .onDisappear { if !accepted { operation?.cancel() } }
    }

    private func remove(_ owner: UUID) async {
        defer { busy = false }
        do {
            if !accepted {
                let prepared: RemovalResponse = try await viewModel.ownerRequest("account/delete",
                    body: JSONEncoder().encode(["action":"prepare"]))
                if !prepared.accepted {
                    guard let challenge = prepared.challenge, let config = FloatingBrainEnvironment.deployment else {
                        throw ReminderSyncAPIError.invalidResponse
                    }
                    try Task.checkCancellation()
                    let browser = CognitoWebAuthenticator(
                        requestBuilder: CognitoAuthorizationRequestBuilder(configuration: config.cognitoConfiguration),
                        callbackURLScheme: FloatingBrainEnvironment.callbackURLScheme,
                        presentationAnchorProvider: FloatingBrainApp.presentationAnchor)
                    let auth = try await browser.authenticate(ephemeral: true)
                    let session = RemovalSession()
                    let client = CognitoTokenClient(configuration: config.cognitoConfiguration, tokenStore: session)
                    let fresh = try await client.exchangeAuthorizationCode(code: auth.authorizationCode, verifier: auth.verifier)
                    guard fresh.thoughtOwner == owner, viewModel.memoryOwner == owner else {
                        message = "Sign in with the original account. No deletion was requested."
                        return
                    }
                    try Task.checkCancellation()
                    let api = ReminderSyncAPIClient(baseURL: config.syncAPIBaseURL, tokenStore: session)
                    let receipt: RemovalResponse = try await api.ownerRequest("account/delete",
                        body: JSONEncoder().encode(["action":"confirm", "confirm":"DELETE", "challenge":challenge]))
                    guard receipt.accepted else { throw ReminderSyncAPIError.invalidResponse }
                }
                accepted = true
            }
            try viewModel.clearRemovedAccount(owner)
        } catch {
            message = accepted ? "Cloud deletion was accepted. Local cleanup needs another attempt." :
                "Deletion could not be confirmed. This environment may have deletion disabled. Check account access before retrying."
        }
    }
}
