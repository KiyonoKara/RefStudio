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
    @Bindable var collection: ResourceGroup

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $collection.name)

                TextEditor(text: Binding(
                    get: { collection.descriptionText ?? "" },
                    set: { collection.descriptionText = $0.isEmpty ? nil : $0 }
                ))
                .frame(minHeight: 100)
            }

            Section("Tags") {
                TextField("Comma separated", text: Binding(
                    get: { collection.tags.joined(separator: ", ") },
                    set: { newValue in
                        collection.tags = newValue
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                    }
                ))
            }

            Section("References") {
                if collection.resources.isEmpty {
                    Text("Nothing here yet. Add references from their own page.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(collection.resources) { resource in
                        NavigationLink(destination: ResourceDetailView(resource: resource)) {
                            Label(
                                resource.title.isEmpty ? "Untitled" : resource.title,
                                systemImage: "photo"
                            )
                        }
                    }
                }
            }
        }
        .navigationTitle(collection.name.isEmpty ? "Collection" : collection.name)
    }
}

struct AddCollectionView: View {
    @Environment(\.modelContext) private var modelContext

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
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let newCollection = ResourceGroup(
            name: trimmed.isEmpty ? "Untitled" : trimmed,
            descriptionText: descriptionText.isEmpty ? nil : descriptionText,
            tags: tags.isEmpty ? [] : tags.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        )

        // `insert(_:)` does not throw. Only `save()` does.
        modelContext.insert(newCollection)
        try? modelContext.save()
    }
}