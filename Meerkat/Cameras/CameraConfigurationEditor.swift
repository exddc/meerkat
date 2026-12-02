import Combine
import Foundation
import SwiftData

@MainActor
final class CameraConfigurationEditor: ObservableObject {
    typealias EndpointCheck = @Sendable (URL) async throws -> Void
    typealias StreamDiscovery = @Sendable (CameraInput) async throws -> [String]

    @Published var input: CameraInput {
        didSet {
            guard !isReloading, input != oldValue else { return }
            scheduleUpdate()
        }
    }
    @Published private(set) var endpointError: String?

    private let camera: Camera
    private let requiresAttachedCamera: Bool
    private let debounceDuration: Duration
    private let endpointCheck: EndpointCheck
    private let streamDiscovery: StreamDiscovery
    private let credentialStore: any CameraCredentialStoring
    private let synchronizesCredentials: @MainActor () -> Bool
    private var updateRevision = 0
    private var updateTask: Task<Void, Never>?
    private var resolvedURL: URL?
    private var isReloading = false

    init(
        camera: Camera,
        debounceDuration: Duration = .milliseconds(700),
        credentialStore: any CameraCredentialStoring = CameraCredentialStore.shared,
        synchronizesCredentials: @escaping @MainActor () -> Bool = { ICloudSyncSettings.isEnabled() },
        endpointCheck: @escaping EndpointCheck = { url in
            try await CameraEndpointCheck(url: url).check()
        },
        streamDiscovery: @escaping StreamDiscovery = { input in
            try await ONVIFDiscovery(
                deviceServiceURLs: input.onvifDeviceServiceURLs,
                credentials: input.requiresAuthentication ? (input.username, input.password) : nil
            ).streamURIs()
        }
    ) {
        self.camera = camera
        requiresAttachedCamera = camera.modelContext != nil
        self.debounceDuration = debounceDuration
        self.credentialStore = credentialStore
        self.synchronizesCredentials = synchronizesCredentials
        self.endpointCheck = endpointCheck
        self.streamDiscovery = streamDiscovery
        let stored = credentialStore.load(
            for: camera.cameraID,
            preferSynchronizable: synchronizesCredentials()
        )?.credentials
        input = CameraInput(
            playbackURLString: camera.streamURLString,
            authenticationRequired: camera.authenticationRequired,
            credentials: stored
        )
    }

    deinit {
        updateTask?.cancel()
    }

    func reloadFromCamera() {
        guard updateTask == nil else { return }
        let stored = credentialStore.load(
            for: camera.cameraID,
            preferSynchronizable: synchronizesCredentials()
        )?.credentials
        let refreshed = CameraInput(
            playbackURLString: camera.streamURLString,
            authenticationRequired: camera.authenticationRequired,
            credentials: stored
        )
        guard refreshed != input else { return }
        isReloading = true
        input = refreshed
        isReloading = false
        endpointError = nil
    }

    private enum PersistResult {
        case updated
        case unchanged
        case rejected
    }

    @discardableResult
    func flush() -> Bool {
        updateTask?.cancel()
        updateTask = nil
        updateRevision &+= 1
        guard let url = resolvedURL ?? (input.usesEndpointDiscovery ? nil : input.completeStreamURL) else {
            return false
        }
        return persist(input, url: url) == .updated
    }

