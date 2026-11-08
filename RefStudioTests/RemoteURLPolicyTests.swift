import Testing
import Foundation
@testable import RefStudio

/// Tests for the rules that stand between a pasted string and a request made from the user's
/// device. Table-driven on purpose: each row is one rule, and adding a rule means adding a row.
@Suite("Remote URL policy")
struct RemoteURLPolicyTests {

    private let policy = RemoteURLPolicy()

    private func url(_ string: String) throws -> URL {
        try #require(URL(string: string), "test fixture is not a URL: \(string)")
    }

    // MARK: - Accepted

    @Test("accepts ordinary public HTTPS URLs", arguments: [
        "https://example.com/cat.png",
        "https://cdn.example.co.jp/images/1234.jpg",
        "https://example.com:443/cat.png",
        "https://93.184.216.34/img.png",
        "https://[2606:2800:220:1:248:1893:25c8:1946]/img.png",
        "https://example.com./cat.png",
        "https://EXAMPLE.com/cat.png",
    ])
    func accepts(_ input: String) throws {
        #expect(policy.check(try url(input)) == nil)
    }

    /// Signed image URLs depend on their query, so it must survive validation untouched.
    @Test("keeps signed query parameters intact")
    func preservesQuery() throws {
        let signed = "https://cdn.example.com/img.png?token=abc123&expires=99&sig=xyz"
        #expect(policy.check(try url(signed)) == nil)
        #expect(try url(signed).query()?.contains("token=abc123") == true)
    }

    // MARK: - Refused

    @Test("refuses URLs that should never be fetched", arguments: [
        ("http://example.com/a.png", URLRejection.unsupportedScheme("http")),
        ("ftp://example.com/a.png", URLRejection.unsupportedScheme("ftp")),
        ("file:///etc/passwd", URLRejection.unsupportedScheme("file")),
        ("example.com/a.png", URLRejection.notAURL),

        ("https://user:pass@example.com/a.png", URLRejection.embeddedCredentials),
        ("https://user@example.com/a.png", URLRejection.embeddedCredentials),

        ("https://example.com:8080/a.png", URLRejection.disallowedPort(8080)),
        ("https://example.com:22/a.png", URLRejection.disallowedPort(22)),

        ("https://127.0.0.1/a.png", URLRejection.nonPublicAddress("127.0.0.1")),
        ("https://10.0.0.5/a.png", URLRejection.nonPublicAddress("10.0.0.5")),
        ("https://192.168.1.1/a.png", URLRejection.nonPublicAddress("192.168.1.1")),
        ("https://172.16.0.1/a.png", URLRejection.nonPublicAddress("172.16.0.1")),
        ("https://172.31.255.254/a.png", URLRejection.nonPublicAddress("172.31.255.254")),
        ("https://169.254.169.254/latest/meta-data/", URLRejection.nonPublicAddress("169.254.169.254")),
        ("https://0.0.0.0/a.png", URLRejection.nonPublicAddress("0.0.0.0")),
        ("https://100.64.0.1/a.png", URLRejection.nonPublicAddress("100.64.0.1")),
        ("https://224.0.0.1/a.png", URLRejection.nonPublicAddress("224.0.0.1")),
        ("https://255.255.255.255/a.png", URLRejection.nonPublicAddress("255.255.255.255")),

        ("https://[::1]/a.png", URLRejection.nonPublicAddress("::1")),
        ("https://[::]/a.png", URLRejection.nonPublicAddress("::")),
        ("https://[fe80::1]/a.png", URLRejection.nonPublicAddress("fe80::1")),
        ("https://[fc00::1]/a.png", URLRejection.nonPublicAddress("fc00::1")),
        ("https://[ff02::1]/a.png", URLRejection.nonPublicAddress("ff02::1")),
        ("https://[::ffff:127.0.0.1]/a.png", URLRejection.nonPublicAddress("::ffff:127.0.0.1")),

        ("https://localhost/a.png", URLRejection.localHostname("localhost")),
        ("https://LOCALHOST/a.png", URLRejection.localHostname("localhost")),
        ("https://printer.local/a.png", URLRejection.localHostname("printer.local")),
        ("https://router.internal/a.png", URLRejection.localHostname("router.internal")),
    ])
    func refuses(_ input: String, _ expected: URLRejection) throws {
        #expect(policy.check(try url(input)) == expected)
    }

