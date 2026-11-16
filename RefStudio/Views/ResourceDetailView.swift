import SwiftUI
import SwiftData

/// The editing surface for one reference.
///
/// This is where meaning gets added — deliberately *after* capture, and never required in
/// order to have saved something.
///
/// Unlike the previous version, fields bind straight to the model through `@Bindable` rather
/// than being copied into `@State` in `init`. That copy left the view holding a stale duplicate
/// of the model, and the old code saved both on an explicit button and on `onDisappear`, which
/// fires on any navigation. SwiftData autosaves the bound changes; there is no save button.
struct ResourceDetailView: View {
    @Bindable var resource: Resource

    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage
    @Environment(\.dismiss) private var dismiss

    @State private var isConfirmingDelete = false

    var body: some View {
        Form {
            // The picture comes first. Everything else on this screen is about the picture.
            if let attachment = resource.attachments.first {
                Section {
                    StoredImage(
                        attachment: attachment,
                        // Wide enough to fill a phone screen at full detail. The loader decodes
                        // from the original at this size rather than holding the whole file.
                        displayWidth: 1024
                    ) {
                        MissingImagePlaceholder()
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            Section {
                TextField("Title", text: $resource.title)

                TextField("Source URL", text: Binding(
                    get: { resource.sourceURL ?? "" },
                    set: { resource.sourceURL = $0.isEmpty ? nil : $0 }
                ))
                .textContentType(.URL)
                .autocorrectionDisabled()
            }

            Section("Notes") {
                TextEditor(text: Binding(
                    get: { resource.notes ?? "" },
                    set: { resource.notes = $0.isEmpty ? nil : $0 }
                ))
                .frame(minHeight: 120)
            }

            // Read-only, and absent unless the source actually provided text. The user is never
            // asked to type this, and we never rewrite it.
            if let original = resource.originalSourceText, !original.isEmpty {
                Section("Original Source Text") {
                    Text(original)
                    Text("Preserved exactly as it appeared. Not translated.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Tags") {
                TextField("Comma separated", text: Binding(
                    get: { resource.tags.joined(separator: ", ") },
                    set: { newValue in
                        resource.tags = newValue
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                    }
                ))
            }
        }
        .navigationTitle(resource.title.isEmpty ? "Reference" : resource.title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
        .confirmationDialog("Delete this reference?", isPresented: $isConfirmingDelete) {
            Button("Delete", role: .destructive) { delete() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(DeleteWarning.message(boardCount: ResourceDeleter.boardsContaining(resource).count))
        }
        .onDisappear { resource.updatedAt = Date() }
    }

    /// Deletes the reference, its file, and every placement of it.
    ///
    /// The view is dismissed first. Deleting the model while this screen is still showing would
    /// leave it reading from an object that no longer exists.
    private func delete() {
        guard let storage else { return }
        let deleter = ResourceDeleter(context: modelContext, storage: storage)
        dismiss()
        Task { await deleter.delete([resource]) }
    }
}
