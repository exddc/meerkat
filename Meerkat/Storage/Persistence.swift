import Foundation
import SwiftData

enum Persistence {
    static let schema = Schema([Camera.self])

    static let productionBundleIdentifier = "com.exddc.meerkat"

    static func storeURL(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> URL {
        URL.applicationSupportDirectory
            .appending(path: bundleIdentifier ?? productionBundleIdentifier, directoryHint: .isDirectory)
            .appending(path: "Meerkat.store")
    }

    static let container: ModelContainer = {
        let url = storeURL()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let configuration = ModelConfiguration(schema: schema, url: url)
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            fatalError("Failed to create model container: \(error)")
        }
    }()

    @MainActor
    static func importLegacyCameras() {
        guard Bundle.main.bundleIdentifier == productionBundleIdentifier else { return }
        do {
            try LegacyCameraStore.importIfNeeded(into: container.mainContext)
        } catch {
            NSLog("Legacy camera import failed, retrying next launch: \(error)")
        }
    }

    @MainActor
    static func cameraIngestConfigurations(
        credentialStore: any CameraCredentialStoring = CameraCredentialStore.shared,
        preferSynchronizable: Bool = ICloudSyncSettings.isEnabled()
    ) -> [CameraIngestConfiguration] {
        let descriptor = FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        return (try? container.mainContext.fetch(descriptor))?
            .filter(\.isVisible)
            .map {
                CameraIngestConfiguration(
                    camera: $0,
                    credentialStore: credentialStore,
                    preferSynchronizable: preferSynchronizable
                )
            } ?? []
    }

    @MainActor
    static func save(_ context: ModelContext? = nil) throws {
        let context = context ?? container.mainContext
        guard context.hasChanges else { return }
        try context.save()
    }

    @MainActor
    static func preview(
        cameras: [(name: String, url: String)] = [
            ("Camera 1", "https://camera.test/1"),
            ("Camera 2", "https://camera.test/2"),
            ("Camera 3", "https://camera.test/3"),
            ("Camera 4", "https://camera.test/4"),
        ]
    ) -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        do {
            let container = try ModelContainer(for: schema, configurations: [configuration])
            for (index, camera) in cameras.enumerated() {
                container.mainContext.insert(
                    Camera(
                        name: camera.name,
                        streamURLString: camera.url,
                        sortIndex: index
                    )
                )
            }
            return container
        } catch {
            fatalError("Failed to create preview container: \(error)")
        }
    }
}
