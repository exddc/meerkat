import Foundation
import Security
import os

struct CameraCredentials: Equatable, Sendable {
    var username: String
    var password: String
}

struct StoredCameraCredentials: Codable, Equatable, Sendable {
    var username: String
    var password: String
    var version: UUID

    init(username: String, password: String, version: UUID = UUID()) {
        self.username = username
        self.password = password
        self.version = version
    }

    init(_ credentials: CameraCredentials, version: UUID = UUID()) {
        username = credentials.username
        password = credentials.password
        self.version = version
    }

    var credentials: CameraCredentials {
        CameraCredentials(username: username, password: password)
    }
}

enum CredentialStoreWriteResult: Equatable, Sendable {
    case saved
    case unavailable
    case failed(OSStatus)
}

enum CameraURLCredentials {
    static func strip(from urlString: String) -> (sanitizedURLString: String, credentials: CameraCredentials?) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }
        guard var components = URLComponents(string: trimmed) else {
            return (containsUnsafeCredentialPattern(trimmed) ? "" : trimmed, nil)
        }

        let items = components.queryItems ?? []
        let queryUser = items.first { $0.name == "user" }
        let queryPassword = items.first { $0.name == "password" }
        let hasCredentials = queryUser != nil
            || queryPassword != nil
            || components.user != nil
            || components.password != nil

        guard hasCredentials else { return (trimmed, nil) }

        let credentials = CameraCredentials(
            username: queryUser?.value ?? components.user ?? "",
            password: queryPassword?.value ?? components.password ?? ""
        )
        components.user = nil
        components.password = nil
        let remaining = items.filter { $0.name != "user" && $0.name != "password" }
        components.queryItems = remaining.isEmpty ? nil : remaining
        return (components.string ?? "", credentials)
    }

    static func applying(
        _ credentials: CameraCredentials?,
        to urlString: String,
        authenticationRequired: Bool?
    ) -> String {
        let (sanitized, embedded) = strip(from: urlString)
        guard !sanitized.isEmpty else { return "" }
        guard authenticationRequired != false else { return sanitized }

        let effectiveCredentials = credentials ?? embedded
        guard let effectiveCredentials,
              var components = URLComponents(string: sanitized),
              let scheme = components.scheme?.lowercased() else {
            return sanitized
        }

        if scheme == "rtsp" {
            components.user = effectiveCredentials.username
            components.password = effectiveCredentials.password
        } else {
            var items = (components.queryItems ?? []).filter { $0.name != "user" && $0.name != "password" }
            items.append(URLQueryItem(name: "user", value: effectiveCredentials.username))
            items.append(URLQueryItem(name: "password", value: effectiveCredentials.password))
            components.queryItems = items
            components.percentEncodedQuery = components.percentEncodedQuery?
                .replacingOccurrences(of: "+", with: "%2B")
            components.user = nil
            components.password = nil
        }
        return components.url?.absoluteString ?? components.string ?? sanitized
    }

    static func containsCredentials(in urlString: String) -> Bool {
        guard let components = URLComponents(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return containsUnsafeCredentialPattern(urlString)
        }
        let items = components.queryItems ?? []
        return components.user != nil
            || components.password != nil
            || items.contains { $0.name == "user" || $0.name == "password" }
    }

    static func endpointIdentity(for urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              ["https", "rtsp"].contains(url.scheme?.lowercased()),
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return endpointIdentity(for: url)
    }

    static func endpointIdentity(for url: URL) -> String {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        let scheme = components.scheme?.lowercased() ?? ""
        let host = components.host?.lowercased() ?? ""
        let port = components.port ?? (scheme == "rtsp" ? 554 : 443)
        let query = (components.queryItems ?? [])
            .filter { $0.name != "user" && $0.name != "password" }
            .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
            .map { "\($0.name)=\($0.value ?? "")" }
            .joined(separator: "&")
        return "\(scheme)|\(host)|\(port)|\(components.path)|\(query)"
    }

    private static func containsUnsafeCredentialPattern(_ value: String) -> Bool {
        let lowered = value.lowercased()
        return lowered.contains("@") || lowered.contains("password=") || lowered.contains("user=")
    }
}

protocol CameraCredentialStoring: Sendable {
    func load(for cameraID: UUID, preferSynchronizable: Bool) -> StoredCameraCredentials?
    func loadExact(for cameraID: UUID, synchronizable: Bool) -> StoredCameraCredentials?
    @discardableResult
    func save(_ credentials: StoredCameraCredentials, for cameraID: UUID, synchronizable: Bool) -> CredentialStoreWriteResult
    func delete(for cameraID: UUID, includeSynchronizable: Bool)
}

