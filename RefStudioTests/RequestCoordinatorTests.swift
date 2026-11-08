import Testing
import Foundation
@testable import RefStudio

/// A stand-in transport.
///
/// It records what was asked for and can **hold requests open**, which is what makes concurrency
/// observable instead of inferred. Asserting "no more than two at once" requires being able to
/// have several in flight at a chosen moment.
actor Transport {
    var nextStatuses: [Int] = []
    var retryAfterHeader: String?
    var holdOpen = false

    private(set) var requestedURLs: [URL] = []
    private(set) var peakActive = 0
    private(set) var sleeps: [Double] = []
    private var active = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func configure(statuses: [Int], retryAfter: String? = nil, hold: Bool = false) {
        nextStatuses = statuses
        retryAfterHeader = retryAfter
        holdOpen = hold
    }

    /// Stops holding and lets everything through, so a test cannot deadlock waiting on itself.
    func stopHoldingAndRelease() {
        holdOpen = false
        let toResume = waiting
        waiting = []
        for continuation in toResume { continuation.resume() }
    }

    func perform(_ url: URL, _ ignoringCache: Bool) async throws -> FetchOutcome {
        requestedURLs.append(url)
        active += 1
        peakActive = max(peakActive, active)
        defer { active -= 1 }

        if holdOpen {
            await withCheckedContinuation { waiting.append($0) }
        }

        let status = nextStatuses.isEmpty ? 200 : nextStatuses.removeFirst()
        var headers: [String: String] = [:]
        if let retryAfterHeader { headers["retry-after"] = retryAfterHeader }
        return FetchOutcome(statusCode: status, headers: headers, finalURL: url)
    }

    func recordSleep(_ duration: Duration) {
        sleeps.append(duration.totalSeconds)
    }

    func callCount() -> Int { requestedURLs.count }
    func peak() -> Int { peakActive }
    func recordedSleeps() -> [Double] { sleeps }
}

@Suite("Request coordinator")
struct RequestCoordinatorTests {

    private func url(_ string: String) throws -> URL {
        try #require(URL(string: string))
    }

    private func makeCoordinator(
        _ transport: Transport,
        policy: FetchPolicy = .default
    ) -> RequestCoordinator {
        RequestCoordinator(
            policy: policy,
            perform: { url, ignoringCache in try await transport.perform(url, ignoringCache) },
            // Recording rather than waiting: this keeps the suite fast while still proving the
            // coordinator asked for the right delay.
            sleep: { duration in await transport.recordSleep(duration) },
            now: { Date() },
            jitter: { 0 }
        )
    }

    // MARK: - Deduplication

    @Test("the same URL in flight is fetched once")
    func deduplicatesInFlightRequests() async throws {
        let transport = Transport()
        await transport.configure(statuses: [200], hold: true)
        let coordinator = makeCoordinator(transport)

        let target = try url("https://example.com/a.png")
        async let first = coordinator.fetch(target)
        async let second = coordinator.fetch(target)

        try await Task.sleep(for: .milliseconds(100))
        await transport.stopHoldingAndRelease()
        _ = try await (first, second)

        #expect(await transport.callCount() == 1)
    }

    @Test("different URLs are fetched separately")
    func doesNotDeduplicateDistinctURLs() async throws {
        let transport = Transport()
        let coordinator = makeCoordinator(transport)

        _ = try await coordinator.fetch(try url("https://example.com/a.png"))
        _ = try await coordinator.fetch(try url("https://example.com/b.png"))

        #expect(await transport.callCount() == 2)
    }

    // MARK: - Concurrency

    @Test("never exceeds the per-origin limit")
    func respectsPerOriginLimit() async throws {
        let transport = Transport()
        await transport.configure(statuses: [200], hold: true)

        var policy = FetchPolicy.default
        policy.perOriginConcurrency = 2
        policy.globalConcurrency = 8
        let coordinator = makeCoordinator(transport, policy: policy)

        let tasks = try (1...6).map { index in
            Task { try await coordinator.fetch(try url("https://example.com/\(index).png")) }
        }

        try await Task.sleep(for: .milliseconds(200))
        #expect(await transport.peak() <= 2)

        await transport.stopHoldingAndRelease()
        for task in tasks { _ = try await task.value }
    }

    @Test("never exceeds the global limit across origins")
    func respectsGlobalLimit() async throws {
        let transport = Transport()
        await transport.configure(statuses: [200], hold: true)

        var policy = FetchPolicy.default
        policy.globalConcurrency = 3
        policy.perOriginConcurrency = 3
        let coordinator = makeCoordinator(transport, policy: policy)

        let tasks = try (1...9).map { index in
            Task { try await coordinator.fetch(try url("https://host\(index).example.com/a.png")) }
        }

        try await Task.sleep(for: .milliseconds(200))
        #expect(await transport.peak() <= 3)

        await transport.stopHoldingAndRelease()
        for task in tasks { _ = try await task.value }
    }

