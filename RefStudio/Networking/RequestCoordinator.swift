import Foundation

/// The single place remote fetches happen.
///
/// One coordinator for the whole app, so concurrency, pacing, retries, and cooldowns are counted
/// in one place. Scattering `URLSession` calls across views is how an app ends up hammering a
/// site because a board scrolled and re-rendered.
///
/// ## Why the transport, clock, and sleep are injected
///
/// This is not decoration. It is what lets the *policy* be tested directly rather than asserted in
/// a comment — that two requests to one origin never overlap, that a `429` puts an origin into
/// cooldown and honours `Retry-After`, that a `403` is never retried. Those are claims about
/// behaviour under concurrency, and the only honest way to make them is to exercise them.
///
/// The real `URLSession` transport arrives in the next slice.
///
/// ## What this does not do
///
/// It does not validate URLs — that is `RemoteURLPolicy`, and it runs before anything gets here.
/// It does not make fetching safe. And it cannot promise a website will never block you:
/// throttling reduces the chance and cannot remove it.
actor RequestCoordinator {

    private struct Waiter {
        let origin: FetchOrigin
        let continuation: CheckedContinuation<Void, Never>
    }

    private let policy: FetchPolicy
    private let perform: @Sendable (URL, Bool) async throws -> FetchOutcome
    private let sleep: @Sendable (Duration) async -> Void
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double

    // Concurrency bookkeeping.
    private var globalActive = 0
    private var activePerOrigin: [FetchOrigin: Int] = [:]
    private var waiters: [Waiter] = []

    // Pacing and cooldown.
    private var lastRequestAt: [FetchOrigin: Date] = [:]
    private var cooldownUntil: [FetchOrigin: Date] = [:]

    // Deduplication and queue bound.
    private var inFlight: [FetchRequestKey: Task<FetchOutcome, Error>] = [:]
    private var queued = 0

    private var isPaused = false
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        policy: FetchPolicy = .default,
        perform: @escaping @Sendable (URL, Bool) async throws -> FetchOutcome,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        now: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> Double = { Double.random(in: -1...1) }
    ) {
        self.policy = policy
        self.perform = perform
        self.sleep = sleep
        self.now = now
        self.jitter = jitter
    }

    // MARK: - Entry point

    /// Fetches a URL, respecting every limit in the policy.
    ///
    /// Concurrent requests for the same URL share a single network request. A board that
    /// re-renders must not turn into a second download of everything on it.
    func fetch(_ url: URL, ignoringCache: Bool = false) async throws -> FetchOutcome {
        guard let key = FetchRequestKey(url: url, ignoringCache: ignoringCache) else {
            throw FetchError.notAURL
        }

        if let existing = inFlight[key] {
            // Cancellation is deliberately *not* propagated: the shared request keeps running for
            // the other callers. Cancelling it would break the promise deduplication makes.
            return try await existing.value
        }

        guard queued < policy.maxQueuedRequests else { throw FetchError.queueFull }
        queued += 1

        let task = Task { try await self.run(url: url, key: key) }
        inFlight[key] = task

        do {
            let outcome = try await task.value
            finish(key)
            return outcome
        } catch {
            finish(key)
            throw error
        }
    }

    // MARK: - Control surface for the UI

    /// Pausing is a *wait*, not a failure — a paused import resumes rather than erroring out.
    func setPaused(_ value: Bool) {
        isPaused = value
        guard !value else { return }
        let waiting = pauseWaiters
        pauseWaiters = []
        for continuation in waiting { continuation.resume() }
    }

    var paused: Bool { isPaused }
    var activeRequestCount: Int { globalActive }
    var queuedRequestCount: Int { queued }

    /// Remaining cooldown for an origin, so the UI can show why nothing is happening.
    func cooldownRemaining(for origin: FetchOrigin) -> Duration? {
        guard let until = cooldownUntil[origin] else { return nil }
        let remaining = until.timeIntervalSince(now())
        return remaining > 0 ? .seconds(remaining) : nil
    }

    // MARK: - The run loop

    private func run(url: URL, key: FetchRequestKey) async throws -> FetchOutcome {
        let origin = key.origin
        let deadline = now().addingTimeInterval(policy.operationTimeout.totalSeconds)
        var lastError: Error = FetchError.operationTimedOut

        for attempt in 0...policy.maxRetries {
            try Task.checkCancellation()
            await waitWhilePaused()
            await waitOutCooldown(origin)

            if now() >= deadline { throw FetchError.operationTimedOut }

            await acquireSlot(origin: origin)

            let outcome: Result<FetchOutcome, Error>
            do {
                await pace(origin)
                outcome = .success(try await perform(url, key.ignoringCache))
            } catch {
                outcome = .failure(error)
            }

            // Released before any backoff wait, so a sleeping retry does not hold a slot that
            // another origin could be using.
            releaseSlot(origin: origin)

            switch outcome {
            case .success(let response):
                guard FetchPolicyMath.isRetryable(status: response.statusCode) else {
                    return response
                }

                let delay = retryDelay(for: response, attempt: attempt)
                if response.statusCode == 429 { applyCooldown(origin, for: delay) }

                // Out of attempts: return the last response rather than throwing, so the caller
                // can show the status the server actually gave.
                guard attempt < policy.maxRetries else { return response }
                await sleep(delay)

            case .failure(let error):
                lastError = error
                guard attempt < policy.maxRetries,
                      FetchPolicyMath.isRetryable(transportError: error) else {
                    throw error
                }
                await sleep(FetchPolicyMath.backoffDelay(
                    attempt: attempt, policy: policy, jitter: jitter()
                ))
            }
        }

        throw lastError
    }

    // MARK: - Pacing and cooldown

    private func pace(_ origin: FetchOrigin) async {
        if let last = lastRequestAt[origin] {
            let elapsed = now().timeIntervalSince(last)
            let needed = policy.minimumSpacing.totalSeconds
            if elapsed < needed { await sleep(.seconds(needed - elapsed)) }
        }
        lastRequestAt[origin] = now()
    }

    /// A server-supplied `Retry-After` is an instruction, so it is followed rather than replaced
    /// with our own guess.
    private func retryDelay(for response: FetchOutcome, attempt: Int) -> Duration {
        if response.statusCode == 429,
           let specified = FetchPolicyMath.retryAfter(from: response.headers["retry-after"], now: now()) {
            return specified
        }
        return FetchPolicyMath.backoffDelay(attempt: attempt, policy: policy, jitter: jitter())
    }

    private func applyCooldown(_ origin: FetchOrigin, for duration: Duration) {
        let floor = policy.rateLimitCooldown.totalSeconds
        let proposed = now().addingTimeInterval(max(duration.totalSeconds, floor))
        // Never shorten a cooldown that is already running.
        if let existing = cooldownUntil[origin], existing > proposed { return }
        cooldownUntil[origin] = proposed
    }

    private func waitOutCooldown(_ origin: FetchOrigin) async {
        guard let until = cooldownUntil[origin] else { return }
        let remaining = until.timeIntervalSince(now())
        if remaining > 0 { await sleep(.seconds(remaining)) }
        cooldownUntil[origin] = nil
    }

    // MARK: - Slots

    private func acquireSlot(origin: FetchOrigin) async {
        if tryGrantSlot(origin: origin) { return }
        // Suspends until a releaser grants the slot. The granter increments the counters, so this
        // must not increment again on the way out.
        await withCheckedContinuation { continuation in
            waiters.append(Waiter(origin: origin, continuation: continuation))
        }
    }

    @discardableResult
    private func tryGrantSlot(origin: FetchOrigin) -> Bool {
        let originActive = activePerOrigin[origin] ?? 0
        guard globalActive < policy.globalConcurrency,
              originActive < policy.perOriginConcurrency else {
            return false
        }
        globalActive += 1
        activePerOrigin[origin] = originActive + 1
        return true
    }

    private func releaseSlot(origin: FetchOrigin) {
        globalActive = max(0, globalActive - 1)
        activePerOrigin[origin] = max(0, (activePerOrigin[origin] ?? 1) - 1)
        resumeWaiters()
    }

    private func resumeWaiters() {
        guard !waiters.isEmpty else { return }
        var stillWaiting: [Waiter] = []
        for waiter in waiters {
            if tryGrantSlot(origin: waiter.origin) {
                waiter.continuation.resume()
            } else {
                stillWaiting.append(waiter)
            }
        }
        waiters = stillWaiting
    }

    // MARK: - Lifecycle

    private func waitWhilePaused() async {
        guard isPaused else { return }
        await withCheckedContinuation { pauseWaiters.append($0) }
    }

    private func finish(_ key: FetchRequestKey) {
        inFlight[key] = nil
        queued = max(0, queued - 1)
    }
}
