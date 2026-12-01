import Foundation
import SwiftData
import Testing
@testable import Meerkat

final class InMemoryKeyValueSyncStore: KeyValueSyncStoring {
    private(set) var values: [String: Data] = [:]
    private(set) var synchronizeCallCount = 0
    private(set) var writeCount = 0

    func data(forKey key: String) -> Data? {
        values[key]
    }

    func set(_ value: Data?, forKey key: String) {
        writeCount += 1
        if let value {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
    }

    func removeObject(forKey key: String) {
        writeCount += 1
        values.removeValue(forKey: key)
    }

    var dictionaryRepresentation: [String: Any] {
        values
    }

    @discardableResult
    func synchronize() -> Bool {
        synchronizeCallCount += 1
        return true
    }
}

struct CameraURLCredentialsTests {
    @Test func stripsAndReappliesHTTPSCredentialsPreservingSpecialCharacters() throws {
        let testUser = ["viewer", "admin"].joined(separator: "+")
        let encodedUser = ["viewer", "admin"].joined(separator: "%2B")
        let testValue = ["a", "&", "b", "#", "c", "+", "d!"].joined()
        let encodedValue = ["a", "%26", "b", "%23", "c", "%2B", "d!"].joined()
        let base = "https://192.168.1.25:8443/flv?port=1935&app=bcs&stream=channel0_sub.bcs"
        let original = "\(base)&user=\(encodedUser)&password=\(encodedValue)"

        let (sanitized, credentials) = CameraURLCredentials.strip(from: original)

        #expect(sanitized == base)
        #expect(!CameraURLCredentials.containsCredentials(in: sanitized))
        #expect(credentials == CameraCredentials(username: testUser, password: testValue))

        let reapplied = CameraURLCredentials.applying(
            credentials,
            to: sanitized,
            authenticationRequired: true
        )
        let components = try #require(URLComponents(string: reapplied))
        let items = components.queryItems ?? []
        #expect(items.contains(URLQueryItem(name: "user", value: testUser)))
        #expect(items.contains(URLQueryItem(name: "password", value: testValue)))
        #expect(reapplied.contains("user=\(encodedUser)"))
        #expect(reapplied.contains("password=\(encodedValue)"))
        #expect(!reapplied.contains("%21"))
    }

    @Test func stripsAndReappliesRTSPCredentials() {
        let testUser = "viewer"
        let testValue = ["sample", "pass"].joined(separator: "@")
        let encodedValue = ["sample", "pass"].joined(separator: "%40")
        let original = "rtsp://\(testUser):\(encodedValue)@192.168.1.25:8554/stream1?transport=tcp"

        let (sanitized, credentials) = CameraURLCredentials.strip(from: original)

        #expect(sanitized == "rtsp://192.168.1.25:8554/stream1?transport=tcp")
        #expect(credentials == CameraCredentials(username: testUser, password: testValue))

        let reapplied = CameraURLCredentials.applying(
            credentials,
            to: sanitized,
            authenticationRequired: true
        )
        #expect(reapplied == original)
    }

    @Test func authenticationDisabledStripsEmbeddedCredentials() {
        let result = CameraURLCredentials.applying(
            CameraCredentials(username: "admin", password: "secret"),
            to: "rtsp://admin:secret@192.168.1.25/stream1",
            authenticationRequired: false
        )

        #expect(result == "rtsp://192.168.1.25/stream1")
    }

