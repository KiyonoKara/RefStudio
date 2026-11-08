import Foundation

extension Duration {
    /// Seconds as a `Double`, for arithmetic. `Duration` stores seconds and attoseconds
    /// separately, which is precise but awkward to compute with.
    /// `nonisolated` because this is arithmetic, and the project's
    /// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` would otherwise put it behind the main actor
    /// and make it unreachable from the fetch actor.
    nonisolated var totalSeconds: Double {
        let (seconds, attoseconds) = components
        return Double(seconds) + Double(attoseconds) / 1e18
    }
}

/// How the app behaves as a client of websites it does not control.
///
/// **Every number here is a product decision, not a claim about any particular website.** There is
/// no universal safe rate, and this type does not pretend to find one. The values are deliberately
/// conservative because the cost of being wrong is a user who gets blocked, while the benefit of
/// being aggressive is a few seconds.
///
/// Nothing here can *guarantee* a site will not block you. Client-side throttling reduces the
/// chance; it cannot remove it.
nonisolated struct FetchPolicy: Sendable {
    /// Requests in flight across the whole app.
    var globalConcurrency = 4

    /// Requests in flight to one origin.
    var perOriginConcurrency = 2

    /// Minimum gap between requests to the same origin.
    var minimumSpacing = Duration.milliseconds(300)

    /// Beyond this, requests are refused rather than queued indefinitely. A queue with no ceiling
    /// is a memory leak wearing a friendly name.
    var maxQueuedRequests = 32

    /// Attempts after the first.
    var maxRetries = 3

    var baseBackoff = Duration.seconds(1)
    var maxBackoff = Duration.seconds(30)

    /// Fraction of a backoff delay that is randomised. Without it, every client that was rate
    /// limited at the same moment retries at the same moment.
    var jitterFraction = 0.2

    /// Applied to an origin after it tells us to slow down.
    var rateLimitCooldown = Duration.seconds(60)

    /// Ceiling on a single attempt.
    var requestTimeout = Duration.seconds(30)

    /// Ceiling on one operation including its retries.
    var operationTimeout = Duration.seconds(90)

    static let `default` = FetchPolicy()
}

/// Pure arithmetic for the fetch policy, separated from the actor so it can be tested directly
/// rather than through a concurrency scenario.
nonisolated enum FetchPolicyMath {

    /// Exponential backoff with optional jitter.
    ///
    /// `attempt` is zero-based, so 0 gives the base delay and each subsequent attempt doubles it,
    /// capped at `maxBackoff`. `jitter` is expected in `-1...1`; tests pass `0` for determinism
    /// and the coordinator passes a random value.
    static func backoffDelay(attempt: Int, policy: FetchPolicy, jitter: Double) -> Duration {
        let exponent = Double(max(0, attempt))
        let raw = policy.baseBackoff.totalSeconds * pow(2, exponent)
        let capped = min(raw, policy.maxBackoff.totalSeconds)
        let offset = capped * policy.jitterFraction * max(-1, min(1, jitter))
        return .seconds(max(0, capped + offset))
    }

    /// Parses a `Retry-After` header, which may be either a number of seconds or an HTTP date.
    ///
    /// Both forms are legal and both appear in the wild, so handling only the numeric form would
    /// quietly ignore the instruction from a meaningful number of servers.
    static func retryAfter(from header: String?, now: Date) -> Duration? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else {
            return nil
        }

        if let seconds = Int(header), seconds >= 0 {
            return .seconds(Double(seconds))
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"

        guard let date = formatter.date(from: header) else { return nil }
        return .seconds(max(0, date.timeIntervalSince(now)))
    }

    /// Whether a response status is worth trying again.
    ///
    /// Deliberately narrow. `401`, `403`, `404` and the rest of the client-error range are
    /// **never** retried: retrying a refusal is how a well-behaved client turns into a nuisance,
    /// and there is no legitimate way to get past a `403` that does not amount to evasion.
    static func isRetryable(status: Int) -> Bool {
        switch status {
        case 408, 425, 429: return true      // timeout, too early, rate limited
        case 500, 502, 503, 504: return true // server-side, plausibly transient
        default: return false
        }
    }

    /// Transport failures worth another attempt. A cancelled task is not one of them.
    static func isRetryable(transportError: Error) -> Bool {
        if transportError is CancellationError { return false }
        guard let urlError = transportError as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }
}

/// The part of a URL that rate limits are counted against: scheme, host, and effective port.
///
/// **This is per host, not per registrable domain.** Grouping `a.example.com` with
/// `b.example.com` would need a public suffix list, which we do not ship. The consequence is that
/// two subdomains of one site each get their own allowance, so the app is *more* permissive here
/// than a browser would be. Noted rather than hidden.
nonisolated struct FetchOrigin: Hashable, Sendable {
    let scheme: String
    let host: String
    let port: Int?

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? Self.defaultPort(for: scheme)
    }

    var displayName: String { host }

    private static func defaultPort(for scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }
}

/// Identifies one fetchable resource for the purpose of in-flight deduplication.
///
/// The query is kept **verbatim**. Signed image URLs depend on their query string, so stripping,
/// sorting, or normalising it would break exactly the URLs that need the most care.
nonisolated struct FetchRequestKey: Hashable, Sendable {
    let origin: FetchOrigin
    let path: String
    let query: String
    /// A refresh is deliberately a *different* key: it must not be satisfied by an ordinary
    /// request already in flight, or "refresh" would sometimes silently do nothing.
    let ignoringCache: Bool

    init?(url: URL, ignoringCache: Bool) {
        guard let origin = FetchOrigin(url: url) else { return nil }
        self.origin = origin
        self.path = url.path
        self.query = url.query ?? ""
        self.ignoringCache = ignoringCache
    }
}

/// One completed HTTP response, as the coordinator needs to see it.
nonisolated struct FetchOutcome: Sendable {
    let statusCode: Int
    /// Lowercased header names.
    ///
    /// `content-type` is here for the caller to *report*, never to trust — the decoder decides
    /// what a file actually is.
    let headers: [String: String]

    /// The response body, written to a temporary file.
    ///
    /// A file rather than `Data` so a large response never has to be held in memory, and so the
    /// import path can hand it straight to the same validator that handles local files.
    /// **The caller owns this file and must delete it.**
    let bodyURL: URL?

    let finalURL: URL

    init(statusCode: Int, headers: [String: String] = [:], bodyURL: URL? = nil, finalURL: URL) {
        self.statusCode = statusCode
        self.headers = headers
        self.bodyURL = bodyURL
        self.finalURL = finalURL
    }
}

nonisolated extension URL {
    /// A form safe to show a user or write to a log: scheme, host, and path only.
    ///
    /// Signed image URLs carry their signature in the query string, so logging one in full leaks
    /// a working credential into anything that later collects logs or crash reports.
    var redacted: String {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return "(unreadable url)"
        }
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        return components.string ?? "(unreadable url)"
    }
}

nonisolated enum FetchError: Error, Equatable {
    case notAURL
    /// Too many requests were already waiting. Refused rather than queued without limit.
    case queueFull
    case operationTimedOut
    case transport(String)
}