    private func scheduleUpdate() {
        updateTask?.cancel()
        updateTask = nil
        updateRevision &+= 1
        resolvedURL = nil
        let revision = updateRevision
        let input = input
        let debounceDuration = debounceDuration
        let endpointCheck = endpointCheck
        let streamDiscovery = streamDiscovery
        let usedEndpoints = usedEndpointIdentities()
        endpointError = nil

        guard !input.address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        updateTask = Task { [weak self] in
            defer {
                if self?.updateRevision == revision {
                    self?.updateTask = nil
                }
            }
            do {
                try await Task.sleep(for: debounceDuration)
                try Task.checkCancellation()
                guard let url = input.streamURL else {
                    self?.setEndpointError("Enter a valid camera address.", for: revision)
                    return
                }
                let groups = input.completeStreamURLGroups
                guard !groups.isEmpty else {
                    self?.setEndpointError("Enter the camera username and password.", for: revision)
                    return
                }
                let candidateGroups = groups.map { group in
                    group.filter { !usedEndpoints.contains(Self.endpointIdentity(for: $0)) }
                }
                guard candidateGroups.contains(where: { !$0.isEmpty }) else {
                    self?.setEndpointError("This camera is already added.", for: revision)
                    return
                }
                guard self?.updateRevision == revision else { return }
                if !input.usesEndpointDiscovery {
                    guard self?.persist(input, url: url) != .rejected else { return }
                }

                let resolvedURL = try await Self.resolve(
                    input,
                    candidateGroups: candidateGroups,
                    excluding: usedEndpoints,
                    discovery: streamDiscovery,
                    endpointCheck: endpointCheck
                )
                try Task.checkCancellation()
                guard self?.updateRevision == revision else { return }
                guard self?.persist(input, url: resolvedURL) != .rejected else { return }
                self?.resolvedURL = resolvedURL
                self?.endpointError = nil
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.setEndpointError(Self.errorMessage(for: error), for: revision)
            }
        }
    }

    @discardableResult
    private func persist(_ input: CameraInput, url: URL) -> PersistResult {
        guard !camera.isDeleted,
              !requiresAttachedCamera || camera.modelContext != nil else { return .rejected }
        if camera.requiresAddressChange == true,
           usedEndpointIdentities().contains(Self.endpointIdentity(for: url)) {
            return .rejected
        }
        let synchronizable = synchronizesCredentials()
        let (sanitizedURLString, credentials) = CameraURLCredentials.strip(from: url.absoluteString)
        let persistedURLString: String

        var didMutate = false
        if input.requiresAuthentication, let credentials {
            let existing = credentialStore.loadExact(
                for: camera.cameraID,
                synchronizable: synchronizable
            )
            if let existing, existing.credentials == credentials {
                persistedURLString = sanitizedURLString
                if camera.credentialVersion != existing.version {
                    camera.credentialVersion = existing.version
                    didMutate = true
                }
            } else {
                let version = UUID()
                let result = credentialStore.save(
                    StoredCameraCredentials(credentials, version: version),
                    for: camera.cameraID,
                    synchronizable: synchronizable
                )
                if result == .saved {
                    persistedURLString = sanitizedURLString
                    camera.credentialVersion = version
                    didMutate = true
                } else {
                    persistedURLString = url.absoluteString
                }
            }
        } else {
            credentialStore.delete(
                for: camera.cameraID,
                includeSynchronizable: synchronizable
            )
            persistedURLString = sanitizedURLString
            if camera.credentialVersion != nil {
                camera.credentialVersion = nil
                didMutate = true
            }
        }

        if camera.authenticationRequired != input.requiresAuthentication {
            camera.authenticationRequired = input.requiresAuthentication
            didMutate = true
        }
        if camera.streamURLString != persistedURLString {
            camera.streamURLString = persistedURLString
            didMutate = true
        }
        if camera.requiresAddressChange == true {
            camera.requiresAddressChange = nil
            didMutate = true
        }
        return didMutate ? .updated : .unchanged
    }

    private func setEndpointError(_ error: String, for revision: Int) {
        guard updateRevision == revision else { return }
        endpointError = error
    }

    private func usedEndpointIdentities() -> Set<String> {
        guard let context = camera.modelContext,
              let cameras = try? context.fetch(FetchDescriptor<Camera>()) else { return [] }
        return Set(cameras.compactMap { candidate in
            guard candidate.cameraID != camera.cameraID,
                  candidate.requiresAddressChange != true,
                  let url = URL(string: candidate.streamURLString),
                  ["https", "rtsp"].contains(url.scheme?.lowercased()),
                  let host = url.host, !host.isEmpty else { return nil }
            return Self.endpointIdentity(for: url)
        })
    }

