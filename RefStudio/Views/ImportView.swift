import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Restores from a backup folder.
struct ImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage

    @State private var isPickingFolder = false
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
            switch result {
            case .success(let folder): restore(from: folder)
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    private func restore(from folder: URL) {
        guard let storage else { return }

        // A folder from a file picker is security scoped. Balanced here so no path can forget.
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        do {
            report = try LibraryArchiver(context: modelContext, storage: storage).read(from: folder)
            failure = nil
        } catch {
            report = nil
            failure = (error as? ArchiveProblem)?.message ?? error.localizedDescription
        }
    }
}
