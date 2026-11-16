import SwiftUI
import SwiftData

/// Writes a backup folder and says where it went.
struct ExportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage

    @State private var outcome: Result<ArchiveWriteResult, Error>?
    @State private var isWorking = false

    var body: some View {
        Form {
            Section {
                Text("Writes a folder holding a readable manifest and a copy of every file in your library.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Write Backup") { write() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking)

                if isWorking {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Copying your library. This can take a while.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let outcome {
                Section("Result") {
                    switch outcome {
                    case .success(let result):
                        // A backup that quietly left files out is worse than one that says so.
                        Text(result.summary)
                        Text(result.folder.path)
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

    /// The copy runs off the main actor, so the interface stays live while a large library is
    /// written. The work is reported while it happens rather than appearing to hang.
    private func write() {
        guard let storage else { return }
        isWorking = true

        Task {
            do {
                let parent = try FileManager.default.url(
                    for: .documentDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                )
                let result = try await LibraryArchiver(context: modelContext, storage: storage)
                    .write(to: parent)
                outcome = .success(result)
            } catch {
                outcome = .failure(error)
            }
            isWorking = false
        }
    }

    private func message(for error: Error) -> String {
        (error as? ArchiveProblem)?.message ?? error.localizedDescription
    }
}
