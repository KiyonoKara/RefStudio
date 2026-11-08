import SwiftUI

/// Makes the resolved library location available to any view that needs to read or write files.
///
/// The alternative was threading `LibraryStorage` through every initialiser, or reaching for a
/// singleton. It is resolved exactly once, in `RefStudioApp.init`, because that is where the
/// store is opened — the storage layout and the database must agree about where the library is,
/// and two places computing it independently is how they drift apart.
private struct LibraryStorageKey: @preconcurrency EnvironmentKey {
    static let defaultValue: LibraryStorage? = nil
}

extension EnvironmentValues {
    var libraryStorage: LibraryStorage? {
        get { self[LibraryStorageKey.self] }
        set { self[LibraryStorageKey.self] = newValue }
    }
}

/// The app's single fetch coordinator.
///
/// One instance for the whole app, because the limits it enforces are only meaningful if they
/// count every request the app makes. A coordinator per view would give each view its own
/// allowance, which is the same as having none.
private struct FetchCoordinatorKey: @preconcurrency EnvironmentKey {
    static let defaultValue: RequestCoordinator? = nil
}

extension EnvironmentValues {
    var fetchCoordinator: RequestCoordinator? {
        get { self[FetchCoordinatorKey.self] }
        set { self[FetchCoordinatorKey.self] = newValue }
    }
}
