import Combine
import Foundation
import Security
import SwiftData

enum ICloudSyncSettings {
    static let enabledKey = "iCloudSyncEnabled"
    static let defaultEnabled = true

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? defaultEnabled
    }
}

enum ICloudSyncAvailability: Equatable, Sendable {
    case available
    case signedOut
    case unavailable
}

protocol KeyValueSyncStoring: AnyObject {
    func data(forKey key: String) -> Data?
    func set(_ value: Data?, forKey key: String)
    func removeObject(forKey key: String)
    var dictionaryRepresentation: [String: Any] { get }
    @discardableResult func synchronize() -> Bool
}

extension NSUbiquitousKeyValueStore: KeyValueSyncStoring {}

struct SyncedCameraRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var cameraID: UUID
    var isDeleted: Bool
    var name: String
    var streamURLString: String
    var authenticationRequired: Bool?
    var requiresAddressChange: Bool?
    var sortIndex: Int
    var isVisible: Bool
    var credentialVersion: UUID?
    var updatedAt: Date

    init(
        cameraID: UUID,
        isDeleted: Bool = false,
        name: String = "",
        streamURLString: String = "",
        authenticationRequired: Bool? = nil,
        requiresAddressChange: Bool? = nil,
        sortIndex: Int = 0,
        isVisible: Bool = true,
        credentialVersion: UUID? = nil,
        updatedAt: Date
    ) {
        schemaVersion = Self.currentSchemaVersion
        self.cameraID = cameraID
        self.isDeleted = isDeleted
        self.name = name
        self.streamURLString = CameraURLCredentials.strip(from: streamURLString).sanitizedURLString
        self.authenticationRequired = authenticationRequired
        self.requiresAddressChange = requiresAddressChange
        self.sortIndex = sortIndex
        self.isVisible = isVisible
        self.credentialVersion = credentialVersion
        self.updatedAt = updatedAt
    }
    func matchesContent(of other: SyncedCameraRecord) -> Bool {
        isDeleted == other.isDeleted
            && name == other.name
            && streamURLString == other.streamURLString
            && authenticationRequired == other.authenticationRequired
            && requiresAddressChange == other.requiresAddressChange
            && sortIndex == other.sortIndex
            && isVisible == other.isVisible
            && credentialVersion == other.credentialVersion
    }
}

struct SyncedSettingRecord<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    static var currentSchemaVersion: Int { 1 }

    var schemaVersion: Int
    var value: Value
    var updatedAt: Date

    init(value: Value, updatedAt: Date) {
        schemaVersion = Self.currentSchemaVersion
        self.value = value
        self.updatedAt = updatedAt
    }
}

@MainActor
final class ICloudSyncController: ObservableObject {
    static let cameraKeyPrefix = "camera."
    static let cameraLabelVisibilitySyncKey = "setting.\(AppInfo.cameraLabelVisibilityKey)"
    static let backgroundStreamingSyncKey = "setting.\(BackgroundStreaming.enabledKey)"

