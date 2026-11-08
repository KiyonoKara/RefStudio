import SwiftUI
import SwiftData

/// Interim add surface — **not the destination**.
///
/// The real capture flow is a surface, not a form: pick, paste, or drop images and have them
/// saved with no questionnaire at all, title derived from the source. That arrives with image
/// import.
///
/// This exists only so a reference can be created before then, and it is deliberately limited
/// to the three fields that survive into the final design. The old version asked for nine
/// fields across four sections — including two 100-point text editors — and could not add an
/// image. It was replaced rather than trimmed because the shape was the problem, not the count.
struct AddResourceView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var sourceURL = ""
    @State private var notes = ""

    var body: some View {
        Form {
            Section {
                TextField("Title", text: $title)
                TextField("Source URL", text: $sourceURL)
                    .textContentType(.URL)
                    .autocorrectionDisabled()
            }

            Section("Notes") {
                TextEditor(text: $notes)
                    .frame(minHeight: 80)
            }
        }
        .navigationTitle("New Reference")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Save", action: save)
            }
        }
    }

    private func save() {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)

        let resource = Resource(
            title: trimmedTitle.isEmpty ? "Untitled" : trimmedTitle,
            sourceURL: trimmedURL.isEmpty ? nil : trimmedURL,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes
        )

        // `insert(_:)` does not throw; only `save()` does, and SwiftData autosaves here.
        modelContext.insert(resource)
        dismiss()
    }
}
