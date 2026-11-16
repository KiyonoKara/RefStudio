import Testing
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@testable import RefStudio

@MainActor
@Suite("Remote image fetch")
struct RemoteImageFetcherTests {

    // MARK: - Fixtures

    private func makeStorage() throws -> LibraryStorage {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let storage = LibraryStorage(root: root)
        try storage.createDirectories()
        return storage
    }

    private func pngData(width: Int, height: Int) throws -> Data {
        let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )
        let image = try #require(context?.makeImage())
        let buffer = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return buffer as Data
    }

    /// Writes a body to a temp file and returns an outcome pointing at it, the way the real
    /// transport does.
    private func outcome(
        _ body: Data,
        status: Int = 200,
        in storage: LibraryStorage
    ) throws -> FetchOutcome {
        let url = storage.temporaryDirectory.appendingPathComponent("body-\(UUID().uuidString)")
        try body.write(to: url)
        return FetchOutcome(
            statusCode: status,
            headers: [:],
            bodyURL: url,
            finalURL: try #require(URL(string: "https://example.com/final.png"))
        )
    }

    private func makeFetcher(
        storage: LibraryStorage,
        respond: @escaping @Sendable (URL) async throws -> FetchOutcome
    ) -> RemoteImageFetcher {
        RemoteImageFetcher(
            storage: storage,
            coordinator: RequestCoordinator(
                perform: { url, _ in try await respond(url) },
                // No real waiting. A 429 retries with genuine backoff and a 60-second cooldown,
                // which turned this suite into a two-minute wait. The coordinator's own timing is
                // tested in RequestCoordinatorTests, where the sleeps are observed rather than
                // endured.
                sleep: { _ in },
                jitter: { 0 }
            )
        )
    }

    private func url(_ string: String) throws -> URL {
        try #require(URL(string: string))
    }

    // MARK: - Parsing

    @Test("accepts pasted text and supplies a missing scheme", arguments: [
        "https://example.com/cat.png",
        "  https://example.com/cat.png  ",
        "https://example.com/cat.png\n",
        "example.com/cat.png",
    ])
    func parsesPastedText(_ text: String) throws {
        let parsed = try #require(RemoteImageFetcher.parse(text))
        #expect(parsed.host == "example.com")
    }

    @Test("refuses text that is not an address", arguments: ["", "   ", "hello world", "not a link"])
    func refusesNonAddresses(_ text: String) {
        #expect(RemoteImageFetcher.parse(text) == nil)
    }

    // MARK: - Page detection

    @Test("recognises a web page", arguments: [
        "<!DOCTYPE html><html><body>hi</body></html>",
        "\n\n  <html lang=\"ja\">",
        "<?xml version=\"1.0\"?><html><body/></html>",
    ])
    func recognisesHTML(_ text: String) {
        #expect(RemoteImageFetcher.looksLikeHTML(Data(text.utf8)))
    }

    @Test("does not mistake other data for a page", arguments: ["", "\u{89}PNG", "GIF89a", "{\"json\": true}"])
    func doesNotOverclaimHTML(_ text: String) {
        #expect(!RemoteImageFetcher.looksLikeHTML(Data(text.utf8)))
    }

    // MARK: - End to end, with a stubbed transport

    @Test("imports a real image and deletes the downloaded file")
    func importsImage() async throws {
        let storage = try makeStorage()
        let response = try outcome(try pngData(width: 64, height: 32), in: storage)
        let bodyURL = try #require(response.bodyURL)

        let fetcher = makeFetcher(storage: storage) { _ in response }
        let result = await fetcher.fetch(try url("https://example.com/cat.png"))

        guard case .imported(let imported) = result else {
            Issue.record("expected an import, got \(result)")
            return
        }
        #expect(imported.pixelWidth == 64)
        #expect(imported.pixelHeight == 32)

        // The caller owns the downloaded file, so it must not survive.
        #expect(!FileManager.default.fileExists(atPath: bodyURL.path))
    }

    @Test("a page is offered as a bookmark rather than reported as a broken image")
    func offersBookmarkForPage() async throws {
        let storage = try makeStorage()
        let html = Data("<!DOCTYPE html><html><body>Not an image.</body></html>".utf8)
        let response = try outcome(html, in: storage)
        let bodyURL = try #require(response.bodyURL)

        let fetcher = makeFetcher(storage: storage) { _ in response }
        let result = await fetcher.fetch(try url("https://example.com/page"))

        #expect(result == .looksLikeWebPage(finalURL: response.finalURL))
        #expect(!FileManager.default.fileExists(atPath: bodyURL.path))
    }

    @Test("reports a server error in plain language")
    func reportsServerError() async throws {
        let storage = try makeStorage()
        let response = FetchOutcome(
            statusCode: 404,
            headers: [:],
            bodyURL: nil,
            finalURL: try url("https://example.com/gone.png")
        )

        let fetcher = makeFetcher(storage: storage) { _ in response }
        let result = await fetcher.fetch(try url("https://example.com/gone.png"))

        guard case .failed(let message) = result else {
            Issue.record("expected a failure, got \(result)")
            return
        }
        #expect(message.contains("wasn't found"))
    }

    @Test("separates a rate limit from a plain failure")
    func reportsRateLimit() async throws {
        let storage = try makeStorage()
        let response = FetchOutcome(
            statusCode: 429, headers: [:], bodyURL: nil,
            finalURL: try url("https://example.com/a.png")
        )

        let fetcher = makeFetcher(storage: storage) { _ in response }
        let result = await fetcher.fetch(try url("https://example.com/a.png"))

        #expect(result == .rateLimited(host: "example.com"))
    }

    /// The policy runs before anything touches the network, so a private address never becomes a
    /// request at all.
    @Test("refuses a non-public address without fetching")
    func refusesBeforeFetching() async throws {
        let storage = try makeStorage()
        let fetcher = makeFetcher(storage: storage) { _ in
            Issue.record("the transport should never have been called")
            return FetchOutcome(statusCode: 200, finalURL: URL(string: "https://example.com")!)
        }

        let result = await fetcher.fetch(try url("https://169.254.169.254/latest/meta-data/"))
        #expect(result == .rejected(.nonPublicAddress("169.254.169.254")))
    }

    @Test("a transport failure becomes a message, not a crash")
    func reportsTransportFailure() async throws {
        let storage = try makeStorage()
        let fetcher = makeFetcher(storage: storage) { _ in
            throw FetchError.transport("example.com — timed out")
        }

        let result = await fetcher.fetch(try url("https://example.com/slow.png"))

        #expect(result == .failed("example.com — timed out"))
    }
}
