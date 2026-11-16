import SwiftData
import SwiftUI

@main
struct RefStudioApp: App {

    /// What startup produced.
    ///
    /// The failure case exists because the old code called `fatalError` here. That killed the app
    /// with no message, which is the worst possible response to a library that will not open.
    enum Startup {
        case ready(ModelContainer, LibraryStorage, RequestCoordinator)
        case failed(message: String, libraryPath: String?)
    }

    private let startup: Startup

    init() {
        do {
            // Resolved once, here, because the store and the files it describes must agree about
            // where the library is. Two places computing it independently is how they drift.
            let storage = try LibraryStorage.makeDefault()
            let configuration = ModelConfiguration(url: storage.storeURL)
            let container = try ModelContainer(
                for: Resource.self,
                ResourceGroup.self,
                Attachment.self,
                Board.self,
                Placement.self,
                configurations: configuration
            )

            // One coordinator for the whole app. Its limits only mean something if they count
            // every request, so it is built here rather than per view.
            let transport = URLSessionTransport(storage: storage)
            let coordinator = RequestCoordinator(
                perform: { url, ignoringCache in
                    try await transport.fetch(url, ignoringCache: ignoringCache)
                }
            )

            startup = .ready(container, storage, coordinator)
        } catch {
            startup = .failed(
                message: StartupFailure.message(for: error),
                libraryPath: StartupFailure.defaultLibraryPath()
            )
        }
    }

    var body: some Scene {
        WindowGroup {
            switch startup {
            case .ready(let container, let storage, let coordinator):
                AppShell()
                    .modelContainer(container)
                    .environment(\.libraryStorage, storage)
                    .environment(\.fetchCoordinator, coordinator)

            case .failed(let message, let libraryPath):
                StartupFailureView(message: message, libraryPath: libraryPath)
            }
        }
    }
}