    /// Bare-number and abbreviated hosts are the way around an address check. Most resolvers read
    /// `2130706433` as 127.0.0.1 and `127.1` as 127.0.0.1, but neither parses as a dotted quad —
    /// so without an explicit rule they would pass as ordinary hostnames.
    @Test("refuses numeric hosts in ambiguous forms", arguments: [
        ("https://2130706433/a.png", URLRejection.ambiguousNumericHost("2130706433")),
        ("https://127.1/a.png", URLRejection.ambiguousNumericHost("127.1")),
        ("https://192.168.1/a.png", URLRejection.ambiguousNumericHost("192.168.1")),
        // The octal-vs-decimal trap. `inet_pton` on Darwin reads this as decimal 177.0.0.1 — a
        // public address — while resolvers that read leading zeros as octal see 127.0.0.1. The
        // only safe answer is to refuse it rather than disagree with the resolver.
        ("https://0177.0.0.1/a.png", URLRejection.ambiguousNumericHost("0177.0.0.1")),
        ("https://127.0.0.01/a.png", URLRejection.ambiguousNumericHost("127.0.0.01")),
        ("https://010.0.0.1/a.png", URLRejection.ambiguousNumericHost("010.0.0.1")),
        ("https://192.168.01.1/a.png", URLRejection.ambiguousNumericHost("192.168.01.1")),
    ])
    func refusesAmbiguousNumericHosts(_ input: String, _ expected: URLRejection) throws {
        #expect(policy.check(try url(input)) == expected)
    }

    // MARK: - Redirects

    @Test("refuses to downgrade from https to http")
    func refusesInsecureRedirect() throws {
        let rejection = policy.checkRedirect(
            from: try url("https://example.com/a.png"),
            to: try url("http://example.com/a.png"),
            hop: 1
        )
        #expect(rejection == .insecureRedirect)
    }

    /// Every hop is a new request to a new host. Trusting the first verdict is how a validated
    /// URL becomes an unvalidated one.
    @Test("re-validates the destination of every hop")
    func revalidatesRedirectDestination() throws {
        let rejection = policy.checkRedirect(
            from: try url("https://example.com/a.png"),
            to: try url("https://192.168.1.1/internal.png"),
            hop: 1
        )
        #expect(rejection == .nonPublicAddress("192.168.1.1"))
    }

    @Test("allows a redirect that stays on a public https host")
    func allowsSafeRedirect() throws {
        let rejection = policy.checkRedirect(
            from: try url("https://example.com/a.png"),
            to: try url("https://cdn.example.com/a.png"),
            hop: 1
        )
        #expect(rejection == nil)
    }

    @Test("gives up after too many hops")
    func refusesEndlessRedirects() throws {
        let rejection = policy.checkRedirect(
            from: try url("https://example.com/a.png"),
            to: try url("https://example.com/b.png"),
            hop: policy.maxRedirects + 1
        )
        #expect(rejection == .tooManyRedirects(policy.maxRedirects + 1))
    }

    // MARK: - Address classification

    /// Boundary checks on the range logic itself, since an off-by-one in a CIDR test is exactly
    /// the kind of bug that silently opens a private network.
    @Test("classifies private ranges at their boundaries", arguments: [
        ("9.255.255.255", true),
        ("10.0.0.0", false),
        ("10.255.255.255", false),
        ("11.0.0.0", true),
        ("172.15.255.255", true),
        ("172.16.0.0", false),
        ("172.31.255.255", false),
        ("172.32.0.0", true),
        ("192.167.255.255", true),
        ("192.168.0.0", false),
        ("192.169.0.0", true),
        ("8.8.8.8", true),
        ("1.1.1.1", true),
    ])
    func ipv4Boundaries(_ host: String, _ expectedPublic: Bool) throws {
        let octets = try #require(host.split(separator: ".").compactMap { UInt8($0) } as [UInt8]?)
        #expect(octets.count == 4)
        #expect(RemoteURLPolicy.ipv4IsPublic(octets) == expectedPublic)
    }

    // MARK: - Messages

    @Test("every rejection explains itself in plain language")
    func rejectionsAreExplainable() {
        let all: [URLRejection] = [
            .notAURL,
            .unsupportedScheme("http"),
            .embeddedCredentials,
            .disallowedPort(8080),
            .missingHost,
            .ambiguousNumericHost("2130706433"),
            .nonPublicAddress("10.0.0.1"),
            .localHostname("localhost"),
            .insecureRedirect,
            .tooManyRedirects(6),
        ]

        for rejection in all {
            #expect(!rejection.message.isEmpty)
            // A message that only restates the case name is not a message.
            #expect(rejection.message.count > 15)
        }
    }
}
