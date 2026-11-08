import SwiftData
import SwiftUI

@main
struct RefStudioApp: App {
    @State private var modelContainer: ModelContainer
    private let storage: LibraryStorage
    private let fetchCoordinator: RequestCoordinator

    init() {
        do {
            // Resolved once, here, because the store and the files it describes must agree about
            // where the library is. Two places computing it independently is how they drift.
            let resolved = try LibraryStorage.makeDefault()
            let configuration = ModelConfiguration(url: resolved.storeURL)
            modelContainer = try ModelContainer(
                for: Resource.self,
                ResourceGroup.self,
                Attachment.self,
                Board.self,
                Placement.self,
                configurations: configuration
            )
            storage = resolved

            // One coordinator for the whole app. Its limits only mean something if they count
            // every request, so it is built here rather than per view.
            let transport = URLSessionTransport(storage: resolved)
            fetchCoordinator = RequestCoordinator(
                perform: { url, ignoringCache in
                    try await transport.fetch(url, ignoringCache: ignoringCache)
                }
            )
        } catch {
            fatalError("Failed to create model container: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            // the nav
            AppShell()
                .modelContainer(modelContainer)
                .environment(\.libraryStorage, storage)
                .environment(\.fetchCoordinator, fetchCoordinator)
        }
    }
}
