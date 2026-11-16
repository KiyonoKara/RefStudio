import SwiftUI
import SwiftData

/// Writes a backup folder and says where it went.
struct ExportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage

    @State private var outcome: Result<URL, Error>?

    var body: some View {
        Form {
            Section {
                Text("Writes a folder holding a readable manifest and a copy of every file in your library.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Write Backup") { write() }
                    .buttonStyle(.borderedProminent)
            }

            if let outcome {
                Section("Result") {
                    switch outcome {
                    case .success(let folder):
                        Text("Saved.")
                        Text(folder.path)
                            .font(.caption)
                            .textSelection(.enabled)
                            .foregroundStyle(.secondary)
                    case .failure(let error):
                        Text(message(for: error))
                    }
                }
            }
        }
        .navigationTitle("Back Up")
    }

    private func write() {
        guard let storage else { return }
        do {
            let parent = try FileManager.default.url(
                for: .documentDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            outcome = .success(
                try LibraryArchiver(context: modelContext, storage: storage).write(to: parent)
            )
        } catch {
            outcome = .failure(error)
        }
    }

    private func message(for error: Error) -> String {
        (error as? ArchiveProblem)?.message ?? error.localizedDescription
    }
}
