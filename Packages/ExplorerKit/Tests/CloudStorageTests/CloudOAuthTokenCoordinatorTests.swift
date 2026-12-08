@testable import CloudStorage
import Foundation
import Testing

@Suite("CloudOAuthTokenCoordinator")
struct CloudOAuthTokenCoordinatorTests {
    private enum TestError: Error, Equatable, Sendable {
        case expired, refreshFailed
    }

    private actor RefreshCounter {
        var refreshCalls = 0
        var persistedTokens: [String] = []
        var receivedRefreshTokens: [String] = []

        func recordRefresh(using token: String) -> Int {
            refreshCalls += 1
            receivedRefreshTokens.append(token)
            return refreshCalls
        }

        func recordPersisted(_ token: String) {
            persistedTokens.append(token)
        }
    }

    @Test("Valid non-expired token returns immediately without refreshing")
    func returnsValidTokenWithoutRefreshing() async throws {
        let counter = RefreshCounter()
        let initial = CloudOAuthAccessToken(
            accessToken: "fresh-access",
            expiresAt: ContinuousClock.now + .seconds(3600),
            refreshToken: "refresh-1"
        )
        let coordinator = CloudOAuthTokenCoordinator(
            initial: initial,
            leeway: .seconds(90),
            expiredError: TestError.expired,
            refresh: { token in
                _ = await counter.recordRefresh(using: token)
                return CloudOAuthAccessToken(
                    accessToken: "unexpected",
                    expiresAt: ContinuousClock.now + .seconds(3600),
                    refreshToken: token
                )
            }
        )

        let token = try await coordinator.validToken()
        #expect(token == initial)
        #expect(await counter.refreshCalls == 0)
    }

    @Test("Concurrent callers observing expired token coalesce onto one single-flight refresh")
    func coalescesConcurrentRefreshes() async throws {
        let counter = RefreshCounter()
        let expired = CloudOAuthAccessToken(
            accessToken: "stale-access",
            expiresAt: ContinuousClock.now - .seconds(10),
            refreshToken: "refresh-1"
        )
        let coordinator = CloudOAuthTokenCoordinator(
            initial: expired,
            leeway: .seconds(90),
            expiredError: TestError.expired,
            refresh: { token in
                let n = await counter.recordRefresh(using: token)
                try await Task.sleep(for: .milliseconds(30))
                return CloudOAuthAccessToken(
                    accessToken: "renewed-access-\(n)",
                    expiresAt: ContinuousClock.now + .seconds(3600),
                    refreshToken: "refresh-rotated-\(n)"
                )
            },
            persistRefreshToken: { rotated in
                await counter.recordPersisted(rotated)
            }
        )

        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    try await coordinator.validToken().accessToken
                }
            }
            var values: [String] = []
            for try await value in group { values.append(value) }
            return values
        }

        #expect(results.count == 5)
        #expect(results.allSatisfy { $0 == "renewed-access-1" })
        #expect(await counter.refreshCalls == 1)
        #expect(await counter.persistedTokens == ["refresh-rotated-1"])

        // Forced subsequent refresh must use the rotated refresh token.
        let second = try await coordinator.validToken(forcingRefresh: true)
        #expect(second.accessToken == "renewed-access-2")
        #expect(await counter.receivedRefreshTokens == ["refresh-1", "refresh-rotated-1"])
        #expect(await counter.persistedTokens == ["refresh-rotated-1", "refresh-rotated-2"])
    }

    @Test("Expired token without refresh token throws expired error")
    func throwsExpiredWhenNoRefreshToken() async {
        let coordinator = CloudOAuthTokenCoordinator(
            initial: CloudOAuthAccessToken(
                accessToken: "ephemeral",
                expiresAt: ContinuousClock.now - .seconds(1),
                refreshToken: nil
            ),
            expiredError: TestError.expired,
            refresh: { _ in throw TestError.refreshFailed }
        )

        await #expect(throws: TestError.expired) {
            _ = try await coordinator.validToken()
        }
    }
}
