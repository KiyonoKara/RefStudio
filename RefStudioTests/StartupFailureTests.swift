import Testing
import Foundation
@testable import RefStudio

@Suite("Startup failure")
struct StartupFailureTests {

    private struct DetailedError: LocalizedError {
        var errorDescription: String? { "The file is not a database." }
    }

    /// An error with nothing to say, which is the case that would otherwise produce a blank screen.
    private struct SilentError: LocalizedError {
        var errorDescription: String? { "" }
    }

    @Test("includes the underlying reason")
    func includesDetail() {
        #expect(StartupFailure.message(for: DetailedError()).contains("The file is not a database."))
    }

    @Test("still says something useful when the error says nothing")
    func handlesSilentError() {
        let message = StartupFailure.message(for: SilentError())
        #expect(!message.isEmpty)
        #expect(message.contains("could not be read"))
    }

    /// This is the one thing the user most needs to hear, and the failure path is the one nobody
    /// exercises. Worth a test rather than a hope.
    @Test("always tells the user their files are still there")
    func reassuresAboutFiles() {
        #expect(StartupFailure.message(for: SilentError()).contains("still on this device"))
        #expect(StartupFailure.message(for: DetailedError()).contains("still on this device"))
    }

    /// The path is reported, not created. Trying to make the directory at the moment it just
    /// failed would be the wrong move.
    @Test("points at the library folder")
    func reportsLibraryPath() throws {
        let path = try #require(StartupFailure.defaultLibraryPath())
        #expect(path.hasSuffix(LibraryStorage.folderName))
    }
}
