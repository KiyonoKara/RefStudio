import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Restores from a backup folder.
struct ImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage

    @State private var isPickingFolder = false
    @State private var isRestoring = false
    @State private var report: ArchiveReport?
    @State private var failure: String?

    var body: some View {
        Form {
            Section {
                Text("Restores from a backup folder. Anything already in your library is left alone, so this is safe to run more than once.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)

                Button("Choose Backup Folder") { isPickingFolder = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRestoring)

                if isRestoring {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Restoring. This can take a while.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let report {
                Section("Result") {
                    Text(report.summary)
                    // Problems are shown, not swallowed. A restore that quietly dropped files is
                    // worse than one that says so.
                    ForEach(report.problems, id: \.self) { problem in
                        Text(problem)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let failure {
                Section("Result") {
                    Text(failure)
                }
            }
        }
        .navigationTitle("Restore")
        .fileImporter(isPresented: $isPickingFolder, allowedContentTypes: [.folder]) { result in
            // Dismissed explicitly. The picker normally closes itself, but leaving the flag set
            // when it does not is what makes the screen look stuck with no way out.
            isPickingFolder = false

            switch result {
            case .success(let folder): restore(from: folder)
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    /// Reading runs off the main actor. This used to copy the whole backup on the main thread,
    /// which blocked the picker's own completion handler until it finished.
    private func restore(from folder: URL) {
        guard let storage else { return }

        let scoped = folder.startAccessingSecurityScopedResource()
        isRestoring = true

        Task {
            do {
                report = try await LibraryArchiver(context: modelContext, storage: storage)
                    .read(from: folder)
                failure = nil
            } catch {
                report = nil
                failure = (error as? ArchiveProblem)?.message ?? error.localizedDescription
            }

            if scoped { folder.stopAccessingSecurityScopedResource() }
            isRestoring = false
        }
    }
}
