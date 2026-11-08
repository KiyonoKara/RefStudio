import Foundation
import Darwin

/// Why a URL was refused.
///
/// Cases carry the offending value so the UI can say *what* was wrong rather than "invalid URL",
/// which tells the user nothing about what to do next.
nonisolated enum URLRejection: Error, Equatable {
    case notAURL
    case unsupportedScheme(String)
    case embeddedCredentials
    case disallowedPort(Int)
    case missingHost
    /// A host written as a bare number, or an abbreviated form like `127.1`. Most resolvers read
    /// these as an IP address, so treating them as ordinary names would be a way straight past
    /// the private-address check.
    case ambiguousNumericHost(String)
    case nonPublicAddress(String)
    case localHostname(String)
    case insecureRedirect
    case tooManyRedirects(Int)
}

nonisolated extension URLRejection {
    /// Plain language for the capture surface.
    var message: String {
        switch self {
        case .notAURL:
            return "That doesn't look like a web address."
        case .unsupportedScheme(let scheme):
            return "\(scheme) links aren't supported. Only https works."
        case .embeddedCredentials:
            return "That address contains a username or password. Remove it and try again."
        case .disallowedPort(let port):
            return "Port \(port) isn't supported. Only the standard https port works."
        case .missingHost:
            return "That address has no website in it."
        case .ambiguousNumericHost(let host):
            return "\(host) is not a public address."
        case .nonPublicAddress(let host):
            return "\(host) is a private or local address, so it can't be fetched."
        case .localHostname(let host):
            return "\(host) is a local address, so it can't be fetched."
        case .insecureRedirect:
            return "That link redirects to an insecure address, so it was stopped."
        case .tooManyRedirects(let count):
            return "That link redirects too many times (\(count))."
        }
    }
}

