import Testing
import Foundation
@testable import RefStudio

@Suite("Fetch policy arithmetic")
struct FetchPolicyTests {

    private let policy = FetchPolicy.default

    // MARK: - Backoff

    @Test("backoff doubles with each attempt")
    func backoffDoubles() {
        func delay(_ attempt: Int) -> Double {
            FetchPolicyMath.backoffDelay(attempt: attempt, policy: policy, jitter: 0).totalSeconds
        }
        #expect(delay(0) == 1)
        #expect(delay(1) == 2)
        #expect(delay(2) == 4)
    }

    @Test("backoff stops growing at the cap")
    func backoffIsCapped() {
        let far = FetchPolicyMath.backoffDelay(attempt: 20, policy: policy, jitter: 0).totalSeconds
        #expect(far == policy.maxBackoff.totalSeconds)
    }

    /// Without jitter every client that was rate limited at the same moment retries at the same
    /// moment, which is how a queue of polite clients becomes a thundering herd.
    @Test("jitter stays inside the configured fraction", arguments: [-1.0, -0.5, 0.0, 0.5, 1.0])
    func jitterIsBounded(_ jitter: Double) {
        let nominal = policy.baseBackoff.totalSeconds
        let limit = nominal * policy.jitterFraction
        let value = FetchPolicyMath.backoffDelay(attempt: 0, policy: policy, jitter: jitter).totalSeconds

        #expect(abs(value - nominal) <= limit + 0.0001)
        #expect(value >= 0)
    }

    // MARK: - Retry-After

    @Test("reads Retry-After given as a number of seconds", arguments: [
        ("120", 120.0), ("5", 5.0), ("  30  ", 30.0), ("0", 0.0),
    ])
    func retryAfterSeconds(_ header: String, _ expected: Double) {
        let result = FetchPolicyMath.retryAfter(from: header, now: Date())
        #expect(result?.totalSeconds == expected)
    }

    /// Both forms are legal HTTP and both appear in the wild. Handling only the numeric form would
    /// quietly ignore the instruction from a meaningful number of servers.
    @Test("reads Retry-After given as an HTTP date")
    func retryAfterHTTPDate() throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        let now = try #require(formatter.date(from: "Wed, 21 Oct 2026 07:28:00 GMT"))
        let result = try #require(
            FetchPolicyMath.retryAfter(from: "Wed, 21 Oct 2026 07:28:30 GMT", now: now)
        )
        #expect(result.totalSeconds == 30)
    }

    @Test("ignores an unusable Retry-After rather than guessing", arguments: ["", "   ", "soon", "-5"])
    func retryAfterRejectsJunk(_ header: String) {
        #expect(FetchPolicyMath.retryAfter(from: header, now: Date()) == nil)
    }

    @Test("a missing Retry-After yields nothing")
    func retryAfterMissing() {
        #expect(FetchPolicyMath.retryAfter(from: nil, now: Date()) == nil)
    }

    // MARK: - Retry decisions

    @Test("retries only statuses that could plausibly change", arguments: [
        (429, true), (503, true), (500, true), (502, true), (504, true), (408, true), (425, true),
        // A refusal is not a temporary condition. Retrying it is how a well-behaved client becomes
        // a nuisance, and there is no legitimate way past a 403 that isn't evasion.
        (401, false), (403, false), (404, false), (400, false), (410, false), (422, false),
        (200, false), (301, false),
    ])
    func retryableStatuses(_ status: Int, _ expected: Bool) {
        #expect(FetchPolicyMath.isRetryable(status: status) == expected)
    }

    @Test("retries transient transport failures but not cancellation")
    func retryableTransportErrors() {
        #expect(FetchPolicyMath.isRetryable(transportError: URLError(.timedOut)))
        #expect(FetchPolicyMath.isRetryable(transportError: URLError(.networkConnectionLost)))
        #expect(!FetchPolicyMath.isRetryable(transportError: CancellationError()))
        #expect(!FetchPolicyMath.isRetryable(transportError: URLError(.badURL)))
    }

    // MARK: - Origins and keys

    @Test("groups by scheme, host, and effective port")
    func originGrouping() throws {
        func origin(_ string: String) throws -> FetchOrigin {
            let parsed = try #require(URL(string: string))
            return try #require(FetchOrigin(url: parsed))
        }

        #expect(try origin("https://example.com/a.png") == origin("https://EXAMPLE.com:443/b.jpg"))
        #expect(try origin("https://example.com/a.png") != origin("https://other.com/a.png"))
        #expect(try origin("https://example.com/a.png").port == 443)
    }

    /// Signed image URLs carry their signature in the query. Stripping or reordering it would
    /// break exactly the URLs that need the most care.
    @Test("keeps the query verbatim when identifying a request")
    func requestKeyKeepsQuery() throws {
        func key(_ string: String) throws -> FetchRequestKey {
            let parsed = try #require(URL(string: string))
            return try #require(FetchRequestKey(url: parsed, ignoringCache: false))
        }

        #expect(try key("https://cdn.example.com/i.png?token=a")
                != key("https://cdn.example.com/i.png?token=b"))
        #expect(try key("https://cdn.example.com/i.png?token=a").query == "token=a")
    }

    /// A refresh must not be satisfied by an ordinary request already in flight, or "refresh"
    /// would sometimes silently do nothing at all.
    @Test("a refresh is its own request key")
    func refreshIsItsOwnKey() throws {
        let url = try #require(URL(string: "https://example.com/i.png"))
        let plain = try #require(FetchRequestKey(url: url, ignoringCache: false))
        let refresh = try #require(FetchRequestKey(url: url, ignoringCache: true))
        #expect(plain != refresh)
    }
}