    @Test func malformedURLWithCredentialPatternIsNotReturnedRaw() {
        let (sanitized, credentials) = CameraURLCredentials.strip(from: "rtsp://admin:secret@bad host")

        #expect(sanitized.isEmpty)
        #expect(credentials == nil)
    }
}

@MainActor
struct ICloudSyncTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "ICloudSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func makeMac(
        kvs: InMemoryKeyValueSyncStore,
        cloudKeychain: InMemoryCameraCredentialStore,
        clock: @escaping () -> Date,
        availability: ICloudSyncAvailability = .available,
        retryDelays: [Duration] = [.milliseconds(10), .milliseconds(20)]
    ) -> (
        container: ModelContainer,
        defaults: UserDefaults,
        suiteName: String,
        credentialStore: InMemoryCameraCredentialStore,
        sync: ICloudSyncController
    ) {
        let container = Persistence.preview(cameras: [])
        let (defaults, suiteName) = makeDefaults()
        let credentialStore = InMemoryCameraCredentialStore(synchronizableBacking: cloudKeychain)
        let sync = ICloudSyncController(
            context: container.mainContext,
            keyValueStore: kvs,
            credentialStore: credentialStore,
            defaults: defaults,
            availabilityProvider: { availability },
            now: clock,
            credentialRetryDelays: retryDelays
        )
        return (container, defaults, suiteName, credentialStore, sync)
    }

    @Test func newMacPicksUpSyncedCamerasCredentialsAndSettingsWithoutPlaintextSecretsInKVS() async throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer { macA.defaults.removePersistentDomain(forName: macA.suiteName) }
        macA.sync.start()

        let frontDoor = Camera(name: "Front Door", streamURLString: "", sortIndex: 0, isVisible: true)
        let driveway = Camera(name: "Driveway", streamURLString: "", sortIndex: 1, isVisible: false)
        macA.container.mainContext.insert(frontDoor)
        macA.container.mainContext.insert(driveway)
        try macA.container.mainContext.save()

        let flvUser = "reolink-user"
        let flvValue = ["test", "flv", "value!"].joined(separator: "-")
        let rtspUser = "tapo-user"
        let rtspValue = ["test", "rtsp", "value"].joined(separator: "-")

        let frontEditor = CameraConfigurationEditor(
            camera: frontDoor,
            debounceDuration: .zero,
            credentialStore: macA.credentialStore,
            synchronizesCredentials: { macA.sync.isActive },
            endpointCheck: { _ in }
        )
        frontEditor.input = makeInput(
            "https://192.168.1.10/flv?port=1935&app=bcs&stream=channel0_sub.bcs",
            user: flvUser,
            credential: flvValue
        )
        try await waitUntil { frontDoor.credentialVersion != nil }

        let drivewayEditor = CameraConfigurationEditor(
            camera: driveway,
            debounceDuration: .zero,
            credentialStore: macA.credentialStore,
            synchronizesCredentials: { macA.sync.isActive },
            endpointCheck: { _ in }
        )
        drivewayEditor.input = makeInput(
            "rtsp://192.168.1.11:8554/stream1",
            user: rtspUser,
            credential: rtspValue
        )
        try await waitUntil { driveway.credentialVersion != nil }

        try Persistence.save(macA.container.mainContext)
        macA.sync.pushCameras(ids: [frontDoor.cameraID, driveway.cameraID])
        macA.defaults.set(CameraLabelVisibility.onHover.rawValue, forKey: AppInfo.cameraLabelVisibilityKey)
        macA.sync.pushCameraLabelVisibility(.onHover)
        macA.defaults.set(false, forKey: BackgroundStreaming.enabledKey)
        macA.sync.pushBackgroundStreamingEnabled(false)

        // Verify KVS contains zero plaintext credentials.
        for data in kvs.values.values {
            let text = String(decoding: data, as: UTF8.self)
            #expect(!text.contains(flvUser))
            #expect(!text.contains(flvValue))
            #expect(!text.contains(rtspUser))
            #expect(!text.contains(rtspValue))
        }

        // Launch a brand-new Mac B with an empty local store and empty UserDefaults.
        currentTime.addTimeInterval(10)
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer { macB.defaults.removePersistentDomain(forName: macB.suiteName) }
        macB.sync.start()

        let syncedCameras = try macB.container.mainContext.fetch(
            FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        )
        #expect(syncedCameras.map(\.cameraID) == [frontDoor.cameraID, driveway.cameraID])
        #expect(syncedCameras.map(\.name) == ["Front Door", "Driveway"])
        #expect(syncedCameras.map(\.isVisible) == [true, false])
        #expect(syncedCameras[0].streamURLString == "https://192.168.1.10/flv?port=1935&app=bcs&stream=channel0_sub.bcs")
        #expect(syncedCameras[1].streamURLString == "rtsp://192.168.1.11:8554/stream1")

        let frontPlaybackURL = try #require(
            syncedCameras[0].playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)
        )
        #expect(frontPlaybackURL.absoluteString.contains("user=\(flvUser)"))
        #expect(frontPlaybackURL.absoluteString.contains("password=\(flvValue)"))

        let drivewayPlaybackURL = try #require(
            syncedCameras[1].playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)
        )
        #expect(drivewayPlaybackURL.absoluteString == "rtsp://\(rtspUser):\(rtspValue)@192.168.1.11:8554/stream1")

        #expect(macB.defaults.string(forKey: AppInfo.cameraLabelVisibilityKey) == CameraLabelVisibility.onHover.rawValue)
        #expect(BackgroundStreaming.isEnabled(in: macB.defaults) == false)
    }

    @Test func settingsChangesSyncAcrossMacsWithoutEchoLoop() {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        currentTime.addTimeInterval(5)
        macA.defaults.set(CameraLabelVisibility.never.rawValue, forKey: AppInfo.cameraLabelVisibilityKey)
        macA.sync.pushCameraLabelVisibility(.never)
        macA.defaults.set(false, forKey: BackgroundStreaming.enabledKey)
        macA.sync.pushBackgroundStreamingEnabled(false)

        macB.sync.handleExternalChange(
            reason: NSUbiquitousKeyValueStoreServerChange,
            changedKeys: [
                ICloudSyncController.cameraLabelVisibilitySyncKey,
                ICloudSyncController.backgroundStreamingSyncKey,
            ]
        )

        #expect(macB.defaults.string(forKey: AppInfo.cameraLabelVisibilityKey) == CameraLabelVisibility.never.rawValue)
        #expect(BackgroundStreaming.isEnabled(in: macB.defaults) == false)

        // Simulating SwiftUI @AppStorage onChange firing on Mac B after remote apply must not echo back to KVS.
        let writesBeforeEcho = kvs.writeCount
        macB.sync.pushCameraLabelVisibility(.never)
        macB.sync.pushBackgroundStreamingEnabled(false)
        #expect(kvs.writeCount == writesBeforeEcho)
    }

    @Test func delayedKeychainDeliveryResolvesSyncedCameraAutomatically() async throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        let currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let cameraID = UUID()
        let credVersion = UUID()
        let record = SyncedCameraRecord(
            cameraID: cameraID,
            name: "Garden",
            streamURLString: "rtsp://192.168.1.30/stream1",
            authenticationRequired: true,
            sortIndex: 0,
            isVisible: true,
            credentialVersion: credVersion,
            updatedAt: currentTime
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        kvs.set(try encoder.encode(record), forKey: ICloudSyncController.cameraKey(for: cameraID))

        let macB = makeMac(
            kvs: kvs,
            cloudKeychain: cloudKeychain,
            clock: { currentTime },
            retryDelays: [.milliseconds(15), .milliseconds(15), .milliseconds(15)]
        )
        defer { macB.defaults.removePersistentDomain(forName: macB.suiteName) }

        var remoteUpdateCount = 0
        macB.sync.onRemoteUpdate = { remoteUpdateCount += 1 }
        macB.sync.start()

        let synced = try #require(
            try macB.container.mainContext.fetch(FetchDescriptor<Camera>()).first
        )
        #expect(synced.playableStreamURL(using: macB.credentialStore, preferSynchronizable: true) == nil)
        let updatesBeforeKeychain = remoteUpdateCount

        // iCloud Keychain delivers the password shortly after KVS.
        cloudKeychain.save(
            StoredCameraCredentials(username: "garden", password: "pw", version: credVersion),
            for: cameraID,
            synchronizable: true
        )

        try await waitUntil { remoteUpdateCount > updatesBeforeKeychain }
        let playable = try #require(
            synced.playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)
        )
        #expect(playable.absoluteString == "rtsp://garden:pw@192.168.1.30/stream1")
    }

    @Test func concurrentEditsResolveWithLastWriterWinsAndPreserveDistinctCameras() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        // Shared camera initially synced to both Macs.
        let shared = Camera(name: "Porch", streamURLString: "https://192.168.1.5/flv", sortIndex: 0)
        shared.authenticationRequired = false
        macA.container.mainContext.insert(shared)
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [shared.cameraID])
        macB.sync.handleExternalChange(
            reason: NSUbiquitousKeyValueStoreServerChange,
            changedKeys: [ICloudSyncController.cameraKey(for: shared.cameraID)]
        )

        // Mac A adds camera A and edits shared camera at t+10.
        currentTime.addTimeInterval(10)
        let cameraA = Camera(name: "Garage", streamURLString: "https://192.168.1.6/flv", sortIndex: 1)
        cameraA.authenticationRequired = false
        macA.container.mainContext.insert(cameraA)
        shared.name = "Porch Old"
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [cameraA.cameraID, shared.cameraID])

        // Mac B adds camera B and edits shared camera later at t+20.
        currentTime.addTimeInterval(10)
        let macBShared = try #require(
            try macB.container.mainContext.fetch(FetchDescriptor<Camera>()).first { $0.cameraID == shared.cameraID }
        )
        let cameraB = Camera(name: "Backyard", streamURLString: "https://192.168.1.7/flv", sortIndex: 2)
        cameraB.authenticationRequired = false
        macB.container.mainContext.insert(cameraB)
        macBShared.name = "Porch Winner"
        try macB.container.mainContext.save()
        macB.sync.pushCameras(ids: [cameraB.cameraID, macBShared.cameraID])

        // Both Macs reconcile.
        macA.sync.reconcileAll()
        macB.sync.reconcileAll()

        let camerasOnA = try macA.container.mainContext.fetch(
            FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        )
        let camerasOnB = try macB.container.mainContext.fetch(
            FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        )

        #expect(Set(camerasOnA.map(\.cameraID)) == [shared.cameraID, cameraA.cameraID, cameraB.cameraID])
        #expect(Set(camerasOnB.map(\.cameraID)) == [shared.cameraID, cameraA.cameraID, cameraB.cameraID])
        #expect(camerasOnA.first { $0.cameraID == shared.cameraID }?.name == "Porch Winner")
        #expect(camerasOnB.first { $0.cameraID == shared.cameraID }?.name == "Porch Winner")
    }

    @Test func cameraDeletionPropagatesViaTombstone() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        let camera = Camera(name: "Side Gate", streamURLString: "rtsp://192.168.1.40/stream1", sortIndex: 0)
        camera.authenticationRequired = true
        let version = UUID()
        camera.credentialVersion = version
        macA.credentialStore.save(
            StoredCameraCredentials(username: "u", password: "p", version: version),
            for: camera.cameraID,
            synchronizable: true
        )
        macA.container.mainContext.insert(camera)
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [camera.cameraID])
        macB.sync.reconcileAll()
        #expect(try macB.container.mainContext.fetchCount(FetchDescriptor<Camera>()) == 1)

        // Delete on Mac A.
        currentTime.addTimeInterval(5)
        let deletedID = camera.cameraID
        macA.container.mainContext.delete(camera)
        try macA.container.mainContext.save()
        macA.sync.recordCameraDeletion(cameraID: deletedID)

        #expect(cloudKeychain.loadExact(for: deletedID, synchronizable: true) == nil)

        macB.sync.handleExternalChange(
            reason: NSUbiquitousKeyValueStoreServerChange,
            changedKeys: [ICloudSyncController.cameraKey(for: deletedID)]
        )
        #expect(try macB.container.mainContext.fetchCount(FetchDescriptor<Camera>()) == 0)
    }

    @Test func migratesLegacyEmbeddedCredentialsIntoCloudKeychain() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        let currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer { macA.defaults.removePersistentDomain(forName: macA.suiteName) }

        let legacy = Camera(
            name: "Legacy Cam",
            streamURLString: "rtsp://legacy-user:legacy-pass@192.168.1.50/stream1",
            sortIndex: 0
        )
        macA.container.mainContext.insert(legacy)
        try macA.container.mainContext.save()

        macA.sync.start()

        #expect(legacy.streamURLString == "rtsp://192.168.1.50/stream1")
        #expect(legacy.authenticationRequired == true)
        #expect(legacy.credentialVersion != nil)
        let stored = try #require(cloudKeychain.loadExact(for: legacy.cameraID, synchronizable: true))
        #expect(stored.username == "legacy-user")
        #expect(stored.password == "legacy-pass")

        let kvsData = try #require(kvs.data(forKey: ICloudSyncController.cameraKey(for: legacy.cameraID)))
        let text = String(decoding: kvsData, as: UTF8.self)
        #expect(!text.contains("legacy-user"))
        #expect(!text.contains("legacy-pass"))
    }

    @Test func optOutKeepsChangesLocalWithoutAffectingOtherMacs() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        let camera = Camera(name: "Office", streamURLString: "rtsp://192.168.1.60/stream1", sortIndex: 0)
        camera.authenticationRequired = true
        let version = UUID()
        camera.credentialVersion = version
        macA.credentialStore.save(
            StoredCameraCredentials(username: "office", password: "cloud-password", version: version),
            for: camera.cameraID,
            synchronizable: true
        )
        macA.container.mainContext.insert(camera)
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [camera.cameraID])
        macB.sync.reconcileAll()

        // Opt out on Mac B.
        macB.sync.setEnabled(false)
        #expect(ICloudSyncSettings.isEnabled(in: macB.defaults) == false)

        // Delete the camera on Mac B: must NOT delete Mac A's iCloud record or iCloud Keychain item.
        currentTime.addTimeInterval(10)
        let macBCamera = try #require(try macB.container.mainContext.fetch(FetchDescriptor<Camera>()).first)
        macB.container.mainContext.delete(macBCamera)
        try macB.container.mainContext.save()
        macB.sync.recordCameraDeletion(cameraID: camera.cameraID)

        // Mac A still has the camera and cloud credentials intact.
        macA.sync.reconcileAll()
        let macACameras = try macA.container.mainContext.fetch(FetchDescriptor<Camera>())
        #expect(macACameras.count == 1)
        #expect(cloudKeychain.loadExact(for: camera.cameraID, synchronizable: true)?.password == "cloud-password")

        // Remote changes on Mac A do not apply to Mac B while opted out.
        currentTime.addTimeInterval(10)
        macA.defaults.set(CameraLabelVisibility.never.rawValue, forKey: AppInfo.cameraLabelVisibilityKey)
        macA.sync.pushCameraLabelVisibility(.never)
        macB.sync.handleExternalChange(
            reason: NSUbiquitousKeyValueStoreServerChange,
            changedKeys: [ICloudSyncController.cameraLabelVisibilitySyncKey]
        )
        #expect(macB.defaults.string(forKey: AppInfo.cameraLabelVisibilityKey) == nil)

        // Re-enabling sync on Mac B does not resurrect the camera deleted while opted out,
        // and still preserves Mac A's camera in iCloud.
        macB.sync.setEnabled(true)
        #expect(try macB.container.mainContext.fetchCount(FetchDescriptor<Camera>()) == 0)
        macA.sync.reconcileAll()
        #expect(try macA.container.mainContext.fetchCount(FetchDescriptor<Camera>()) == 1)
    }

    @Test func cameraDeletedWhileSignedOutPropagatesTombstoneWhenSignedBackIn() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        var macBAvailability = ICloudSyncAvailability.available
        let macBContainer = Persistence.preview(cameras: [])
        let (macBDefaults, macBSuite) = makeDefaults()
        let macBCredentials = InMemoryCameraCredentialStore(synchronizableBacking: cloudKeychain)
        let macBSync = ICloudSyncController(
            context: macBContainer.mainContext,
            keyValueStore: kvs,
            credentialStore: macBCredentials,
            defaults: macBDefaults,
            availabilityProvider: { macBAvailability },
            now: { currentTime },
            credentialRetryDelays: [.milliseconds(10)]
        )
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macBDefaults.removePersistentDomain(forName: macBSuite)
        }
        macA.sync.start()
        macBSync.start()

        let camera = Camera(name: "Patio", streamURLString: "rtsp://192.168.1.95/stream1", sortIndex: 0)
        camera.authenticationRequired = true
        let version = UUID()
        camera.credentialVersion = version
        macA.credentialStore.save(
            StoredCameraCredentials(username: "u", password: "p", version: version),
            for: camera.cameraID,
            synchronizable: true
        )
        macA.container.mainContext.insert(camera)
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [camera.cameraID])
        macBSync.reconcileAll()
        #expect(try macBContainer.mainContext.fetchCount(FetchDescriptor<Camera>()) == 1)

        // Mac B signs out of iCloud (sync still enabled) and deletes the camera.
        macBAvailability = .signedOut
        macBSync.synchronizeIfEnabled()
        currentTime.addTimeInterval(10)
        let macBCamera = try #require(try macBContainer.mainContext.fetch(FetchDescriptor<Camera>()).first)
        let deletedID = macBCamera.cameraID
        macBContainer.mainContext.delete(macBCamera)
        try macBContainer.mainContext.save()
        macBSync.recordCameraDeletion(cameraID: deletedID)

        // Mac B signs back into iCloud: deletion propagates instead of resurrecting the camera.
        currentTime.addTimeInterval(10)
        macBAvailability = .available
        macBSync.synchronizeIfEnabled()

        #expect(try macBContainer.mainContext.fetchCount(FetchDescriptor<Camera>()) == 0)
        #expect(cloudKeychain.loadExact(for: deletedID, synchronizable: true) == nil)

        macA.sync.reconcileAll()
        #expect(try macA.container.mainContext.fetchCount(FetchDescriptor<Camera>()) == 0)
    }

    @Test func preExistingMacsWithSameCameraEndpointDoNotDuplicateOnFirstSync() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }

        // Both Macs already have the same physical camera configured independently with different UUIDs.
        let user = "viewer"
        let credential = "demo"
        let cameraOnA = Camera(
            name: "Front Door",
            streamURLString: "rtsp://\(user):\(credential)@192.168.1.25:8554/stream1",
            sortIndex: 0
        )
        macA.container.mainContext.insert(cameraOnA)
        try macA.container.mainContext.save()

        let sameCameraOnB = Camera(
            name: "Front Door Mac B",
            streamURLString: "rtsp://\(user):\(credential)@192.168.1.25:8554/stream1",
            sortIndex: 0
        )
        let extraCameraOnB = Camera(
            name: "Garage",
            streamURLString: "rtsp://\(user):\(credential)@192.168.1.26:8554/stream1",
            sortIndex: 1
        )
        macB.container.mainContext.insert(sameCameraOnB)
        macB.container.mainContext.insert(extraCameraOnB)
        try macB.container.mainContext.save()

        // Mac A upgrades first, then Mac B upgrades second.
        macA.sync.start()
        currentTime.addTimeInterval(10)
        macB.sync.start()
        macA.sync.reconcileAll()

        let camerasA = try macA.container.mainContext.fetch(
            FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        )
        let camerasB = try macB.container.mainContext.fetch(
            FetchDescriptor<Camera>(sortBy: [SortDescriptor(\Camera.sortIndex)])
        )

        #expect(camerasA.count == 2)
        #expect(camerasB.count == 2)
        #expect(Set(camerasA.map(\.cameraID)) == [cameraOnA.cameraID, extraCameraOnB.cameraID])
        #expect(Set(camerasB.map(\.cameraID)) == [cameraOnA.cameraID, extraCameraOnB.cameraID])
        #expect(cloudKeychain.loadExact(for: sameCameraOnB.cameraID, synchronizable: true) == nil)
        #expect(
            camerasB.first { $0.cameraID == cameraOnA.cameraID }?
                .playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)?
                .absoluteString == "rtsp://\(user):\(credential)@192.168.1.25:8554/stream1"
        )
    }

    @Test func simultaneousFirstSyncWithSameEndpointConvergesToSingleCamera() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }

        let smallerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let largerID = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!

        let cameraA = Camera(
            name: "Front A",
            streamURLString: "https://192.168.1.44/flv?port=1935&app=bcs&stream=channel0_sub.bcs",
            sortIndex: 0,
            cameraID: smallerID
        )
        cameraA.authenticationRequired = false
        macA.container.mainContext.insert(cameraA)
        try macA.container.mainContext.save()

        let cameraB = Camera(
            name: "Front B",
            streamURLString: "https://192.168.1.44/flv?port=1935&app=bcs&stream=channel0_sub.bcs",
            sortIndex: 0,
            cameraID: largerID
        )
        cameraB.authenticationRequired = false
        macB.container.mainContext.insert(cameraB)
        try macB.container.mainContext.save()

        // Simulate both Macs pushing to KVS before receiving each other's record.
        macA.sync.start()
        currentTime.addTimeInterval(1)
        cameraB.updatedAt = currentTime
        try macB.container.mainContext.save()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let recordB = SyncedCameraRecord(
            cameraID: largerID,
            name: cameraB.name,
            streamURLString: cameraB.streamURLString,
            authenticationRequired: false,
            sortIndex: 0,
            isVisible: true,
            updatedAt: currentTime
        )
        kvs.set(try encoder.encode(recordB), forKey: ICloudSyncController.cameraKey(for: largerID))

        // Both Macs reconcile against the KVS containing both IDs for the same endpoint.
        currentTime.addTimeInterval(5)
        macA.sync.reconcileAll()
        macB.sync.start()
        macA.sync.reconcileAll()

        let camerasA = try macA.container.mainContext.fetch(FetchDescriptor<Camera>())
        let camerasB = try macB.container.mainContext.fetch(FetchDescriptor<Camera>())
        #expect(camerasA.map(\.cameraID) == [smallerID])
        #expect(camerasB.map(\.cameraID) == [smallerID])
    }

    @Test func passwordRotationSyncsToOtherMacAndRefreshesOpenEditor() async throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        let cameraA = Camera(name: "Front", streamURLString: "", sortIndex: 0)
        macA.container.mainContext.insert(cameraA)
        try macA.container.mainContext.save()

        let editorA = CameraConfigurationEditor(
            camera: cameraA,
            debounceDuration: .zero,
            credentialStore: macA.credentialStore,
            synchronizesCredentials: { macA.sync.isActive },
            endpointCheck: { _ in }
        )
        let firstCredential = "first"
        let secondCredential = "second"
        editorA.input = makeInput(
            "rtsp://192.168.1.80/stream1",
            user: "viewer",
            credential: firstCredential
        )
        try await waitUntil { cameraA.credentialVersion != nil }
        try Persistence.save(macA.container.mainContext)
        macA.sync.pushCameras(ids: [cameraA.cameraID])

        macB.sync.reconcileAll()
        let cameraB = try #require(try macB.container.mainContext.fetch(FetchDescriptor<Camera>()).first)
        let editorB = CameraConfigurationEditor(
            camera: cameraB,
            debounceDuration: .zero,
            credentialStore: macB.credentialStore,
            synchronizesCredentials: { macB.sync.isActive },
            endpointCheck: { _ in }
        )
        #expect(editorB.input.password == firstCredential)

        // Rotate password on Mac A.
        currentTime.addTimeInterval(15)
        let previousVersion = cameraA.credentialVersion
        editorA.input = makeInput(
            "rtsp://192.168.1.80/stream1",
            user: "viewer",
            credential: secondCredential
        )
        try await waitUntil { cameraA.credentialVersion != previousVersion }
        try Persistence.save(macA.container.mainContext)
        macA.sync.pushCameras(ids: [cameraA.cameraID])

        macB.sync.handleExternalChange(
            reason: NSUbiquitousKeyValueStoreServerChange,
            changedKeys: [ICloudSyncController.cameraKey(for: cameraA.cameraID)]
        )
        editorB.reloadFromCamera()

        #expect(editorB.input.password == secondCredential)
        #expect(
            cameraB.playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)?.absoluteString
                == "rtsp://viewer:\(secondCredential)@192.168.1.80/stream1"
        )
    }

    @Test func reEnablingSyncClearsStaleLocalCredentialWhenRemoteWins() throws {
        let kvs = InMemoryKeyValueSyncStore()
        let cloudKeychain = InMemoryCameraCredentialStore()
        var currentTime = Date(timeIntervalSince1970: 1_700_000_000)

        let macA = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        let macB = makeMac(kvs: kvs, cloudKeychain: cloudKeychain, clock: { currentTime })
        defer {
            macA.defaults.removePersistentDomain(forName: macA.suiteName)
            macB.defaults.removePersistentDomain(forName: macB.suiteName)
        }
        macA.sync.start()
        macB.sync.start()

        let cameraA = Camera(name: "Driveway", streamURLString: "rtsp://192.168.1.90/stream1", sortIndex: 0)
        cameraA.authenticationRequired = true
        let initialVersion = UUID()
        cameraA.credentialVersion = initialVersion
        macA.credentialStore.save(
            StoredCameraCredentials(username: "u", password: "v1", version: initialVersion),
            for: cameraA.cameraID,
            synchronizable: true
        )
        macA.container.mainContext.insert(cameraA)
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [cameraA.cameraID])
        macB.sync.reconcileAll()

        // Opt out on Mac B and write a local-only credential at t+10.
        macB.sync.setEnabled(false)
        currentTime.addTimeInterval(10)
        let cameraB = try #require(try macB.container.mainContext.fetch(FetchDescriptor<Camera>()).first)
        let localVersion = UUID()
        macB.credentialStore.save(
            StoredCameraCredentials(username: "u", password: "local-v2", version: localVersion),
            for: cameraB.cameraID,
            synchronizable: false
        )
        cameraB.credentialVersion = localVersion
        cameraB.updatedAt = currentTime
        try macB.container.mainContext.save()

        // Mac A updates the cloud credential later at t+20.
        currentTime.addTimeInterval(10)
        let cloudVersion = UUID()
        macA.credentialStore.save(
            StoredCameraCredentials(username: "u", password: "cloud-v3", version: cloudVersion),
            for: cameraA.cameraID,
            synchronizable: true
        )
        cameraA.credentialVersion = cloudVersion
        try macA.container.mainContext.save()
        macA.sync.pushCameras(ids: [cameraA.cameraID])

        // Re-enable sync on Mac B: Mac A's newer cloud version wins and removes stale local override.
        macB.sync.setEnabled(true)

        #expect(cameraB.credentialVersion == cloudVersion)
        #expect(macB.credentialStore.loadExact(for: cameraB.cameraID, synchronizable: false) == nil)
        #expect(
            cameraB.playableStreamURL(using: macB.credentialStore, preferSynchronizable: true)?.absoluteString
                == "rtsp://u:cloud-v3@192.168.1.90/stream1"
        )
    }

    @Test func unsignedKeychainFallbackKeepsLocalPlaybackWorkingWithoutLeakingToKVS() async throws {
        let unavailableStore = InMemoryCameraCredentialStore(simulatedWriteResult: .unavailable)
        let camera = Camera(name: "Front Door", streamURLString: "")
        let editor = CameraConfigurationEditor(
            camera: camera,
            debounceDuration: .zero,
            credentialStore: unavailableStore,
            synchronizesCredentials: { false },
            endpointCheck: { _ in }
        )

        let fallbackCredential = "fallback"
        editor.input = makeInput(
            "rtsp://192.168.1.70/stream1",
            user: "viewer",
            credential: fallbackCredential
        )
        try await waitUntil { camera.streamURLString.contains("192.168.1.70") }

        #expect(camera.playableStreamURL(using: unavailableStore, preferSynchronizable: false)?.absoluteString
            == "rtsp://viewer:\(fallbackCredential)@192.168.1.70/stream1")

        // SyncedCameraRecord still strips credentials defensively.
        let record = SyncedCameraRecord(
            cameraID: camera.cameraID,
            name: camera.name,
            streamURLString: camera.streamURLString,
            authenticationRequired: camera.authenticationRequired,
            sortIndex: camera.sortIndex,
            isVisible: camera.isVisible,
            updatedAt: Date()
        )
        #expect(record.streamURLString == "rtsp://192.168.1.70/stream1")
    }

    private func makeInput(_ address: String, user: String, credential: String) -> CameraInput {
        var input = CameraInput(address)
        input.username = user
        input.password = credential
        return input
    }

    private func waitUntil(
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for asynchronous sync state")
    }
}
