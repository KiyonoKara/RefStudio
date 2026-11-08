import Foundation

/// Fetches a remote image and turns it into something the library can hold.
///
/// This owns **no policy of its own**. It is the seam that composes three things that already
/// exist and are already tested:
///
/// - `RemoteURLPolicy` decides whether a URL may be fetched at all.
/// - `RequestCoordinator` decides how the app behaves as a client.
/// - `AttachmentStore` decides what counts as a valid image.
///
/// Writing a fourth opinion here — a second validator, a second URL check — is exactly the kind
/// of duplication that lets two parts of an app disagree about what is safe.
@MainActor
struct RemoteImageFetcher {

    let storage: LibraryStorage
    let coordinator: RequestCoordinator
    var policy = RemoteURLPolicy()

    /// What happened to a pasted link.
    enum Outcome: Equatable {
        case imported(ImportedImage)

        /// The URL returned a web page. Recoverable: the caller can offer to save a bookmark
        /// instead. `finalURL` is where we *ended up* after redirects, which is the address worth
        /// bookmarking.
        case looksLikeWebPage(finalURL: URL)

        /// The site asked us to slow down. Separated from a plain failure because the UI shows it
        /// differently — this one resolves on its own, and saying so is more useful than an error.
        case rateLimited(host: String)

        case rejected(URLRejection)
        case failed(String)
    }

    // MARK: - Entry points

    /// Takes whatever the user pasted.
    func fetch(_ pastedText: String) async -> Outcome {
        guard let url = Self.parse(pastedText) else { return .rejected(.notAURL) }
        return await fetch(url)
    }

    func fetch(_ url: URL) async -> Outcome {
        if let rejection = policy.check(url) { return .rejected(rejection) }

        let response: FetchOutcome
        do {
            response = try await coordinator.fetch(url)
        } catch {
            return .failed(Self.describe(error))
        }

        // The caller of `fetch` owns the downloaded file, so every path out of here must delete
        // it — including the ones that return an error.
        defer {
            if let body = response.bodyURL { try? FileManager.default.removeItem(at: body) }
        }

        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 429 {
                return .rateLimited(host: url.host ?? url.redacted)
            }
            return .failed(Self.describe(status: response.statusCode))
        }

        guard let body = response.bodyURL else {
            return .failed("That address returned no image.")
        }

        do {
            // The decoder is the authority on what this file is. Not the Content-Type header,
            // and not the file extension.
            let imported = try AttachmentStore(storage: storage)
                .importImage(at: body, originalFileName: url.lastPathComponent)
            return .imported(imported)
        } catch {
            // A page is not a corrupt image, and reporting it as one would leave the user with no
            // way forward. This check only chooses *which message* to show — the decision that it
            // isn't an image has already been made by the decoder above.
            if Self.looksLikeHTML(Self.prefix(of: body)) {
                return .looksLikeWebPage(finalURL: response.finalURL)
            }
            return .failed(Self.describe(importError: error))
        }
    }

    // MARK: - Parsing

    /// Turns pasted text into a URL.
    ///
    /// A missing scheme is supplied rather than rejected: people copy `example.com/cat.png` and
    /// being told that isn't a URL would be pedantry. Nothing is loosened by doing this, because
    /// `RemoteURLPolicy` still refuses anything that isn't HTTPS.
    /// `nonisolated` throughout this section: these are pure functions, and the project's
    /// MainActor default would otherwise put them behind the main actor for no reason.
    nonisolated static func parse(_ pastedText: String) -> URL? {
        let trimmed = pastedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed), url.scheme != nil { return url }
        return URL(string: "https://" + trimmed)
    }

    /// A heuristic for *which message to show*, never for validation.
    ///
    /// By the time this runs the decoder has already refused the file. All this decides is whether
    /// to say "that's a web page, save it as a bookmark?" or "that file isn't a readable image".
    nonisolated static func looksLikeHTML(_ prefix: Data) -> Bool {
        guard !prefix.isEmpty,
              let text = String(data: prefix, encoding: .utf8) else { return false }
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if head.hasPrefix("<!doctype html") { return true }
        if head.hasPrefix("<html") { return true }
        if head.hasPrefix("<?xml") && head.contains("<html") { return true }
        // Anything else that opens with a tag. Narrow enough to be useful, broad enough to catch
        // the pages that don't start with a doctype.
        return head.hasPrefix("<")
    }

    private static func prefix(of fileURL: URL, limit: Int = 1024) -> Data {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return Data() }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: limit)) ?? Data()
    }

    // MARK: - Messages

    /// Plain language, and always a way forward where one exists.
    nonisolated static func describe(status: Int) -> String {
        switch status {
        case 401, 403:
            return "That site refused the request. Opening it in a browser may work."
        case 404:
            return "That image wasn't found — the address may have changed."
        case 410:
            return "That image has been removed from the site."
        case 429:
            return "That site is asking for a slower pace. It will be retried shortly."
        case 500...599:
            return "That site had a problem of its own. Try again shortly."
        default:
            return "The site returned an error (\(status))."
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        guard let error = error as? FetchError else { return error.localizedDescription }
        switch error {
        case .notAURL:
            return "That doesn't look like a web address."
        case .queueFull:
            return "Too many downloads are already waiting. Try again in a moment."
        case .operationTimedOut:
            return "That took too long, so it was stopped."
        case .transport(let detail):
            return detail
        }
    }

    nonisolated static func describe(importError error: Error) -> String {
        guard let error = error as? ImageImportError else { return error.localizedDescription }
        switch error {
        case .unreadable:
            return "That address didn't return a readable image."
        case .unsupportedType(let type):
            return "That's an unsupported format (\(type ?? "unknown"))."
        case .tooLarge(let bytes):
            return "That image is too large (\(bytes / 1_048_576) MB)."
        case .tooManyPixels(let width, let height):
            return "That image has too many pixels (\(width)×\(height))."
        case .tooManyFrames(let count):
            return "That animation has too many frames (\(count))."
        case .encodingFailed:
            return "That image couldn't be processed."
        }
    }
}
