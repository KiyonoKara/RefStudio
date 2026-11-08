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

    var body: some View {
        Form {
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
        .onDisappear { resource.updatedAt = Date() }
    }
}