/// Decides whether a URL is acceptable to fetch, and whether a redirect may be followed.
///
/// **Deliberately pure.** It takes a URL and returns a verdict, with no networking, no DNS, and no
/// state. That is what makes every rule here unit-testable — and these are the rules standing
/// between a pasted string and a request made from the user's own device, so they should be
/// provable rather than plausible.
///
/// ## What this can and cannot do
///
/// It validates the URL *as written*. It cannot validate what the hostname resolves to, because
/// resolution happens inside `URLSession` at connect time and is not something a pure function can
/// see. A hostile domain can therefore pass this check and later resolve to a private address —
/// DNS rebinding. The mitigation for that is post-connect verification in the fetch layer, and
/// even then it detects the attempt rather than preventing it. **This type does not make fetching
/// safe on its own, and should not be described as if it does.**
nonisolated struct RemoteURLPolicy {

    /// HTTPS only. A plaintext request is refused outright rather than silently upgraded, because
    /// an upgrade that fails later is harder to explain than a refusal now.
    var allowedScheme = "https"

    /// The standard HTTPS port. There is no legitimate case for a nonstandard one yet, and a
    /// strange port is a strong signal that this is not an ordinary image host.
    var allowedPort = 443

    /// Redirect hops allowed before giving up. Each hop is re-validated.
    var maxRedirects = 5

    // MARK: - Entry points

    /// Returns `nil` when the URL may be fetched.
    func check(_ url: URL) -> URLRejection? {
        guard let scheme = url.scheme?.lowercased() else { return .notAURL }
        guard scheme == allowedScheme else { return .unsupportedScheme(scheme) }

        guard let rawHost = url.host, !rawHost.isEmpty else { return .missingHost }

        // Credentials in a URL are a phishing shape, and no image host needs them.
        if url.user != nil || url.password != nil { return .embeddedCredentials }

        // `URL.port` is nil when the port is the scheme default, so an explicit ":443" is
        // indistinguishable from no port at all — which is exactly what we want.
        if let port = url.port, port != allowedPort { return .disallowedPort(port) }

        return checkHost(rawHost)
    }

    /// Validates one redirect hop.
    ///
    /// Every hop is re-checked from scratch: a redirect is a new request to a new host, and
    /// trusting the original verdict is how a validated URL turns into an unvalidated one.
    func checkRedirect(from source: URL, to destination: URL, hop: Int) -> URLRejection? {
        guard hop <= maxRedirects else { return .tooManyRedirects(hop) }

        // An HTTPS request must never be downgraded. Checked before anything else so a redirect
        // to plaintext is refused even if the destination is otherwise unremarkable.
        if source.scheme?.lowercased() == allowedScheme,
           destination.scheme?.lowercased() != allowedScheme {
            return .insecureRedirect
        }

        return check(destination)
    }

    // MARK: - Host rules

    private func checkHost(_ rawHost: String) -> URLRejection? {
        // A trailing dot is the fully-qualified form of the same name ("example.com." ==
        // "example.com"), so it is stripped rather than treated as a different host.
        var host = rawHost.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return .missingHost }

        // A host made only of digits and dots is an IP address in *some* spelling, and the
        // spelling decides which one. `0177.0.0.1` is 177.0.0.1 to a parser that reads leading
        // zeros as decimal and 127.0.0.1 to one that reads them as octal — and that disagreement
        // is the vulnerability, not a detail. `2130706433` and `127.1` are further spellings of
        // 127.0.0.1 that most resolvers accept.
        //
        // So only the unambiguous dotted-quad form is accepted. Everything else is refused
        // rather than guessed at, because guessing means disagreeing with the resolver.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            guard let octets = Self.strictIPv4(host) else { return .ambiguousNumericHost(host) }
            return Self.ipv4IsPublic(octets) ? nil : .nonPublicAddress(host)
        }

        if let bytes = Self.ipv6Bytes(host) {
            return Self.ipv6IsPublic(bytes) ? nil : .nonPublicAddress(host)
        }

        if Self.isLocalHostname(host) { return .localHostname(host) }

        // A name that isn't obviously local is allowed here and resolved later. See the note on
        // DNS rebinding above: this is not a guarantee about where the connection ends up.
        return nil
    }

    private static func isLocalHostname(_ host: String) -> Bool {
        let localSuffixes = [".localhost", ".local", ".internal", ".home.arpa"]
        if host == "localhost" { return true }
        return localSuffixes.contains { host.hasSuffix($0) }
    }

    // MARK: - Address parsing

    /// Parses the dotted-quad form only, and refuses leading zeros.
    ///
    /// Deliberately not `inet_pton`: on Darwin that reads `0177.0.0.1` as decimal 177.0.0.1, while
    /// resolvers that treat a leading zero as octal read it as 127.0.0.1. Accepting it would mean
    /// approving a public address and connecting to a loopback one.
    static func strictIPv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }

        var octets: [UInt8] = []
        for part in parts {
            guard !part.isEmpty,
                  part.count <= 3,
                  part.allSatisfy(\.isNumber),
                  part.count == 1 || part.first != "0",
                  let value = UInt8(part) else { return nil }
            octets.append(value)
        }
        return octets
    }

    /// IPv6 uses `inet_pton` because its spelling is unambiguous — there are no competing octal
    /// readings — and the compressed forms are genuinely fiddly to parse by hand.

    /// Internal rather than private: the transport reuses this to classify the address it
    /// actually connected to, and two implementations of IPv6 parsing would be one too many.
    static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0.prefix(16)) }
    }

    // MARK: - Address classification

    static func ipv4IsPublic(_ o: [UInt8]) -> Bool {
        guard o.count == 4 else { return false }
        let a = o[0], b = o[1]

        if a == 0 { return false }                                  // 0.0.0.0/8 "this network"
        if a == 10 { return false }                                 // 10.0.0.0/8 private
        if a == 127 { return false }                                // 127.0.0.0/8 loopback
        if a == 169 && b == 254 { return false }                    // 169.254.0.0/16 link-local
        if a == 172 && (16...31).contains(b) { return false }       // 172.16.0.0/12 private
        if a == 192 && b == 168 { return false }                    // 192.168.0.0/16 private
        if a == 192 && b == 0 { return false }                      // 192.0.0.0/24 protocol assignments
        if a == 100 && (64...127).contains(b) { return false }      // 100.64.0.0/10 carrier NAT
        if a == 198 && (18...19).contains(b) { return false }       // 198.18.0.0/15 benchmarking
        if a >= 224 { return false }                                // multicast, reserved, broadcast

        return true
    }

    static func ipv6IsPublic(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }

        if bytes.allSatisfy({ $0 == 0 }) { return false }           // :: unspecified
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return false }  // ::1 loopback

        // ::ffff:a.b.c.d — an IPv4 address wearing an IPv6 costume. Classified as the IPv4
        // address it is, or 127.0.0.1 would arrive here looking perfectly public.
        if bytes[0..<10].allSatisfy({ $0 == 0 }), bytes[10] == 0xff, bytes[11] == 0xff {
            return ipv4IsPublic(Array(bytes[12..<16]))
        }

        if (bytes[0] & 0xfe) == 0xfc { return false }               // fc00::/7 unique local
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return false }  // fe80::/10 link-local
        if bytes[0] == 0xff { return false }                        // ff00::/8 multicast
        if bytes[0] == 0x20, bytes[1] == 0x01, bytes[2] == 0x0d, bytes[3] == 0xb8 { return false } // 2001:db8::/32 documentation

        return true
    }
}