enum CameraCredentialStore {
    static let shared: any CameraCredentialStoring = {
        if NSClassFromString("XCTestCase") != nil {
            return InMemoryCameraCredentialStore()
        }
        return KeychainCameraCredentialStore()
    }()
}

final class KeychainCameraCredentialStore: CameraCredentialStoring, @unchecked Sendable {
    static let defaultService = "com.exddc.meerkat.camera-credentials"

    private let service: String
    private let accessGroup: String?

    init(service: String = defaultService, accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    func load(for cameraID: UUID, preferSynchronizable: Bool) -> StoredCameraCredentials? {
        if let primary = loadExact(for: cameraID, synchronizable: preferSynchronizable) {
            return primary
        }
        return loadExact(for: cameraID, synchronizable: !preferSynchronizable)
    }

    func loadExact(for cameraID: UUID, synchronizable: Bool) -> StoredCameraCredentials? {
        var query = baseQuery(for: cameraID, synchronizable: synchronizable)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(StoredCameraCredentials.self, from: data)
    }

    @discardableResult
    func save(
        _ credentials: StoredCameraCredentials,
        for cameraID: UUID,
        synchronizable: Bool
    ) -> CredentialStoreWriteResult {
        guard let data = try? JSONEncoder().encode(credentials) else {
            return .failed(errSecParam)
        }

        let query = baseQuery(for: cameraID, synchronizable: synchronizable)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return .saved
        }
        if updateStatus == errSecMissingEntitlement {
            return .unavailable
        }
        if updateStatus != errSecItemNotFound {
            return .failed(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addQuery[kSecAttrLabel as String] = "Meerkat Camera"

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        switch addStatus {
        case errSecSuccess:
            return .saved
        case errSecMissingEntitlement:
            return .unavailable
        default:
            return .failed(addStatus)
        }
    }

    func delete(for cameraID: UUID, includeSynchronizable: Bool) {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: cameraID.uuidString,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecAttrSynchronizable as String: includeSynchronizable
                ? kSecAttrSynchronizableAny
                : kCFBooleanFalse!,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        SecItemDelete(query as CFDictionary)
    }

    private func baseQuery(for cameraID: UUID, synchronizable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: cameraID.uuidString,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue!,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }
}

final class InMemoryCameraCredentialStore: CameraCredentialStoring, @unchecked Sendable {
    private struct Storage {
        var local: [UUID: StoredCameraCredentials] = [:]
        var synchronizable: [UUID: StoredCameraCredentials] = [:]
        var simulatedWriteResult: CredentialStoreWriteResult?
    }

    private let storage: OSAllocatedUnfairLock<Storage>

    init(
        synchronizableBacking: InMemoryCameraCredentialStore? = nil,
        simulatedWriteResult: CredentialStoreWriteResult? = nil
    ) {
        self.sharedCloud = synchronizableBacking
        self.storage = OSAllocatedUnfairLock(initialState: Storage(simulatedWriteResult: simulatedWriteResult))
    }

    private let sharedCloud: InMemoryCameraCredentialStore?

    func load(for cameraID: UUID, preferSynchronizable: Bool) -> StoredCameraCredentials? {
        if let primary = loadExact(for: cameraID, synchronizable: preferSynchronizable) {
            return primary
        }
        return loadExact(for: cameraID, synchronizable: !preferSynchronizable)
    }

    func loadExact(for cameraID: UUID, synchronizable: Bool) -> StoredCameraCredentials? {
        if synchronizable, let sharedCloud {
            return sharedCloud.loadExact(for: cameraID, synchronizable: true)
        }
        return storage.withLock { state in
            synchronizable ? state.synchronizable[cameraID] : state.local[cameraID]
        }
    }

    @discardableResult
    func save(
        _ credentials: StoredCameraCredentials,
        for cameraID: UUID,
        synchronizable: Bool
    ) -> CredentialStoreWriteResult {
        if let override = storage.withLock({ $0.simulatedWriteResult }) {
            return override
        }
        if synchronizable, let sharedCloud {
            return sharedCloud.save(credentials, for: cameraID, synchronizable: true)
        }
        storage.withLock { state in
            if synchronizable {
                state.synchronizable[cameraID] = credentials
            } else {
                state.local[cameraID] = credentials
            }
        }
        return .saved
    }

    func delete(for cameraID: UUID, includeSynchronizable: Bool) {
        storage.withLock { state in
            state.local.removeValue(forKey: cameraID)
            if includeSynchronizable {
                state.synchronizable.removeValue(forKey: cameraID)
            }
        }
        if includeSynchronizable, let sharedCloud {
            sharedCloud.delete(for: cameraID, includeSynchronizable: true)
        }
    }
}
