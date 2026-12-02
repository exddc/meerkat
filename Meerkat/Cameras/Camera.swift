import Foundation
import SwiftData

@Model
final class Camera {
    var cameraID: UUID
    var name: String
    var streamURLString: String
    var authenticationRequired: Bool? = nil
    var requiresAddressChange: Bool? = nil
    var sortIndex: Int
    var isVisible: Bool = true
    var updatedAt: Date? = nil
    var credentialVersion: UUID? = nil

    init(
        name: String,
        streamURLString: String,
        sortIndex: Int = 0,
        isVisible: Bool = true,
        cameraID: UUID = UUID()
    ) {
        self.cameraID = cameraID
        self.name = name
        self.streamURLString = streamURLString
        self.sortIndex = sortIndex
        self.isVisible = isVisible
    }

    var streamURL: URL {
        URL(string: streamURLString) ?? URL(string: "https://invalid.invalid")!
    }

    var playableStreamURL: URL? {
        playableStreamURL()
    }

    func playableStreamURL(
        using credentialStore: any CameraCredentialStoring = CameraCredentialStore.shared,
        preferSynchronizable: Bool = ICloudSyncSettings.isEnabled()
    ) -> URL? {
        guard requiresAddressChange != true,
              let parsed = URL(string: streamURLString),
              ["https", "rtsp"].contains(parsed.scheme?.lowercased()),
              let host = parsed.host, !host.isEmpty else {
            return nil
        }
        if CameraURLCredentials.containsCredentials(in: streamURLString) {
            return streamURL
        }
        guard authenticationRequired != false else {
            return streamURL
        }
        let stored = credentialStore.load(
            for: cameraID,
            preferSynchronizable: preferSynchronizable
        )
        if authenticationRequired == true, stored == nil {
            return nil
        }
        guard let stored else {
            return streamURL
        }
        let resolvedString = CameraURLCredentials.applying(
            stored.credentials,
            to: streamURLString,
            authenticationRequired: authenticationRequired
        )
        return URL(string: resolvedString)
    }

    func duplicate(among cameras: [Camera]) -> Camera {
        let copy = Camera(
            name: name,
            streamURLString: streamURLString,
            sortIndex: (cameras.map(\.sortIndex).max() ?? -1) + 1,
            isVisible: isVisible
        )
        copy.authenticationRequired = authenticationRequired
        copy.requiresAddressChange = true
        return copy
    }
}
