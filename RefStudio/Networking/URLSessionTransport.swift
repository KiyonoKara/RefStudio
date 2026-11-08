import Foundation

/// The real network transport.
///
/// This is the only place in the app that talks to a remote host. It is deliberately thin: it
/// moves bytes and reports what happened. Every *policy* decision — how many at once, when to
/// retry, when to give up — belongs to `RequestCoordinator`, and every *validation* decision
/// belongs to `RemoteURLPolicy` and `AttachmentStore`.
///
/// ## What it does about the things that matter
///
/// - **No shared browser state.** An ephemeral session with cookies, credential storage, and
///   disk caching switched off, so a fetch here cannot pick up or leave behind anything from
///   Safari or another app.
/// - **Redirects are checked before they are followed**, one hop at a time, and a refusal stops
///   the chain rather than being reported afterwards.
/// - **The byte cap is enforced while receiving**, by cancelling the task from the progress
///   delegate. A server that declares no length, or lies about it, is still capped.
/// - **The body goes to a file**, never into memory.
///
/// ## What it cannot do
///
/// `URLSession` resolves the hostname and opens the connection itself, so a name can pass every
/// check and still resolve to a private address — DNS rebinding. The mitigation here is
/// **post-connect verification**: the peer address is read from the task metrics afterwards and a
/// non-public address causes the response to be discarded. That detects the attempt; it does not
/// prevent it, because by then the request has been sent. Stated plainly rather than dressed up.
nonisolated final class URLSessionTransport {

    private let storage: LibraryStorage
    private let policy: RemoteURLPolicy
    private let maxBytes: Int64
    private let session: URLSession

    init(
        storage: LibraryStorage,
        policy: RemoteURLPolicy = RemoteURLPolicy(),
        fetchPolicy: FetchPolicy = .default,
        maxBytes: Int = 32 * 1024 * 1024,
        configuration: URLSessionConfiguration? = nil
    ) {
        self.storage = storage
        self.policy = policy
        self.maxBytes = Int64(maxBytes)

        let config = configuration ?? Self.makeConfiguration(fetchPolicy: fetchPolicy)
        self.session = URLSession(configuration: config)
    }

    /// A session with no shared state.
    ///
    /// `ephemeral` already avoids the disk cache and cookie store, but the cookie settings are
    /// set explicitly anyway: relying on a default to be the security boundary is how it stops
    /// being one after an OS update.
    static func makeConfiguration(fetchPolicy: FetchPolicy = .default) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 0)
        config.requestCachePolicy = .useProtocolCachePolicy
        config.timeoutIntervalForRequest = fetchPolicy.requestTimeout.totalSeconds
        config.timeoutIntervalForResource = fetchPolicy.operationTimeout.totalSeconds
        config.waitsForConnectivity = false
        return config
    }

    // MARK: - Fetching

    /// Fetches one URL. Validation of the URL itself happens before this is called.
    func fetch(_ url: URL, ignoringCache: Bool = false) async throws -> FetchOutcome {
        var request = URLRequest(url: url)
        if ignoringCache { request.cachePolicy = .reloadIgnoringLocalCacheData }

        // No HEAD preflight. It would double the request count to learn something the GET
        // response tells us anyway.
        let delegate = TransportDelegate(policy: policy, maxBytes: maxBytes)

        let downloadedURL: URL
        let response: URLResponse
        do {
            (downloadedURL, response) = try await session.download(for: request, delegate: delegate)
        } catch {
            if delegate.didExceedByteLimit {
                throw ImageImportError.tooLarge(maxBytes > Int.max ? Int.max : Int(maxBytes))
            }
            throw FetchError.transport(Self.describe(error, for: url))
        }

        guard let http = response as? HTTPURLResponse else {
            throw FetchError.transport("response was not HTTP for \(url.redacted)")
        }

        // A refused redirect comes back as the 3xx response itself, since we told the session not
        // to follow it. Reporting it as a redirect would be misleading.
        if let rejection = delegate.redirectRejection {
            throw FetchError.transport(rejection.message)
        }

        // Post-connect verification. If metrics named a peer on a private network, the name
        // resolved somewhere it should not have and the body is not to be trusted or kept.
        if let address = delegate.remoteAddress,
           let rejection = Self.rejectionForPeerAddress(address, policy: policy) {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw FetchError.transport(rejection.message)
        }

        let headers = Self.lowercasedHeaders(from: http)

        // Non-success responses are not downloaded. There is no reason to move a 404's error page
        // onto disk, and the status and headers are all the caller needs.
        guard (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: downloadedURL)
            return FetchOutcome(
                statusCode: http.statusCode,
                headers: headers,
                bodyURL: nil,
                finalURL: http.url ?? url
            )
        }

        // URLSession owns its download location and may remove it, so the file is moved somewhere
        // the caller controls.
        let destination = storage.temporaryDirectory
            .appendingPathComponent("download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: downloadedURL, to: destination)
        } catch {
            throw FetchError.transport("could not stage the downloaded file")
        }

        return FetchOutcome(
            statusCode: http.statusCode,
            headers: headers,
            bodyURL: destination,
            finalURL: http.url ?? url
        )
    }

    // MARK: - Helpers

    /// The byte-cap rule, separated so it can be tested on its own.
    ///
    /// `totalBytesExpectedToWrite` is deliberately not consulted: it is server-supplied and may be
    /// missing (`-1`) or simply wrong. The check is against bytes actually received, which is the
    /// only number the server cannot lie about.
    static func exceedsByteLimit(totalBytesWritten: Int64, maxBytes: Int64) -> Bool {
        totalBytesWritten > maxBytes
    }

    static func lowercasedHeaders(from response: HTTPURLResponse) -> [String: String] {
        var headers: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            guard let name = key as? String, let text = value as? String else { continue }
            headers[name.lowercased()] = text
        }
        return headers
    }

    /// Classifies the peer `URLSession` actually connected to.
    ///
    /// `remoteAddress` looks like `93.184.216.34:443` or `[2606:2800::1]:443`, so the port is
    /// stripped before the address is classified.
    static func rejectionForPeerAddress(_ address: String, policy: RemoteURLPolicy) -> URLRejection? {
        var host = address
        if host.hasPrefix("["), let closing = host.firstIndex(of: "]") {
            host = String(host[host.index(after: host.startIndex)..<closing])
        } else if let colon = host.lastIndex(of: ":") {
            host = String(host[host.startIndex..<colon])
        }

        if let octets = RemoteURLPolicy.strictIPv4(host) {
            return RemoteURLPolicy.ipv4IsPublic(octets) ? nil : .nonPublicAddress(host)
        }
        if let bytes = RemoteURLPolicy.ipv6Bytes(host) {
            return RemoteURLPolicy.ipv6IsPublic(bytes) ? nil : .nonPublicAddress(host)
        }
        // An unparseable address is not evidence of anything, so it is not treated as one.
        return nil
    }

    /// A description that never includes the query string.
    private static func describe(_ error: Error, for url: URL) -> String {
        guard let urlError = error as? URLError else {
            return "\(url.redacted) — \(error.localizedDescription)"
        }
        let reason: String
        switch urlError.code {
        case .timedOut: reason = "timed out"
        case .cannotFindHost, .dnsLookupFailed: reason = "could not be found"
        case .cannotConnectToHost: reason = "refused the connection"
        case .notConnectedToInternet: reason = "no internet connection"
        case .secureConnectionFailed, .serverCertificateUntrusted: reason = "the secure connection failed"
        case .cancelled: reason = "was cancelled"
        default: reason = urlError.localizedDescription
        }
        return "\(url.redacted) — \(reason)"
    }
}

