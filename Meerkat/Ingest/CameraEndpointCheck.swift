import AVFoundation
import Foundation

final class CameraEndpointCheck: NSObject, URLSessionTaskDelegate, Sendable {
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func check(configuration: URLSessionConfiguration = .ephemeral) async throws {
        try Task.checkCancellation()
        if url.scheme?.lowercased() == "rtsp" {
            let endpoint = await MainActor.run { RTSPEndpointCheck(url: url) }
            try await endpoint.check()
            return
        }
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("video/x-flv", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.unavailable }
        if response.statusCode == 401 || response.statusCode == 403 { throw Failure.credentials }
        guard (200..<300).contains(response.statusCode) else { throw Failure.unavailable }
        var parser = FLVParser()
        var builder = AVCSampleBuilder()
        for try await byte in bytes {
            try Task.checkCancellation()
            do {
                for tag in try parser.append(Data([byte])) {
                    if try builder.sample(for: tag) != nil { return }
                }
            } catch {
                throw Failure.unavailable
            }
        }
        try Task.checkCancellation()
        throw Failure.unavailable
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           CameraCertificateTrust.allows(url: url, host: challenge.protectionSpace.host),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }

    enum Failure: LocalizedError {
        case credentials
        case unavailable

        var errorDescription: String? {
            switch self {
            case .credentials: "Check the camera username and password."
            case .unavailable: "No compatible video stream found. Check the camera address."
            }
        }
    }
}

@MainActor
private final class RTSPEndpointCheck {
    private let ingest: RTSPIngest
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var state = PlaybackState.connecting

    init(url: URL) {
        ingest = RTSPIngest(url: url)
        ingest.retryDelay = .seconds(30)
        ingest.failureRetryDelay = .seconds(30)
        ingest.stallTimeout = 8
    }

    func check() async throws {
        try ingest.attachDisplay(displayLayer) { [weak self] state in
            self?.state = state
        }
        ingest.start()
        defer {
            ingest.stop()
            ingest.detachDisplay(displayLayer)
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(8)
        while clock.now < deadline, state == .connecting {
            try await Task.sleep(for: .milliseconds(20))
        }
        switch state {
        case .playing:
            return
        case .unauthorized:
            throw CameraEndpointCheck.Failure.credentials
        default:
            throw CameraEndpointCheck.Failure.unavailable
        }
    }
}
