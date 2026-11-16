import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// The library: every reference you own, as a grid.
///
/// A grid rather than a list because this is a library of pictures and a text-only list did not
/// look like one. Cells show a placeholder until attachments exist — honest about the gap rather
/// than dressing text up to look like an image.
///
/// Search and filtering are *modifiers on this view*, not separate destinations. The filtered
/// list is a computed property, not `@State` recomputed by `onChange` and `onAppear`; a derived
/// value that can go stale was the old design's most fragile part, and there is no reason to
/// store what can be calculated.
///
/// This view declares no `NavigationStack` — `AppShell` provides the one the app has.
struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.libraryStorage) private var storage
    @Query(sort: \Resource.createdAt, order: .reverse) private var resources: [Resource]
    @Query private var allCollections: [ResourceGroup]

    @State private var searchText = ""
    /// The search text actually being filtered on. Kept behind the field by a short delay.
    @State private var appliedSearch = ""
    @State private var selectedTag: String?
    @State private var selectedCollection: ResourceGroup?
    @State private var sortOrder: SortOrder = .newest
    @State private var isPickingFiles = false
    @State private var problems: [String] = []
    @State private var pendingDeletion: Resource?

    enum SortOrder: String, CaseIterable, Identifiable {
        case newest = "Newest first"
        case oldest = "Oldest first"
        case title = "Title"

        var id: Self { self }
    }

    /// Deleting from the library removes the reference everywhere, including any board it sits on.
    ///
    /// That is the opposite of removing a placement, which never touches the library. The two are
    /// separate on purpose and the wording of each says which one you are doing.
    private func delete(_ resource: Resource) {
        guard let storage else { return }
        let deleter = ResourceDeleter(context: modelContext, storage: storage)
        Task { await deleter.delete([resource]) }
        pendingDeletion = nil
    }

    /// Every tag in use, so filtering offers what you actually have rather than a fixed list.
    private var allTags: [String] {
        Set(resources.flatMap(\.tags)).sorted()
    }

    private var visibleResources: [Resource] {
        var result = resources

        if let tag = selectedTag {
            result = result.filter { $0.tags.contains(tag) }
        }
        if let collection = selectedCollection {
            result = result.filter { collection.resources.contains($0) }
        }
        if !appliedSearch.isEmpty {
            let query = appliedSearch.lowercased()
            result = result.filter { resource in
                resource.title.lowercased().contains(query)
                    || (resource.notes?.lowercased().contains(query) ?? false)
                    || (resource.originalSourceText?.lowercased().contains(query) ?? false)
                    || resource.tags.contains { $0.lowercased().contains(query) }
            }
        }

        switch sortOrder {
        case .newest: result.sort { $0.createdAt > $1.createdAt }
        case .oldest: result.sort { $0.createdAt < $1.createdAt }
        case .title:  result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }

        return result
    }

    private var hasActiveFilter: Bool {
        selectedTag != nil || selectedCollection != nil
    }

    private let columns = [GridItem(.adaptive(minimum: 140), spacing: 12)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(visibleResources) { resource in
                    NavigationLink(value: resource) {
                        LibraryCell(resource: resource)
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(role: .destructive) {
                            pendingDeletion = resource
                        } label: {
                            Label("Delete Reference", systemImage: "trash")
                        }
                    }
                }
            }
            .padding()
        }
        .navigationTitle("Library")
        .searchable(text: $searchText, prompt: "Search references")
        // Filtering and sorting the whole library on every keystroke is what makes typing feel
        // heavy. The delay means it happens once you pause, and the task is cancelled if you
        // keep typing.
        .task(id: searchText) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            appliedSearch = searchText
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add Files", systemImage: "plus") { isPickingFiles = true }
            }

            // Sort and filter share one menu. Six separate toolbar buttons was already past
            // what a toolbar can carry; this keeps the ordering stable on both platforms.
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker("Sort", selection: $sortOrder) {
                        ForEach(SortOrder.allCases) { Text($0.rawValue).tag($0) }
                    }

                    if !allTags.isEmpty {
                        Menu("Tag") {
                            Button("Any") { selectedTag = nil }
                            ForEach(allTags, id: \.self) { tag in
                                Button(tag) { selectedTag = tag }
                            }
                        }
                    }

                    Menu("Collection") {
                        Button("Any") { selectedCollection = nil }
                        ForEach(allCollections, id: \.self) { collection in
                            Button(collection.name) { selectedCollection = collection }
                        }
                    }

                    if hasActiveFilter {
                        Divider()
                        Button("Clear Filters", role: .destructive) {
                            selectedTag = nil
                            selectedCollection = nil
                        }
                    }
                } label: {
                    Label("View Options", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .overlay {
            if visibleResources.isEmpty {
                ContentUnavailableView(
                    resources.isEmpty ? "No References" : "Nothing Matches",
                    systemImage: resources.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass",
                    description: Text(resources.isEmpty
                        ? "Add a reference to start your library."
                        : "Try a different search or clear the filters.")
                )
            }
        }
        .navigationDestination(for: Resource.self) { resource in
            ResourceDetailView(resource: resource)
        }
        // Same capture path as the board, with no board to place onto — one implementation of
        // "add references", used everywhere, rather than a form here and a drop target there.
        .fileImporter(
            isPresented: $isPickingFiles,
            allowedContentTypes: [.image],
            allowsMultipleSelection: true
        ) { result in
            guard let storage else { return }
            let coordinator = CaptureCoordinator(context: modelContext, storage: storage)
            switch result {
            case .success(let urls): problems = coordinator.addFiles(urls)
            case .failure(let error): problems = [error.localizedDescription]
            }
        }
        .confirmationDialog(
            "Delete this reference?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            presenting: pendingDeletion
        ) { resource in
            Button("Delete", role: .destructive) { delete(resource) }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: { resource in
            Text(DeleteWarning.message(boardCount: ResourceDeleter.boardsContaining(resource).count))
        }
        .overlay(alignment: .bottom) {
            if !problems.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                    }
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding()
                .onTapGesture { problems = [] }
            }
        }
    }
}

/// One grid cell. Deliberately image-first: the thumbnail will be the content, and the title is
/// a caption under it rather than the thing you look at.
struct LibraryCell: View {
    let resource: Resource

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            StoredImage(attachment: resource.attachments.first, displayWidth: 160) {
                MissingImagePlaceholder()
            }
            .frame(maxWidth: .infinity)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            Text(resource.title.isEmpty ? "Untitled" : resource.title)
                .font(.subheadline)
                .lineLimit(2)

            if !resource.tags.isEmpty {
                Text(resource.tags.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// Compact text row, kept for the accessible list alternative to the grid.
struct ResourceRow: View {
    let resource: Resource

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(resource.title.isEmpty ? "Untitled" : resource.title)
                .font(.headline)

            if let sourceURL = resource.sourceURL {
                Text(sourceURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let notes = resource.notes {
                Text(notes)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            if !resource.tags.isEmpty {
                Text(resource.tags.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