/// Carries the per-request decisions `URLSession` asks a delegate to make.
///
/// One instance per request, so the redirect count is naturally per-request. State is lock-guarded
/// because the delegate methods arrive on a background delegate queue while the caller reads the
/// results from an async context.
private final class TransportDelegate: NSObject, URLSessionTaskDelegate {

    let policy: RemoteURLPolicy
    let maxBytes: Int64

    private let lock = NSLock()
    private var hops = 0
    private var exceeded = false
    private var rejection: URLRejection?
    private var address: String?

    init(policy: RemoteURLPolicy, maxBytes: Int64) {
        self.policy = policy
        self.maxBytes = maxBytes
    }

    var didExceedByteLimit: Bool { lock.withLock { exceeded } }
    var redirectRejection: URLRejection? { lock.withLock { rejection } }
    var remoteAddress: String? { lock.withLock { address } }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let hop = lock.withLock { hops += 1; return hops }
        let source = task.currentRequest?.url ?? response.url

        guard let source, let destination = request.url else {
            completionHandler(nil)
            return
        }

        if let refusal = policy.checkRedirect(from: source, to: destination, hop: hop) {
            lock.withLock { rejection = refusal }
            // Passing nil declines to follow. The chain stops here rather than continuing and
            // being reported afterwards.
            completionHandler(nil)
        } else {
            completionHandler(request)
        }
    }

    /// The real byte cap. `totalBytesExpectedToWrite` is untrusted and may be `-1`, so the check
    /// is against bytes actually received.
    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard URLSessionTransport.exceedsByteLimit(
            totalBytesWritten: totalBytesWritten, maxBytes: maxBytes
        ) else { return }
        lock.withLock { exceeded = true }
        downloadTask.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let remote = metrics.transactionMetrics.last?.remoteAddress else { return }
        lock.withLock { address = remote }
    }
}

private extension NSLock {
    func withLock<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