    private static let labelVisibilityTimestampKey = "sync.timestamp.\(AppInfo.cameraLabelVisibilityKey)"
    private static let backgroundStreamingTimestampKey = "sync.timestamp.\(BackgroundStreaming.enabledKey)"
    private static let pendingDeletionsKey = "sync.pendingDeletions"
    private static let suppressedDeletionsKey = "sync.suppressedDeletions"
    private static let tombstoneRetentionInterval: TimeInterval = 90 * 24 * 60 * 60
    private static let defaultCredentialRetryDelays: [Duration] = [
        .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15),
    ]

    @Published private(set) var isEnabled: Bool
    @Published private(set) var availability: ICloudSyncAvailability
    @Published private(set) var syncRevision = 0

    let credentialStore: any CameraCredentialStoring
    var onRemoteUpdate: (() -> Void)?

    private let context: ModelContext
    private let keyValueStoreProvider: () -> (any KeyValueSyncStoring)?
    private var keyValueStore: (any KeyValueSyncStoring)?
    private let defaults: UserDefaults
    private let notificationCenter: NotificationCenter
    private let availabilityProvider: () -> ICloudSyncAvailability
    private let now: () -> Date
    private let credentialRetryDelays: [Duration]
    private var observations: [NSObjectProtocol] = []
    private var credentialRetryTask: Task<Void, Never>?
    private var pendingCredentialCameraIDs: Set<UUID> = []
    private var started = false
    private(set) var isApplyingRemoteChanges = false

    init(
        context: ModelContext,
        keyValueStore: (any KeyValueSyncStoring)? = nil,
        keyValueStoreProvider: (() -> (any KeyValueSyncStoring)?)? = nil,
        credentialStore: any CameraCredentialStoring = CameraCredentialStore.shared,
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        availabilityProvider: (() -> ICloudSyncAvailability)? = nil,
        now: @escaping () -> Date = Date.init,
        credentialRetryDelays: [Duration] = ICloudSyncController.defaultCredentialRetryDelays
    ) {
        self.context = context
        self.keyValueStore = keyValueStore
        if let keyValueStoreProvider {
            self.keyValueStoreProvider = keyValueStoreProvider
        } else if let keyValueStore {
            self.keyValueStoreProvider = { keyValueStore }
        } else {
            self.keyValueStoreProvider = {
                Self.processHasICloudKVSEntitlement() ? NSUbiquitousKeyValueStore.default : nil
            }
        }
        self.credentialStore = credentialStore
        self.defaults = defaults
        self.notificationCenter = notificationCenter
        self.availabilityProvider = availabilityProvider ?? Self.systemAvailability
        self.now = now
        self.credentialRetryDelays = credentialRetryDelays
        isEnabled = ICloudSyncSettings.isEnabled(in: defaults)
        availability = self.availabilityProvider()
    }

    isolated deinit {
        credentialRetryTask?.cancel()
        observations.forEach(notificationCenter.removeObserver)
    }

    var isActive: Bool {
        isEnabled && availability == .available && resolvedKeyValueStore() != nil
    }

    func start() {
        guard !started else { return }
        started = true
        availability = availabilityProvider()
        migrateEmbeddedCredentialsIfNeeded()
        installObservers()
        if isActive {
            resolvedKeyValueStore()?.synchronize()
            reconcileAll()
        }
    }

    func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: ICloudSyncSettings.enabledKey)
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        availability = availabilityProvider()
        if isActive {
            migrateEmbeddedCredentialsIfNeeded()
            promoteLocalCredentialsToCloud()
            resolvedKeyValueStore()?.synchronize()
            reconcileAll()
        } else {
            credentialRetryTask?.cancel()
            credentialRetryTask = nil
        }
    }

    func synchronizeIfEnabled() {
        availability = availabilityProvider()
        guard isActive else { return }
        resolvedKeyValueStore()?.synchronize()
        reconcileAll()
    }

    func pushCameras(ids: Set<UUID>) {
        guard !isApplyingRemoteChanges, !ids.isEmpty else { return }
        let timestamp = now()
        guard let cameras = try? context.fetch(FetchDescriptor<Camera>()) else { return }
        var didWrite = false
        for camera in cameras where ids.contains(camera.cameraID) {
            if pushCamera(camera, timestamp: timestamp) {
                didWrite = true
            }
        }
        if didWrite {
            try? Persistence.save(context)
            if isActive {
                resolvedKeyValueStore()?.synchronize()
            }
        }
    }

    @discardableResult
    func pushCamera(_ camera: Camera, timestamp: Date? = nil) -> Bool {
        guard !isApplyingRemoteChanges else { return false }
        let effectiveTimestamp = timestamp ?? now()
        guard isActive, let store = resolvedKeyValueStore() else {
            if camera.updatedAt == nil || camera.updatedAt! < effectiveTimestamp {
                camera.updatedAt = effectiveTimestamp
                return true
            }
            return false
        }

        let key = Self.cameraKey(for: camera.cameraID)
        let existingRecord = store.data(forKey: key)
            .flatMap { decode(SyncedCameraRecord.self, from: $0) }
        let isBlank = camera.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && camera.streamURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isBlank && existingRecord == nil {
            return false
        }

        migrateEmbeddedCredentials(for: camera)
        ensureSynchronizableCredentials(for: camera)

        let candidate = SyncedCameraRecord(
            cameraID: camera.cameraID,
            isDeleted: false,
            name: camera.name,
            streamURLString: camera.streamURLString,
            authenticationRequired: camera.authenticationRequired,
            requiresAddressChange: camera.requiresAddressChange,
            sortIndex: camera.sortIndex,
            isVisible: camera.isVisible,
            credentialVersion: camera.credentialVersion,
            updatedAt: effectiveTimestamp
        )
        if let existingRecord, existingRecord.matchesContent(of: candidate) {
            return false
        }

        let recordTimestamp = max(effectiveTimestamp, camera.updatedAt ?? effectiveTimestamp)
        camera.updatedAt = recordTimestamp
        var record = candidate
        record.updatedAt = recordTimestamp
        write(record, forKey: key, to: store)
        return true
    }

    func recordCameraDeletion(cameraID: UUID) {
        let syncCredentials = isActive
        credentialStore.delete(for: cameraID, includeSynchronizable: syncCredentials)

        guard !isApplyingRemoteChanges else { return }
        let deletedAt = now()

        if isActive, let store = resolvedKeyValueStore() {
            removePendingDeletion(for: cameraID)
            removeSuppressedDeletion(for: cameraID)
            let key = Self.cameraKey(for: cameraID)
            guard store.data(forKey: key) != nil else { return }

            let tombstone = SyncedCameraRecord(
                cameraID: cameraID,
                isDeleted: true,
                updatedAt: deletedAt
            )
            write(tombstone, forKey: key, to: store)
            store.synchronize()
        } else if isEnabled {
            setPendingDeletion(deletedAt, for: cameraID)
            removeSuppressedDeletion(for: cameraID)
        } else {
            setSuppressedDeletion(deletedAt, for: cameraID)
            removePendingDeletion(for: cameraID)
        }
    }

    @discardableResult
    func copyCredentials(from sourceID: UUID, to destinationID: UUID) -> UUID? {
        let preferSynchronizable = isActive
        guard let existing = credentialStore.load(
            for: sourceID,
            preferSynchronizable: preferSynchronizable
        ) else {
            return nil
        }
        let copied = StoredCameraCredentials(existing.credentials, version: UUID())
        let result = credentialStore.save(
            copied,
            for: destinationID,
            synchronizable: preferSynchronizable
        )
        return result == .saved ? copied.version : nil
    }

    func pushCameraLabelVisibility(_ visibility: CameraLabelVisibility) {
        guard !isApplyingRemoteChanges else { return }
        if isActive, let store = resolvedKeyValueStore() {
            let existing = store.data(forKey: Self.cameraLabelVisibilitySyncKey)
                .flatMap { decode(SyncedSettingRecord<String>.self, from: $0) }
            if existing?.value == visibility.rawValue {
                return
            }
            let timestamp = now()
            defaults.set(timestamp.timeIntervalSince1970, forKey: Self.labelVisibilityTimestampKey)
            write(
                SyncedSettingRecord(value: visibility.rawValue, updatedAt: timestamp),
                forKey: Self.cameraLabelVisibilitySyncKey,
                to: store
            )
            store.synchronize()
        } else {
            let timestamp = now()
            defaults.set(timestamp.timeIntervalSince1970, forKey: Self.labelVisibilityTimestampKey)
        }
    }

    func pushBackgroundStreamingEnabled(_ enabled: Bool) {
        guard !isApplyingRemoteChanges else { return }
        if isActive, let store = resolvedKeyValueStore() {
            let existing = store.data(forKey: Self.backgroundStreamingSyncKey)
                .flatMap { decode(SyncedSettingRecord<Bool>.self, from: $0) }
            if existing?.value == enabled {
                return
            }
            let timestamp = now()
            defaults.set(timestamp.timeIntervalSince1970, forKey: Self.backgroundStreamingTimestampKey)
            write(
                SyncedSettingRecord(value: enabled, updatedAt: timestamp),
                forKey: Self.backgroundStreamingSyncKey,
                to: store
            )
            store.synchronize()
        } else {
            let timestamp = now()
            defaults.set(timestamp.timeIntervalSince1970, forKey: Self.backgroundStreamingTimestampKey)
        }
    }

    func handleExternalChange(reason: Int, changedKeys: [String]?) {
        availability = availabilityProvider()
        guard isActive, let store = resolvedKeyValueStore() else { return }

        if reason == NSUbiquitousKeyValueStoreQuotaViolationChange {
            pruneOldTombstones(in: store)
            return
        }

        if reason == NSUbiquitousKeyValueStoreInitialSyncChange
            || reason == NSUbiquitousKeyValueStoreAccountChange
            || changedKeys == nil
        {
            reconcileAll()
            return
        }

        guard let changedKeys, !changedKeys.isEmpty else { return }
        applyRemoteChanges(forKeys: changedKeys, from: store)
    }

    func reconcileAll() {
        guard isActive, let store = resolvedKeyValueStore() else { return }
        var remoteApplied = false
        var localPushed = false

        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        let localCameras = (try? context.fetch(FetchDescriptor<Camera>())) ?? []
        var localByID = Dictionary(uniqueKeysWithValues: localCameras.map { ($0.cameraID, $0) })

        if flushPendingDeletions(in: store, localByID: localByID) {
            localPushed = true
        }

        let snapshot = store.dictionaryRepresentation
        let remoteRecords = snapshot.keys
            .filter { $0.hasPrefix(Self.cameraKeyPrefix) }
            .compactMap { key in
                store.data(forKey: key).flatMap { decode(SyncedCameraRecord.self, from: $0) }
            }
            .sorted { $0.cameraID.uuidString < $1.cameraID.uuidString }

        var seenRemoteIDs = Set<UUID>()
        for record in remoteRecords {
            seenRemoteIDs.insert(record.cameraID)
            let outcome = reconcileCamera(record: record, localByID: &localByID, store: store)
            if outcome.appliedRemote { remoteApplied = true }
            if outcome.pushedLocal { localPushed = true }
        }

        for camera in localByID.values.sorted(by: { $0.sortIndex < $1.sortIndex })
            where !seenRemoteIDs.contains(camera.cameraID)
        {
            let isBlank = camera.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && camera.streamURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard !isBlank else { continue }
            migrateEmbeddedCredentials(for: camera)
            ensureSynchronizableCredentials(for: camera)
            let timestamp = camera.updatedAt ?? now()
            camera.updatedAt = timestamp
            let record = SyncedCameraRecord(
                cameraID: camera.cameraID,
                isDeleted: false,
                name: camera.name,
                streamURLString: camera.streamURLString,
                authenticationRequired: camera.authenticationRequired,
                requiresAddressChange: camera.requiresAddressChange,
                sortIndex: camera.sortIndex,
                isVisible: camera.isVisible,
                credentialVersion: camera.credentialVersion,
                updatedAt: timestamp
            )
            write(record, forKey: Self.cameraKey(for: camera.cameraID), to: store)
            localPushed = true
        }

        let labelOutcome = reconcileCameraLabelVisibility(in: store)
        remoteApplied = remoteApplied || labelOutcome.appliedRemote
        localPushed = localPushed || labelOutcome.pushedLocal

        let streamingOutcome = reconcileBackgroundStreaming(in: store)
        remoteApplied = remoteApplied || streamingOutcome.appliedRemote
        localPushed = localPushed || streamingOutcome.pushedLocal

        try? Persistence.save(context)
        if localPushed {
            store.synchronize()
        }

        scheduleCredentialRetriesIfNeeded()

        if remoteApplied {
            syncRevision &+= 1
            onRemoteUpdate?()
        }
    }

    func refreshPendingCredentials() {
        let cameras = (try? context.fetch(FetchDescriptor<Camera>())) ?? []
        let stillPending = Set(camerasAwaitingCredentials(in: cameras).map(\.cameraID))
        let resolved = pendingCredentialCameraIDs.subtracting(stillPending)
        pendingCredentialCameraIDs = stillPending
        if stillPending.isEmpty {
            credentialRetryTask?.cancel()
            credentialRetryTask = nil
        }
        if !resolved.isEmpty {
            syncRevision &+= 1
            onRemoteUpdate?()
        }
    }

    func migrateEmbeddedCredentialsIfNeeded() {
        guard let cameras = try? context.fetch(FetchDescriptor<Camera>()) else { return }
        var changed = false
        for camera in cameras {
            if migrateEmbeddedCredentials(for: camera) {
                changed = true
            }
        }
        if changed {
            try? Persistence.save(context)
        }
    }

    // MARK: - Private

    @discardableResult
    private func migrateEmbeddedCredentials(for camera: Camera) -> Bool {
        let (sanitized, embedded) = CameraURLCredentials.strip(from: camera.streamURLString)
        guard let embedded else { return false }

        let synchronizable = isActive
        let existing = credentialStore.loadExact(for: camera.cameraID, synchronizable: synchronizable)
        let version: UUID
        if let existing, existing.credentials == embedded {
            version = existing.version
        } else {
            version = camera.credentialVersion ?? UUID()
            let result = credentialStore.save(
                StoredCameraCredentials(embedded, version: version),
                for: camera.cameraID,
                synchronizable: synchronizable
            )
            guard result == .saved else { return false }
        }

        var changed = false
        if camera.streamURLString != sanitized {
            camera.streamURLString = sanitized
            changed = true
        }
        if camera.authenticationRequired == nil {
            camera.authenticationRequired = true
            changed = true
        }
        if camera.credentialVersion != version {
            camera.credentialVersion = version
            changed = true
        }
        return changed
    }

    private func promoteLocalCredentialsToCloud() {
        guard isActive else { return }
        guard let cameras = try? context.fetch(FetchDescriptor<Camera>()) else { return }
        for camera in cameras {
            guard credentialStore.loadExact(for: camera.cameraID, synchronizable: true) == nil,
                  let local = credentialStore.loadExact(for: camera.cameraID, synchronizable: false) else {
                continue
            }
            if credentialStore.save(local, for: camera.cameraID, synchronizable: true) == .saved,
               camera.credentialVersion != local.version {
                camera.credentialVersion = local.version
            }
        }
        try? Persistence.save(context)
    }

    private func ensureSynchronizableCredentials(for camera: Camera) {
        guard isActive else { return }
        guard let local = credentialStore.loadExact(for: camera.cameraID, synchronizable: false) else {
            return
        }
        let cloud = credentialStore.loadExact(for: camera.cameraID, synchronizable: true)
        if cloud == nil || (camera.credentialVersion == local.version && cloud?.version != local.version) {
            if credentialStore.save(local, for: camera.cameraID, synchronizable: true) == .saved,
               camera.credentialVersion != local.version {
                camera.credentialVersion = local.version
            }
        }
    }

    private func applyRemoteChanges(forKeys keys: [String], from store: any KeyValueSyncStoring) {
        var remoteApplied = false
        var localPushed = false

        isApplyingRemoteChanges = true
        defer { isApplyingRemoteChanges = false }

        let localCameras = (try? context.fetch(FetchDescriptor<Camera>())) ?? []
        var localByID = Dictionary(uniqueKeysWithValues: localCameras.map { ($0.cameraID, $0) })

        if flushPendingDeletions(in: store, localByID: localByID) {
            localPushed = true
        }

        let cameraRecords = keys
            .filter { $0.hasPrefix(Self.cameraKeyPrefix) }
            .compactMap { key in
                store.data(forKey: key).flatMap { decode(SyncedCameraRecord.self, from: $0) }
            }
            .sorted { $0.cameraID.uuidString < $1.cameraID.uuidString }

        for record in cameraRecords {
            let outcome = reconcileCamera(record: record, localByID: &localByID, store: store)
            if outcome.appliedRemote { remoteApplied = true }
            if outcome.pushedLocal { localPushed = true }
        }

        for key in keys {
            if key == Self.cameraLabelVisibilitySyncKey {
                let outcome = reconcileCameraLabelVisibility(in: store)
                if outcome.appliedRemote { remoteApplied = true }
                if outcome.pushedLocal { localPushed = true }
            } else if key == Self.backgroundStreamingSyncKey {
                let outcome = reconcileBackgroundStreaming(in: store)
                if outcome.appliedRemote { remoteApplied = true }
                if outcome.pushedLocal { localPushed = true }
            }
        }

        try? Persistence.save(context)
        if localPushed {
            store.synchronize()
        }

        scheduleCredentialRetriesIfNeeded()

        if remoteApplied {
            syncRevision &+= 1
            onRemoteUpdate?()
        }
    }

    private struct ReconcileOutcome {
        var appliedRemote = false
        var pushedLocal = false
    }

    private func reconcileCamera(
        record: SyncedCameraRecord,
        localByID: inout [UUID: Camera],
        store: any KeyValueSyncStoring
    ) -> ReconcileOutcome {
        if record.isDeleted {
            removeSuppressedDeletion(for: record.cameraID)
            guard let local = localByID[record.cameraID] else { return ReconcileOutcome() }
            let localUpdatedAt = local.updatedAt ?? .distantPast
            if localUpdatedAt <= record.updatedAt {
                context.delete(local)
                localByID.removeValue(forKey: record.cameraID)
                credentialStore.delete(for: local.cameraID, includeSynchronizable: false)
                return ReconcileOutcome(appliedRemote: true)
            } else {
                migrateEmbeddedCredentials(for: local)
                ensureSynchronizableCredentials(for: local)
                let refreshed = SyncedCameraRecord(
                    cameraID: local.cameraID,
                    isDeleted: false,
                    name: local.name,
                    streamURLString: local.streamURLString,
                    authenticationRequired: local.authenticationRequired,
                    requiresAddressChange: local.requiresAddressChange,
                    sortIndex: local.sortIndex,
                    isVisible: local.isVisible,
                    credentialVersion: local.credentialVersion,
                    updatedAt: localUpdatedAt
                )
                write(refreshed, forKey: Self.cameraKey(for: local.cameraID), to: store)
                return ReconcileOutcome(pushedLocal: true)
            }
        }

        guard let local = localByID[record.cameraID] else {
            if let suppressedAt = suppressedDeletion(for: record.cameraID) {
                if record.updatedAt <= suppressedAt {
                    return ReconcileOutcome()
                }
                removeSuppressedDeletion(for: record.cameraID)
            }

            var pushedLocal = false
            if record.requiresAddressChange != true,
               let remoteEndpoint = CameraURLCredentials.endpointIdentity(for: record.streamURLString),
               let duplicateLocal = localByID.values.first(where: { candidate in
                   candidate.cameraID != record.cameraID
                       && candidate.requiresAddressChange != true
                       && CameraURLCredentials.endpointIdentity(for: candidate.streamURLString) == remoteEndpoint
               })
            {
                if duplicateLocal.updatedAt == nil {
                    // Pre-sync local camera matching an existing remote camera by endpoint:
                    // adopt the remote camera ID instead of creating a duplicate.
                    context.delete(duplicateLocal)
                    localByID.removeValue(forKey: duplicateLocal.cameraID)
                    credentialStore.delete(for: duplicateLocal.cameraID, includeSynchronizable: true)
                } else if record.cameraID.uuidString < duplicateLocal.cameraID.uuidString {
                    // Simultaneous sync race: deterministic smaller UUID wins.
                    let duplicateID = duplicateLocal.cameraID
                    let duplicateUpdatedAt = duplicateLocal.updatedAt ?? .distantPast
                    context.delete(duplicateLocal)
                    localByID.removeValue(forKey: duplicateID)
                    credentialStore.delete(for: duplicateID, includeSynchronizable: true)
                    let duplicateKey = Self.cameraKey(for: duplicateID)
                    if store.data(forKey: duplicateKey) != nil {
                        let tombstone = SyncedCameraRecord(
                            cameraID: duplicateID,
                            isDeleted: true,
                            updatedAt: max(now(), duplicateUpdatedAt.addingTimeInterval(0.01))
                        )
                        write(tombstone, forKey: duplicateKey, to: store)
                        pushedLocal = true
                    }
                } else {
                    // Simultaneous sync race: existing local camera has smaller UUID and wins.
                    let tombstone = SyncedCameraRecord(
                        cameraID: record.cameraID,
                        isDeleted: true,
                        updatedAt: max(now(), record.updatedAt.addingTimeInterval(0.01))
                    )
                    write(tombstone, forKey: Self.cameraKey(for: record.cameraID), to: store)
                    credentialStore.delete(for: record.cameraID, includeSynchronizable: true)
                    return ReconcileOutcome(pushedLocal: true)
                }
            }

            let camera = Camera(
                name: record.name,
                streamURLString: CameraURLCredentials.strip(from: record.streamURLString).sanitizedURLString,
                sortIndex: record.sortIndex,
                isVisible: record.isVisible,
                cameraID: record.cameraID
            )
            camera.authenticationRequired = record.authenticationRequired
            camera.requiresAddressChange = record.requiresAddressChange
            camera.credentialVersion = record.credentialVersion
            camera.updatedAt = record.updatedAt
            context.insert(camera)
            localByID[camera.cameraID] = camera
            return ReconcileOutcome(appliedRemote: true, pushedLocal: pushedLocal)
        }

        let localUpdatedAt = local.updatedAt ?? .distantPast
        if record.updatedAt > localUpdatedAt {
            let sanitizedURL = CameraURLCredentials.strip(from: record.streamURLString).sanitizedURLString
            var changed = false
            if local.name != record.name { local.name = record.name; changed = true }
            if local.streamURLString != sanitizedURL { local.streamURLString = sanitizedURL; changed = true }
            if local.authenticationRequired != record.authenticationRequired {
                local.authenticationRequired = record.authenticationRequired
                changed = true
            }
            if local.requiresAddressChange != record.requiresAddressChange {
                local.requiresAddressChange = record.requiresAddressChange
                changed = true
            }
            if local.sortIndex != record.sortIndex { local.sortIndex = record.sortIndex; changed = true }
            if local.isVisible != record.isVisible { local.isVisible = record.isVisible; changed = true }
            if local.credentialVersion != record.credentialVersion {
                local.credentialVersion = record.credentialVersion
                credentialStore.delete(for: local.cameraID, includeSynchronizable: false)
                changed = true
            }
            local.updatedAt = record.updatedAt
            return ReconcileOutcome(appliedRemote: changed)
        } else if localUpdatedAt > record.updatedAt {
            migrateEmbeddedCredentials(for: local)
            ensureSynchronizableCredentials(for: local)
            let updatedRecord = SyncedCameraRecord(
                cameraID: local.cameraID,
                isDeleted: false,
                name: local.name,
                streamURLString: local.streamURLString,
                authenticationRequired: local.authenticationRequired,
                requiresAddressChange: local.requiresAddressChange,
                sortIndex: local.sortIndex,
                isVisible: local.isVisible,
                credentialVersion: local.credentialVersion,
                updatedAt: localUpdatedAt
            )
            write(updatedRecord, forKey: Self.cameraKey(for: local.cameraID), to: store)
            return ReconcileOutcome(pushedLocal: true)
        }

        return ReconcileOutcome()
    }

    private func reconcileCameraLabelVisibility(in store: any KeyValueSyncStoring) -> ReconcileOutcome {
        let remoteRecord = store.data(forKey: Self.cameraLabelVisibilitySyncKey)
            .flatMap { decode(SyncedSettingRecord<String>.self, from: $0) }
        let localRaw = defaults.string(forKey: AppInfo.cameraLabelVisibilityKey)
        let localTimestamp = storedTimestamp(forKey: Self.labelVisibilityTimestampKey)

        if let remoteRecord,
           CameraLabelVisibility(rawValue: remoteRecord.value) != nil,
           localRaw == nil || remoteRecord.updatedAt > (localTimestamp ?? .distantPast)
        {
            let changed = localRaw != remoteRecord.value
            defaults.set(remoteRecord.value, forKey: AppInfo.cameraLabelVisibilityKey)
            defaults.set(remoteRecord.updatedAt.timeIntervalSince1970, forKey: Self.labelVisibilityTimestampKey)
            return ReconcileOutcome(appliedRemote: changed)
        }

        if let localRaw, CameraLabelVisibility(rawValue: localRaw) != nil {
            let effectiveTimestamp = localTimestamp ?? now()
            if remoteRecord == nil || effectiveTimestamp > remoteRecord!.updatedAt {
                defaults.set(effectiveTimestamp.timeIntervalSince1970, forKey: Self.labelVisibilityTimestampKey)
                write(
                    SyncedSettingRecord(value: localRaw, updatedAt: effectiveTimestamp),
                    forKey: Self.cameraLabelVisibilitySyncKey,
                    to: store
                )
                return ReconcileOutcome(pushedLocal: true)
            }
        }

        return ReconcileOutcome()
    }

    private func reconcileBackgroundStreaming(in store: any KeyValueSyncStoring) -> ReconcileOutcome {
        let remoteRecord = store.data(forKey: Self.backgroundStreamingSyncKey)
            .flatMap { decode(SyncedSettingRecord<Bool>.self, from: $0) }
        let localValue = defaults.object(forKey: BackgroundStreaming.enabledKey) as? Bool
        let localTimestamp = storedTimestamp(forKey: Self.backgroundStreamingTimestampKey)

        if let remoteRecord,
           localValue == nil || remoteRecord.updatedAt > (localTimestamp ?? .distantPast)
        {
            let changed = localValue != remoteRecord.value
            defaults.set(remoteRecord.value, forKey: BackgroundStreaming.enabledKey)
            defaults.set(remoteRecord.updatedAt.timeIntervalSince1970, forKey: Self.backgroundStreamingTimestampKey)
            return ReconcileOutcome(appliedRemote: changed)
        }

        if let localValue {
            let effectiveTimestamp = localTimestamp ?? now()
            if remoteRecord == nil || effectiveTimestamp > remoteRecord!.updatedAt {
                defaults.set(effectiveTimestamp.timeIntervalSince1970, forKey: Self.backgroundStreamingTimestampKey)
                write(
                    SyncedSettingRecord(value: localValue, updatedAt: effectiveTimestamp),
                    forKey: Self.backgroundStreamingSyncKey,
                    to: store
                )
                return ReconcileOutcome(pushedLocal: true)
            }
        }

        return ReconcileOutcome()
    }

    private func camerasAwaitingCredentials(in cameras: [Camera]) -> [Camera] {
        cameras.filter { camera in
            guard camera.authenticationRequired == true,
                  !CameraURLCredentials.containsCredentials(in: camera.streamURLString) else {
                return false
            }
            guard let stored = credentialStore.load(for: camera.cameraID, preferSynchronizable: isActive) else {
                return true
            }
            if let expectedVersion = camera.credentialVersion {
                return stored.version != expectedVersion
            }
            return false
        }
    }

    private func scheduleCredentialRetriesIfNeeded() {
        let cameras = (try? context.fetch(FetchDescriptor<Camera>())) ?? []
        let pending = Set(camerasAwaitingCredentials(in: cameras).map(\.cameraID))
        pendingCredentialCameraIDs = pending
        guard !pending.isEmpty else {
            credentialRetryTask?.cancel()
            credentialRetryTask = nil
            return
        }

        credentialRetryTask?.cancel()
        let delays = credentialRetryDelays
        credentialRetryTask = Task { @MainActor [weak self] in
            for delay in delays {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                self.refreshPendingCredentials()
                if self.pendingCredentialCameraIDs.isEmpty {
                    return
                }
            }
            self?.credentialRetryTask = nil
        }
    }

    private func installObservers() {
        if let store = resolvedKeyValueStore() as? NSUbiquitousKeyValueStore {
            let kvsObserver = notificationCenter.addObserver(
                forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                object: store,
                queue: .main
            ) { [weak self] notification in
                let reason = notification.userInfo?[NSUbiquitousKeyValueStoreChangeReasonKey] as? Int
                    ?? NSUbiquitousKeyValueStoreServerChange
                let keys = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
                Task { @MainActor [weak self] in
                    self?.handleExternalChange(reason: reason, changedKeys: keys)
                }
            }
            observations.append(kvsObserver)
        }

        let identityObserver = notificationCenter.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.availability
                self.availability = self.availabilityProvider()
                if self.isActive && previous != .available {
                    self.resolvedKeyValueStore()?.synchronize()
                    self.reconcileAll()
                }
            }
        }
        observations.append(identityObserver)
    }

    private func pruneOldTombstones(in store: any KeyValueSyncStoring) {
        let cutoff = now().addingTimeInterval(-Self.tombstoneRetentionInterval)
        var removed = false
        for key in store.dictionaryRepresentation.keys where key.hasPrefix(Self.cameraKeyPrefix) {
            guard let data = store.data(forKey: key),
                  let record = decode(SyncedCameraRecord.self, from: data),
                  record.isDeleted,
                  record.updatedAt < cutoff else {
                continue
            }
            store.removeObject(forKey: key)
            removed = true
        }
        if removed {
            store.synchronize()
        }
    }

    private func resolvedKeyValueStore() -> (any KeyValueSyncStoring)? {
        if let keyValueStore { return keyValueStore }
        let resolved = keyValueStoreProvider()
        keyValueStore = resolved
        return resolved
    }

    private func storedTimestamp(forKey key: String) -> Date? {
        guard let seconds = defaults.object(forKey: key) as? Double else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private func flushPendingDeletions(
        in store: any KeyValueSyncStoring,
        localByID: [UUID: Camera]
    ) -> Bool {
        var pending = storedDeletionMap(forKey: Self.pendingDeletionsKey)
        guard !pending.isEmpty else { return false }
        var pushed = false

        for (idString, seconds) in pending {
            guard let cameraID = UUID(uuidString: idString) else {
                pending.removeValue(forKey: idString)
                continue
            }
            if localByID[cameraID] != nil {
                pending.removeValue(forKey: idString)
                continue
            }

            let deletedAt = Date(timeIntervalSince1970: seconds)
            let key = Self.cameraKey(for: cameraID)
            if let data = store.data(forKey: key),
               let remote = decode(SyncedCameraRecord.self, from: data),
               !remote.isDeleted
            {
                if remote.updatedAt <= deletedAt {
                    let tombstone = SyncedCameraRecord(
                        cameraID: cameraID,
                        isDeleted: true,
                        updatedAt: deletedAt
                    )
                    write(tombstone, forKey: key, to: store)
                    credentialStore.delete(for: cameraID, includeSynchronizable: true)
                    pushed = true
                }
            } else {
                credentialStore.delete(for: cameraID, includeSynchronizable: true)
            }
            pending.removeValue(forKey: idString)
        }

        saveDeletionMap(pending, forKey: Self.pendingDeletionsKey)
        return pushed
    }

    private func setPendingDeletion(_ date: Date, for cameraID: UUID) {
        var map = storedDeletionMap(forKey: Self.pendingDeletionsKey)
        map[cameraID.uuidString] = date.timeIntervalSince1970
        saveDeletionMap(map, forKey: Self.pendingDeletionsKey)
    }

    private func removePendingDeletion(for cameraID: UUID) {
        var map = storedDeletionMap(forKey: Self.pendingDeletionsKey)
        guard map.removeValue(forKey: cameraID.uuidString) != nil else { return }
        saveDeletionMap(map, forKey: Self.pendingDeletionsKey)
    }

    private func suppressedDeletion(for cameraID: UUID) -> Date? {
        storedDeletionMap(forKey: Self.suppressedDeletionsKey)[cameraID.uuidString]
            .map(Date.init(timeIntervalSince1970:))
    }

    private func setSuppressedDeletion(_ date: Date, for cameraID: UUID) {
        var map = storedDeletionMap(forKey: Self.suppressedDeletionsKey)
        map[cameraID.uuidString] = date.timeIntervalSince1970
        saveDeletionMap(map, forKey: Self.suppressedDeletionsKey)
    }

    private func removeSuppressedDeletion(for cameraID: UUID) {
        var map = storedDeletionMap(forKey: Self.suppressedDeletionsKey)
        guard map.removeValue(forKey: cameraID.uuidString) != nil else { return }
        saveDeletionMap(map, forKey: Self.suppressedDeletionsKey)
    }

    private func storedDeletionMap(forKey key: String) -> [String: Double] {
        defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    private func saveDeletionMap(_ map: [String: Double], forKey key: String) {
        if map.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(map, forKey: key)
        }
    }

    private func write<T: Encodable>(_ value: T, forKey key: String, to store: any KeyValueSyncStoring) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard let data = try? encoder.encode(value) else { return }
        store.set(data, forKey: key)
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) -> T? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return try? decoder.decode(type, from: data)
    }

    static func cameraKey(for cameraID: UUID) -> String {
        "\(cameraKeyPrefix)\(cameraID.uuidString)"
    }

    static func systemAvailability() -> ICloudSyncAvailability {
        guard processHasICloudKVSEntitlement() else { return .unavailable }
        return FileManager.default.ubiquityIdentityToken != nil ? .available : .signedOut
    }

    static func processHasICloudKVSEntitlement() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.ubiquity-kvstore-identifier" as CFString,
            nil
        )
        guard let identifier = value as? String else { return false }
        return !identifier.isEmpty && !identifier.contains("$(")
    }

    static func preview(
        context: ModelContext? = nil,
        availability: ICloudSyncAvailability = .available
    ) -> ICloudSyncController {
        ICloudSyncController(
            context: context ?? Persistence.preview(cameras: []).mainContext,
            keyValueStore: nil,
            keyValueStoreProvider: { nil },
            credentialStore: InMemoryCameraCredentialStore(),
            availabilityProvider: { availability }
        )
    }
}
