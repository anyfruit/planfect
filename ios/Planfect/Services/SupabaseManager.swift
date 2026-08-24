import Foundation
import Supabase

/// Owns the Supabase client and the auth session. Drives top-level routing (auth → onboarding
/// → main) via `session` and `bootstrapping`.
@MainActor
final class SupabaseManager: ObservableObject {
    static let shared = SupabaseManager()

    let client: SupabaseClient
    @Published var session: Session?
    @Published var bootstrapping = true
    @Published var needsOnboarding: Bool?   // nil = unknown/checking
    @Published var isPro = false             // active Planfect Pro subscription (entitlement)

    private init() {
        // `emitLocalSessionAsInitialSession: true` is the whole reason the app can start offline.
        // The SDK's default (false, "legacy") emits the FIRST auth event only AFTER refreshing the
        // stored session over the network — and that first event is the only thing that clears
        // `bootstrapping`. On a stalled connection the refresh never returns, no event is ever
        // emitted, and the app sits on "Loading…" forever with no way out: the session lives in the
        // Keychain, which SURVIVES deleting the app, so a reinstall lands in the same hang.
        // With this on, the stored session is emitted immediately and the refresh happens behind it
        // (every data path already re-reads the token and retries once on 401, so an expired
        // session at launch costs nothing).
        var session = URLSession.shared
        #if DEBUG
        // Test hook (SIMCTL_CHILD_PLANFECT_STALL_AUTH=1): swallow every request so the launch path
        // can be exercised against a connection that never answers — the shape that hung the app.
        if ProcessInfo.processInfo.environment["PLANFECT_STALL_AUTH"] == "1" {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.protocolClasses = [StalledURLProtocol.self]
            cfg.timeoutIntervalForRequest = 600
            session = URLSession(configuration: cfg)
        }
        #endif
        client = SupabaseClient(
            supabaseURL: SupabaseConfig.url,
            supabaseKey: SupabaseConfig.anonKey,
            options: .init(
                auth: .init(
                    // Unchanged Keychain + storage key, so existing sessions are still found.
                    storage: AuthClient.Configuration.defaultLocalStorage,
                    emitLocalSessionAsInitialSession: true
                ),
                global: .init(session: session)
            )
        )
    }

    var userId: UUID? { session?.user.id }
    var email: String? { session?.user.email }

    /// Long-lived: mirrors auth changes (initial restore, sign-in, sign-out, token refresh).
    func start() async {
        // Subscribe FIRST, then trigger auto-login concurrently so the loop catches its event.
        #if DEBUG
        Task { await devAutoLoginIfRequested() }
        #endif
        // Belt and braces for the launch screen. `bootstrapping` is cleared by the first auth event
        // below, and an app that shows nothing but a spinner until a network-dependent event
        // arrives is one stalled connection away from being unopenable. Restoring a session is
        // local work now, so if nothing has arrived in 3s something is wrong with the SDK, not with
        // the user — show them the sign-in screen instead of a spinner with no exit.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.bootstrapping else { return }
            self.bootstrapping = false
        }
        for await change in client.auth.authStateChanges {
            session = change.session
            bootstrapping = false
            if change.session != nil {
                // Warm what the user can tap into immediately — the Friends tab and their own
                // profile (name, @id, avatar image) — so the first open paints from cache instead
                // of spinning through a round trip. Fire-and-forget: must not delay startup routing.
                Task { await prefetchFriends() }
                Task { await prefetchMyProfile() }
                await refreshOnboardingState()
                await refreshEntitlement()
            } else {
                needsOnboarding = nil
                isPro = false
            }
        }
    }

    #if DEBUG
    // Dev convenience for simulator runs: auto-sign-in from launch env vars. Never compiled
    // into release builds, and inert unless the env vars are explicitly set.
    private func devAutoLoginIfRequested() async {
        let env = ProcessInfo.processInfo.environment
        guard session == nil,
              let email = env["PLANFECT_TEST_EMAIL"],
              let password = env["PLANFECT_TEST_PASSWORD"] else { return }
        try? await signIn(email: email, password: password)
    }
    #endif

    func signIn(email: String, password: String) async throws {
        try await client.auth.signIn(email: email, password: password)
    }

    func signUp(email: String, password: String) async throws {
        try await client.auth.signUp(email: email, password: password)
    }

    /// Exchange an Apple identity token (with the raw nonce used to request it) for a Supabase
    /// session. The Apple provider must be enabled in Supabase with `com.planfect.app` listed as an
    /// authorized client ID.
    func signInWithApple(idToken: String, nonce: String) async throws {
        try await client.auth.signInWithIdToken(
            credentials: .init(provider: .apple, idToken: idToken, nonce: nonce))
    }

    func signOut() async {
        // Drop the cached friends list + profile while we can still resolve the key from the
        // live session.
        cachedFriends = nil
        cachedProfile = nil
        try? await client.auth.signOut()
    }
}

#if DEBUG
/// A URLProtocol that accepts every request and never answers — a connection that hangs rather
/// than fails, which is the case that actually bricked the launch screen.
private final class StalledURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { /* deliberately never calls the client back */ }
    override func stopLoading() {}
}
#endif
