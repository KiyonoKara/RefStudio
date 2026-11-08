import SwiftUI
import SwiftData

struct ExportView: View {
    @Environment(\.modelContext) private var modelContext
    @Query private var resources: [Resource]
    @Query private var collections: [ResourceGroup]

    var body: some View {
        Form {
            Section("Export Options") {
                Text("Export your entire library as a JSON file.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                Button("Export Library") {
                    exportLibrary()
                }
                .buttonStyle(.borderedProminent)
            }

            Section("Export Status") {
                Text("Last export: \(getLastExportDate())")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("Back Up")
    }

    private func exportLibrary() {
        // Create export data
        let exportData = ExportData(
            resources: resources.map { resource in
                ResourceExportData(
                    title: resource.title,
                    sourceURL: resource.sourceURL ?? "",
                    originalSourceText: resource.originalSourceText ?? "",
                    notes: resource.notes ?? "",
                    tags: resource.tags,
                    createdAt: resource.createdAt,
                    updatedAt: resource.updatedAt
                )
            },
            collections: collections.map { collection in
                CollectionExportData(
                    name: collection.name,
                    descriptionText: collection.descriptionText ?? "",
                    tags: collection.tags,
                    resources: collection.resources.map { $0.title }
                )
            }
        )

        // Convert to JSON
        do {
            let jsonData = try JSONEncoder().encode(exportData)
            let jsonString = String(data: jsonData, encoding: .utf8) ?? ""

            // Save to file
            let fileName = "RefStudio_Export_\(Date().iso8601).json"
            let fileURL = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                .appendingPathComponent(fileName)

            if let fileURL = fileURL {
                try? jsonString.write(to: fileURL, atomically: true, encoding: .utf8)

                // Show success message
                print("Export successful: \(fileName)")
            }
        } catch {
            print("Export failed: \(error)")
        }
    }

    private func getLastExportDate() -> String {
        // In a real implementation, we would store the last export date in user defaults
        // For now, we'll just return "Never"
        return "Never"
    }
}

// Struct to hold export data
struct ExportData: Encodable {
    let resources: [ResourceExportData]
    let collections: [CollectionExportData]
}

// Struct to hold resource export data
struct ResourceExportData: Encodable {
    let title: String
    let sourceURL: String
    let originalSourceText: String
    let notes: String
    let tags: [String]
    let createdAt: Date
    let updatedAt: Date
}

// Struct to hold collection export data
struct CollectionExportData: Encodable {
    let name: String
    let descriptionText: String
    let tags: [String]
    let resources: [String]
}

// Extension to format Date as ISO 8601 string
extension Date {
    var iso8601: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: self)
    }
}