    nonisolated private static func endpointIdentity(for url: URL) -> String {
        CameraURLCredentials.endpointIdentity(for: url)
    }

    nonisolated private static func resolve(
        _ input: CameraInput,
        candidateGroups: [[URL]],
        excluding usedEndpoints: Set<String>,
        discovery: @escaping StreamDiscovery,
        endpointCheck: @escaping EndpointCheck
    ) async throws -> URL {
        async let discovered = discoveredStreamURLs(input, excluding: usedEndpoints, using: discovery)
        let primaryCount = input.usesEndpointDiscovery ? 1 : candidateGroups.count
        var credentialsFailed = false
        if let url = try await firstAvailable(
            in: candidateGroups.prefix(primaryCount), credentialsFailed: &credentialsFailed, using: endpointCheck
        ) {
            return url
        }
        let (advertised, discoveryCredentialsFailed) = try await discovered
        credentialsFailed = credentialsFailed || discoveryCredentialsFailed
        if let url = try await firstAvailable(
            in: advertised.map { [$0] } + candidateGroups.dropFirst(primaryCount),
            credentialsFailed: &credentialsFailed,
            using: endpointCheck
        ) {
            return url
        }
        throw credentialsFailed
            ? CameraEndpointCheck.Failure.credentials
            : CameraEndpointCheck.Failure.unavailable
    }

    nonisolated private static func discoveredStreamURLs(
        _ input: CameraInput,
        excluding usedEndpoints: Set<String>,
        using discovery: @escaping StreamDiscovery
    ) async throws -> (urls: [URL], credentialsFailed: Bool) {
        guard input.usesEndpointDiscovery else { return ([], false) }
        do {
            let urls = input.advertisedStreamURLs(try await discovery(input))
                .filter { !usedEndpoints.contains(endpointIdentity(for: $0)) }
            return (urls, false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ([], error as? CameraEndpointCheck.Failure == .credentials)
        }
    }

    nonisolated private static func firstAvailable(
        in candidateGroups: some Sequence<[URL]>,
        credentialsFailed: inout Bool,
        using endpointCheck: @escaping EndpointCheck
    ) async throws -> URL? {
        for candidates in candidateGroups {
            try Task.checkCancellation()
            do {
                return try await firstAvailable(candidates, using: endpointCheck)
            } catch is CancellationError {
                throw CancellationError()
            } catch CameraEndpointCheck.Failure.credentials {
                credentialsFailed = true
            } catch {
                continue
            }
        }
        return nil
    }

    nonisolated private static func firstAvailable(
        _ candidates: [URL],
        using endpointCheck: @escaping EndpointCheck
    ) async throws -> URL {
        try await withThrowingTaskGroup(of: URL.self) { group in
            for candidate in candidates {
                group.addTask {
                    try Task.checkCancellation()
                    try await endpointCheck(candidate)
                    try Task.checkCancellation()
                    return candidate
                }
            }
            var credentialsFailed = false
            while !group.isEmpty {
                do {
                    guard let url = try await group.next() else { break }
                    group.cancelAll()
                    return url
                } catch is CancellationError {
                    if Task.isCancelled {
                        group.cancelAll()
                        throw CancellationError()
                    }
                } catch let error as CameraEndpointCheck.Failure where error == .credentials {
                    credentialsFailed = true
                } catch {
                    continue
                }
            }
            throw credentialsFailed
                ? CameraEndpointCheck.Failure.credentials
                : CameraEndpointCheck.Failure.unavailable
        }
    }

    private static func errorMessage(for error: Error) -> String {
        (error as? CameraEndpointCheck.Failure)?.errorDescription
            ?? "Could not reach the camera. Check the address and connection."
    }
}
