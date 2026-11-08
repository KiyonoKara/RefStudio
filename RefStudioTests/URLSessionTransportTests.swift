import Testing
import Foundation
@testable import RefStudio

/// Serves canned responses so the transport can be exercised without a network.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    /// The body is delivered in chunks rather than as one blob.
    ///
    /// This matters for the byte-cap test: handing URLSession a single large `didLoad` means the
    /// transfer is over before the progress delegate can react, so cancellation would never be
    /// exercised and the test would pass without proving anything.
    nonisolated(unsafe) static var chunkSize = 4096

    nonisolated(unsafe) private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let responder = Self.responder else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        let response: HTTPURLResponse
        let data: Data
        do {
            (response, data) = try responder(request)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        var offset = 0
        func sendNext() {
            guard !stopped else { return }
            guard offset < data.count else {
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            let end = min(offset + Self.chunkSize, data.count)
            client?.urlProtocol(self, didLoad: data.subdata(in: offset..<end))
            offset = end
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.002) { sendNext() }
        }
        sendNext()
    }

    override func stopLoading() { stopped = true }
}

@Suite("URL session transport", .serialized)
struct URLSessionTransportTests {

    private func makeTransport(maxBytes: Int = 32 * 1024 * 1024) throws -> URLSessionTransport {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = LibraryStorage(root: root)
        try storage.createDirectories()

        let configuration = URLSessionTransport.makeConfiguration()
        configuration.protocolClasses = [StubURLProtocol.self]

        return URLSessionTransport(
            storage: storage,
            maxBytes: maxBytes,
            configuration: configuration
        )
    }

    private func respond(status: Int, headers: [String: String] = [:], body: Data) {
        StubURLProtocol.responder = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (response, body)
        }
    }

    private func url(_ string: String) throws -> URL {
        try #require(URL(string: string))
    }

    // MARK: - Success

    @Test("writes the body to a file and reports status and headers")
    func writesBodyToFile() async throws {
        let payload = Data("not really an image, but bytes".utf8)
        respond(status: 200, headers: ["Content-Type": "image/png"], body: payload)

        let transport = try makeTransport()
        let outcome = try await transport.fetch(try url("https://example.com/a.png"))

        #expect(outcome.statusCode == 200)
        let bodyURL = try #require(outcome.bodyURL)
        #expect(FileManager.default.fileExists(atPath: bodyURL.path))
        #expect(try Data(contentsOf: bodyURL) == payload)

        try? FileManager.default.removeItem(at: bodyURL)
    }

    @Test("lowercases header names so lookups are predictable")
    func lowercasesHeaders() async throws {
        respond(status: 200, headers: ["Content-Type": "image/png", "Retry-After": "12"], body: Data([0x01]))

        let transport = try makeTransport()
        let outcome = try await transport.fetch(try url("https://example.com/a.png"))

        #expect(outcome.headers["content-type"] == "image/png")
        #expect(outcome.headers["retry-after"] == "12")
        if let bodyURL = outcome.bodyURL { try? FileManager.default.removeItem(at: bodyURL) }
    }

    // MARK: - Byte cap

    /// The cap has to hold even when the server declares nothing, which is the case this stub
    /// produces: no `Content-Length`, so only the running total can enforce it.
    /// The rule, tested directly.
    ///
    /// **Coverage gap, stated rather than hidden:** the end-to-end path — URLSession invoking the
    /// progress delegate mid-transfer and the cancel actually aborting the download — is *not*
    /// covered here. A `URLProtocol` stub delivers bytes on its own schedule, so cancellation
    /// cannot be provoked reliably; the earlier version of this test passed or failed depending
    /// on timing. Verifying it needs a real server. The rule below is what the delegate applies.
    @Test("the byte cap is measured against bytes received, not bytes promised", arguments: [
        (0, false),
        (10_000, false),
        (10_001, true),
        (1_000_000, true),
    ])
    func byteCapRule(_ written: Int64, _ expected: Bool) {
        #expect(URLSessionTransport.exceedsByteLimit(totalBytesWritten: written, maxBytes: 10_000) == expected)
    }

    @Test("a body within the cap is fetched normally")
    func acceptsBodyWithinCap() async throws {
        let payload = Data(repeating: 0x41, count: 4_000)
        respond(status: 200, headers: [:], body: payload)

        let transport = try makeTransport(maxBytes: 10_000)
        let outcome = try await transport.fetch(try url("https://example.com/small.png"))

        #expect(outcome.statusCode == 200)
        let bodyURL = try #require(outcome.bodyURL)
        #expect(try Data(contentsOf: bodyURL).count == 4_000)
        try? FileManager.default.removeItem(at: bodyURL)
    }

    // MARK: - Non-success

    @Test("does not stage a body for a non-success status")
    func skipsBodyOnFailure() async throws {
        respond(status: 404, headers: ["Content-Type": "text/html"], body: Data("<html>nope</html>".utf8))

        let transport = try makeTransport()
        let outcome = try await transport.fetch(try url("https://example.com/missing.png"))

        #expect(outcome.statusCode == 404)
        #expect(outcome.bodyURL == nil)
        // The declared type is reported, not trusted — the decoder decides what a file is.
        #expect(outcome.headers["content-type"] == "text/html")
    }

    // MARK: - Post-connect verification

    /// The peer address `URLSession` actually connected to is checked after the fact. This is the
    /// honest mitigation for DNS rebinding: it detects the attempt rather than preventing it.
    @Test("classifies the peer address the session actually connected to", arguments: [
        ("93.184.216.34:443", nil as URLRejection?),
        ("[2606:2800:220:1:248:1893:25c8:1946]:443", nil),
        ("127.0.0.1:443", .nonPublicAddress("127.0.0.1")),
        ("10.0.0.5:8080", .nonPublicAddress("10.0.0.5")),
        ("192.168.1.10:443", .nonPublicAddress("192.168.1.10")),
        ("169.254.169.254:80", .nonPublicAddress("169.254.169.254")),
        ("[::1]:443", .nonPublicAddress("::1")),
        ("[fe80::1]:443", .nonPublicAddress("fe80::1")),
        ("[::ffff:127.0.0.1]:443", .nonPublicAddress("::ffff:127.0.0.1")),
        // An unparseable address is not evidence of anything, so it is not treated as evidence.
        ("unknown", nil),
    ])
    func classifiesPeerAddress(_ address: String, _ expected: URLRejection?) {
        #expect(URLSessionTransport.rejectionForPeerAddress(address, policy: RemoteURLPolicy()) == expected)
    }

    // MARK: - Session configuration

    @Test("the session carries no shared browser state")
    func sessionIsIsolated() {
        let configuration = URLSessionTransport.makeConfiguration()

        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache?.diskCapacity == 0)
    }

    // MARK: - Redaction

    @Test("a URL is described without its query, so signatures never reach a log")
    func redactsSignedQueries() throws {
        let signed = try url("https://cdn.example.com/img.png?token=secret123&sig=abc")

        #expect(!signed.redacted.contains("secret123"))
        #expect(!signed.redacted.contains("sig"))
        #expect(signed.redacted == "https://cdn.example.com/img.png")
    }

    @Test("redaction also removes embedded credentials")
    func redactsCredentials() throws {
        let withCredentials = try url("https://user:hunter2@example.com/img.png")

        #expect(!withCredentials.redacted.contains("hunter2"))
        #expect(!withCredentials.redacted.contains("user"))
    }
}
