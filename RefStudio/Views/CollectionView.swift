import SwiftUI
import SwiftData

struct CollectionView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var collections: [ResourceGroup]

    var body: some View {
        List {
            ForEach(collections) { collection in
                NavigationLink(destination: CollectionDetailView(collection: collection)) {
                    CollectionRow(collection: collection)
                }
            }
        }
        .navigationTitle("Collections")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                NavigationLink(destination: AddCollectionView()) {
                    Image(systemName: "plus")
                }
            }
        }
    }
}

struct CollectionRow: View {
    let collection: ResourceGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(collection.name)
                .font(.headline)
            if let description = collection.descriptionText {
                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Text("\(collection.resources.count) resources")
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }
}

struct CollectionDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var collections: [ResourceGroup]

    let collection: ResourceGroup

    @State private var name: String
    @State private var descriptionText: String
    @State private var tags: String

    init(collection: ResourceGroup) {
        self.collection = collection
        self._name = State(initialValue: collection.name)
        self._descriptionText = State(initialValue: collection.descriptionText ?? "")
        self._tags = State(initialValue: collection.tags.joined(separator: ", "))
    }

    var body: some View {
        Form {
            Section("Basic Information") {
                TextField("Name", text: $name)
                TextEditor(text: $descriptionText)
                    .frame(minHeight: 100)
            }

            Section("Tags") {
                TextField("Tags (comma separated)", text: $tags)
            }

            Section("Resources") {
                ForEach(collection.resources) { resource in
                    Text(resource.title)
                        .font(.subheadline)
                }
            }

            Section("Actions") {
                Button("Save") {
                    saveCollection()
                }
                .buttonStyle(.borderedProminent)

                Button("Add Resource to Collection") {
                    // This would open a view to select resources to add to this collection
                    // For now, we'll just show a simple alert
                    let alert = Alert(title: Text("Add Resource"), message: Text("This feature will allow you to add existing resources to this collection."), dismissButton: .default(Text("OK")))
                    // In a real implementation, we would navigate to a view that shows all resources and allows selection
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .navigationTitle("Edit Collection")
        .onDisappear {
            saveCollection()
        }
    }

    private func saveCollection() {
        collection.name = name
        collection.descriptionText = descriptionText.isEmpty ? nil : descriptionText
        collection.tags = tags.isEmpty ? [] : tags.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }

        do {
            try modelContext.save()
        } catch {
            print("Failed to save collection: \(error)")
        }
    }
}

struct AddCollectionView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var collections: [ResourceGroup]

    @State private var name: String = ""
    @State private var descriptionText: String = ""
    @State private var tags: String = ""

    var body: some View {
        Form {
            Section("Basic Information") {
                TextField("Name", text: $name)
                TextEditor(text: $descriptionText)
                    .frame(minHeight: 100)
            }

            Section("Tags") {
                TextField("Tags (comma separated)", text: $tags)
            }

            Section("Actions") {
                Button("Add Collection") {
                    addCollection()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .navigationTitle("Add Collection")
    }

    private func addCollection() {
        let newCollection = ResourceGroup(
            name: name,
            descriptionText: descriptionText.isEmpty ? nil : descriptionText,
            tags: tags.isEmpty ? [] : tags.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        )

        do {
            try modelContext.insert(newCollection)
            // Clear form
            name = ""
            descriptionText = ""
            tags = ""
        } catch {
            print("Failed to add collection: \(error)")
        }
    }
}