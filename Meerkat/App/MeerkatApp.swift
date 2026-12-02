import AppKit
import SwiftData
import SwiftUI

@MainActor
final class MeerkatApplicationDelegate: NSObject, NSApplicationDelegate {
    let ingestStore = CameraIngestStore()
    let updater = UpdaterController()
    let syncController = ICloudSyncController(context: Persistence.container.mainContext)

    private var iCloudSyncDisabledByEnvironment: Bool {
        ProcessInfo.processInfo.environment["MEERKAT_DISABLE_ICLOUD_SYNC"] == "1"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard NSClassFromString("XCTestCase") == nil else { return }
        UserDefaults.standard.removeObject(forKey: "menuBarPanelSize")
        Persistence.importLegacyCameras()
        if !iCloudSyncDisabledByEnvironment {
            syncController.onRemoteUpdate = { [weak self] in
                self?.synchronizeBackgroundIngests()
            }
            syncController.start()
        }
        synchronizeBackgroundIngests()
        updater.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard NSClassFromString("XCTestCase") == nil,
              !iCloudSyncDisabledByEnvironment else { return }
        syncController.refreshPendingCredentials()
        syncController.synchronizeIfEnabled()
    }

    func applicationWillTerminate(_ notification: Notification) {
        try? Persistence.save()
        ingestStore.stopAll()
    }

    private func synchronizeBackgroundIngests() {
        if BackgroundStreaming.isEnabled() {
            ingestStore.synchronize(
                Persistence.cameraIngestConfigurations(
                    credentialStore: syncController.credentialStore,
                    preferSynchronizable: syncController.isActive
                )
            )
        } else if !NSApp.windows.contains(where: { $0.isVisible && $0.occlusionState.contains(.visible) }) {
            ingestStore.stopAll()
        }
    }
}

@main
struct MeerkatApp: App {
    @NSApplicationDelegateAdaptor(MeerkatApplicationDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarPanel(
                ingestStore: appDelegate.ingestStore,
                updater: appDelegate.updater,
                syncController: appDelegate.syncController
            )
        } label: {
            Image(AppInfo.menuBarIcon)
                .renderingMode(.template)
                .accessibilityLabel(AppInfo.name)
        }
        .menuBarExtraStyle(.window)
        .modelContainer(Persistence.container)
    }
}
