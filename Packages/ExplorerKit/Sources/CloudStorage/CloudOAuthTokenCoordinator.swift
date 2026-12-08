import Foundation

/// Short-lived OAuth access token paired with its monotonic expiry and optional refresh token.
struct CloudOAuthAccessToken: Sendable, Equatable {
    let accessToken: String
    let expiresAt: ContinuousClock.Instant
    let refreshToken: String?

    func needsRefresh(
        leeway: Duration = .seconds(90),
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        now + leeway >= expiresAt
    }
}

/// Single-flight OAuth access-token coordinator shared by cloud session actors.
///
/// Concurrent callers observing a near-expiry or expired token coalesce onto one
/// refresh exchange so rotating refresh tokens are never double-spent.
actor CloudOAuthTokenCoordinator {
    private var current: CloudOAuthAccessToken
    private let leeway: Duration
    private let expiredError: any Error
    private let refresh: @Sendable (String) async throws -> CloudOAuthAccessToken
    private let persistRefreshToken: (@Sendable (String) async throws -> Void)?
    private var inFlight: Task<CloudOAuthAccessToken, any Error>?

    init(
        initial: CloudOAuthAccessToken,
        leeway: Duration = .seconds(90),
        expiredError: any Error,
        refresh: @escaping @Sendable (String) async throws -> CloudOAuthAccessToken,
        persistRefreshToken: (@Sendable (String) async throws -> Void)? = nil
    ) {
        self.current = initial
        self.leeway = leeway
        self.expiredError = expiredError
        self.refresh = refresh
        self.persistRefreshToken = persistRefreshToken
    }

    var currentToken: CloudOAuthAccessToken { current }

    /// Returns a fresh access token, triggering at most one concurrent refresh when
    /// within `leeway` of expiry or when `forcingRefresh` is requested.
    func validToken(
        forcingRefresh: Bool = false,
        now: ContinuousClock.Instant = .now
    ) async throws -> CloudOAuthAccessToken {
        try Task.checkCancellation()
        if !forcingRefresh && !current.needsRefresh(leeway: leeway, now: now) {
            return current
        }
        if let inFlight {
            return try await withTaskCancellationHandler {
                try await inFlight.value
            } onCancel: {}
        }
        guard let refreshToken = current.refreshToken else {
            throw expiredError
        }
        let refreshWork = refresh
        let persistWork = persistRefreshToken
        let task = Task<CloudOAuthAccessToken, any Error> {
            let next = try await refreshWork(refreshToken)
            try Task.checkCancellation()
            if let rotated = next.refreshToken, rotated != refreshToken {
                try await persistWork?(rotated)
            }
            return next
        }
        inFlight = task
        defer { inFlight = nil }
        let updated = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        current = updated
        return updated
    }

    func cancel() {
        inFlight?.cancel()
        inFlight = nil
    }
}
