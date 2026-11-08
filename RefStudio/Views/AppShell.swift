import SwiftUI
import SwiftData

/// The single navigation structure for the whole app, iPhone and Mac alike.
///
/// **There is exactly one split view and one navigation stack in the app, and they are here.**
/// Every other view is content only and must not declare its own. The previous structure had
/// seven `NavigationStack`s with two nested at launch — `RefStudioApp` wrapped
/// `ResourceListView`, which opened with a `NavigationStack` of its own — which duplicates
/// toolbars, makes back behaviour ambiguous, and misbehaves as soon as a sheet is presented from
/// inside them. Capture needs a sheet, so this had to be fixed before that work started.
///
/// The sidebar order is fixed and identical on both platforms. On a narrow iPhone the sidebar
/// collapses into the stack behind the detail column: a presentation difference, never an
/// availability one, and the order of what you see is unchanged.
struct AppShell: View {

    /// Sidebar destinations, in one order, identical on both platforms.
    ///
    /// Boards leads because the board is the product. Library sits below it as the place
    /// material comes from, not the place work happens.
    enum Destination: Hashable {
        case boards
        case library
        case collections
        case settings
    }

    @State private var selection: Destination? = .boards

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section {
                    Label("Boards", systemImage: "square.on.square")
                        .tag(Destination.boards)
                    Label("Library", systemImage: "photo.on.rectangle.angled")
                        .tag(Destination.library)
                    Label("Collections", systemImage: "square.stack")
                        .tag(Destination.collections)
                }
                // Settings is separated because it is not somewhere you keep references.
                // Listing it alongside Library invited people to look for their work in it.
                Section {
                    Label("Settings", systemImage: "gearshape")
                        .tag(Destination.settings)
                }
            }
            .navigationTitle("RefStudio")
        } detail: {
            // The one navigation stack. Content views push onto this and declare nothing.
            NavigationStack {
                switch selection ?? .boards {
                case .boards:      BoardListView()
                case .library:     LibraryView()
                case .collections: CollectionView()
                case .settings:    SettingsView()
                }
            }
        }
    }
}
