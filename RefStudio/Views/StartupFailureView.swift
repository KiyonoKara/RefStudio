import SwiftUI

/// Shown when the library cannot be opened.
///
/// This replaced a `fatalError`, which killed the app with no message at all. Someone who has
/// spent months building a reference library deserves two things. To be told what happened, and
/// to be told that their files are still on disk.
struct StartupFailureView: View {
    let message: String
    let libraryPath: String?

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)

            Text("RefStudio could not open your library")
                .font(.headline)

            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            if let libraryPath {
                VStack(spacing: 6) {
                    Text("Nothing has been deleted.")
                        .font(.callout)
                    Text(libraryPath)
                        .font(.caption)
                        .textSelection(.enabled)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(32)
        .frame(maxWidth: 480)
    }
}

/// The words shown when startup fails.
///
/// Separated so the phrasing can be tested. The failure path is the one nobody exercises, which
/// is exactly why it should not be written blind.
nonisolated enum StartupFailure {

    static func message(for error: Error) -> String {
        let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !detail.isEmpty else {
            return "The library could not be read. Your files are still on this device."
        }
        return "The library could not be read. Your files are still on this device. \(detail)"
    }

    /// Where the library would be, worked out without touching the disk.
    ///
    /// The point of showing this is to tell someone their work is still there. Creating the
    /// directory again, at the exact moment it just failed, would be the wrong move.
    static func defaultLibraryPath() -> String? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(LibraryStorage.folderName, isDirectory: true)
            .path
    }
}
