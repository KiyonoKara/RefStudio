import SwiftUI
import SwiftData

/// Settings — where Export and Import now live.
///
/// They used to be two of the six toolbar buttons on the library, which gave them the same
/// prominence as adding a reference. Nothing in Settings adds a reference, so the separation
/// is honest about how often each is used.
///
/// Like every content view, this declares no `NavigationStack`; `AppShell` provides it.
struct SettingsView: View {

    @Environment(\.fetchCoordinator) private var fetchCoordinator
    @State private var isPaused = false

    var body: some View {
        Form {
            Section("Library") {
                NavigationLink("Back Up") { ExportView() }
                NavigationLink("Restore") { ImportView() }
            }

            Section("Downloads") {
                Toggle("Pause downloads", isOn: $isPaused)
                    .onChange(of: isPaused) { _, value in
                        Task { await fetchCoordinator?.setPaused(value) }
                    }
                Text("Applies to every download in the app, not just the board you are looking at.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            // Stated plainly rather than implied. There is no account, no server, and no
            // telemetry in this app, and the user should not have to infer that.
            Section("Privacy") {
                LabeledContent("Storage", value: "This device only")
                Text("Your references and their files never leave this device. "
                     + "Importing from a URL fetches the image from the website and no data leaves.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            Section("About") {
                LabeledContent("Version", value: "1.0")
            }
        }
        .navigationTitle("Settings")
        .task { isPaused = await fetchCoordinator?.paused ?? false }
    }
}
