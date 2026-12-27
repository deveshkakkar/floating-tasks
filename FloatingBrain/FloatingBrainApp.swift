import BackgroundTasks
import AuthenticationServices
import EventKit
import SwiftUI
import UIKit

@main
struct FloatingBrainApp: App {
    @StateObject private var viewModel: DashboardViewModel
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let tokenStore = KeychainTokenStore()
        let authenticationSession = KeychainAuthenticationSession(tokenStore: tokenStore)
        var initialState = SyncState()
        do {
            initialState.authentication = try authenticationSession.restore() == .signedIn ? .signedIn : .signedOut
        } catch {
            initialState.authentication = .restoreFailure(error)
        }

        if let deployment = FloatingBrainEnvironment.deployment {
            let configuration = deployment.cognitoConfiguration
            let authenticator = CognitoWebAuthenticator(
                requestBuilder: CognitoAuthorizationRequestBuilder(configuration: configuration),
                callbackURLScheme: FloatingBrainEnvironment.callbackURLScheme,
                presentationAnchorProvider: Self.presentationAnchor
            )
            let tokenClient = CognitoTokenClient(configuration: configuration, tokenStore: tokenStore)
            authenticationSession.revoker = tokenClient
            let signInService: any SignInService = CognitoSignInCoordinator(
                authorizationProvider: authenticator,
                tokenExchanger: tokenClient
            )
            let syncService: any ReminderSyncService = ReminderSyncAPIClient(
                baseURL: deployment.syncAPIBaseURL,
                tokenStore: tokenStore,
                tokenRefresher: tokenClient
            )
            _viewModel = StateObject(wrappedValue: DashboardViewModel(
                state: initialState,
                syncService: syncService,
                signInService: signInService,
                authenticationSession: authenticationSession,
                foregroundSyncDefaults: .standard
            ))
        } else {
            _viewModel = StateObject(wrappedValue: DashboardViewModel(state: initialState, authenticationSession: authenticationSession))
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
                    viewModel.reminderStoreDidChange()
                }
        }
        .backgroundTask(.appRefresh(BackgroundSyncScheduler.identifier)) {
            BackgroundSyncScheduler.logRunStarted()
            await viewModel.refreshReminderStatus()
            await viewModel.processWidgetCompletions()
            if await viewModel.state.canSync { await viewModel.syncNow() }
            BackgroundSyncScheduler.logRunFinished()
            BackgroundSyncScheduler.schedule()
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            viewModel.setForegroundActive(phase == .active)
            if phase == .active {
                Task {
                    await viewModel.refreshReminderStatus()
                    await viewModel.processWidgetCompletions()
                }
            }
            if phase == .background {
                BackgroundSyncScheduler.schedule()
            }
        }
    }

    private static func presentationAnchor() -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? UIWindow()
    }
}