    // MARK: - Retries

    @Test("a refusal is never retried")
    func doesNotRetryRefusals() async throws {
        let transport = Transport()
        await transport.configure(statuses: [403])
        let coordinator = makeCoordinator(transport)

        let outcome = try await coordinator.fetch(try url("https://example.com/a.png"))

        #expect(outcome.statusCode == 403)
        #expect(await transport.callCount() == 1)
    }

    @Test("gives up after the retry budget and reports the last status")
    func exhaustsRetryBudget() async throws {
        let transport = Transport()
        // The stub pops one status per call, so it must be given one per attempt. A single 503
        // would fall through to a 200 on the retry and the test would pass for the wrong reason.
        await transport.configure(statuses: [503, 503, 503])

        var policy = FetchPolicy.default
        policy.maxRetries = 2
        let coordinator = makeCoordinator(transport, policy: policy)

        let outcome = try await coordinator.fetch(try url("https://example.com/a.png"))

        #expect(outcome.statusCode == 503)
        #expect(await transport.callCount() == 3)  // first attempt plus two retries
    }

    @Test("succeeds on a retry after a transient failure")
    func recoversOnRetry() async throws {
        let transport = Transport()
        await transport.configure(statuses: [503, 200])
        let coordinator = makeCoordinator(transport)

        let outcome = try await coordinator.fetch(try url("https://example.com/a.png"))

        #expect(outcome.statusCode == 200)
        #expect(await transport.callCount() == 2)
    }

    // MARK: - Rate limiting

    @Test("follows a server-supplied Retry-After instead of its own guess")
    func honoursRetryAfter() async throws {
        let transport = Transport()
        await transport.configure(statuses: [429, 200], retryAfter: "30")
        let coordinator = makeCoordinator(transport)

        let outcome = try await coordinator.fetch(try url("https://example.com/a.png"))

        #expect(outcome.statusCode == 200)
        // 30 came from the header; a jittered exponential backoff would have produced 1.
        #expect(await transport.recordedSleeps().contains(30))
    }

    @Test("a rate-limited origin makes later requests wait, not just the retry")
    func appliesCooldownAfterRateLimit() async throws {
        let transport = Transport()
        await transport.configure(statuses: [429], retryAfter: "30")

        // No retries, so the cooldown is not consumed by the request that triggered it. With
        // retries enabled the retry itself waits the cooldown out and clears it — correct, but
        // it would hide whether a *later* request is affected.
        var policy = FetchPolicy.default
        policy.maxRetries = 0
        let coordinator = makeCoordinator(transport, policy: policy)

        let first = try await coordinator.fetch(try url("https://example.com/a.png"))
        #expect(first.statusCode == 429)
        let afterFirst = await transport.recordedSleeps().count

        // A different URL on the same origin should wait out the cooldown rather than going out
        // immediately. This is the behaviour that stops a board from hammering a site that has
        // already told us to slow down.
        _ = try await coordinator.fetch(try url("https://example.com/b.png"))

        // A whole second of slack: the wait is the cooldown *minus* the time already elapsed,
        // so it lands just under the configured value. Comparing against the exact number was
        // the difference between a passing test and a wrong one.
        let later = await transport.recordedSleeps().dropFirst(afterFirst)
        #expect(later.contains { $0 > FetchPolicy.default.rateLimitCooldown.totalSeconds - 1 })
        // And clearly not merely the ordinary pacing gap.
        #expect(later.contains { $0 > 10 })
    }

    // MARK: - Queue and pause

    @Test("refuses work rather than queueing without limit")
    func refusesWhenQueueIsFull() async throws {
        let transport = Transport()
        await transport.configure(statuses: [200], hold: true)

        var policy = FetchPolicy.default
        policy.maxQueuedRequests = 1
        policy.globalConcurrency = 1
        let coordinator = makeCoordinator(transport, policy: policy)

        let first = Task { try await coordinator.fetch(try url("https://example.com/a.png")) }
        try await Task.sleep(for: .milliseconds(100))

        await #expect(throws: FetchError.queueFull) {
            _ = try await coordinator.fetch(try url("https://example.com/b.png"))
        }

        await transport.stopHoldingAndRelease()
        _ = try await first.value
    }

    @Test("a paused coordinator performs nothing until it resumes")
    func pauseHoldsRequests() async throws {
        let transport = Transport()
        let coordinator = makeCoordinator(transport)

        await coordinator.setPaused(true)
        let task = Task { try await coordinator.fetch(try url("https://example.com/a.png")) }

        try await Task.sleep(for: .milliseconds(100))
        #expect(await transport.callCount() == 0)

        await coordinator.setPaused(false)
        _ = try await task.value
        #expect(await transport.callCount() == 1)
    }
}
