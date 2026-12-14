import AVFoundation
import Foundation
import os

@MainActor
final class HTTPFLVIngest: CameraIngest {
    static let retryDelay = Duration.seconds(2)
    static let failureRetryDelay = Duration.seconds(30)
    static let stallTimeout: TimeInterval = 10
    static let maximumPendingBytes = SampleBufferDisplaySink.maximumPendingBytes
    static let maximumGOPBytes = SampleBufferDisplaySink.maximumGOPBytes

    var stallTimeout: TimeInterval = HTTPFLVIngest.stallTimeout
    var maximumPendingBytes: Int {
        get { output.maximumPendingBytes }
        set { output.maximumPendingBytes = newValue }
    }
    var retryDelay = HTTPFLVIngest.retryDelay
    var failureRetryDelay = HTTPFLVIngest.failureRetryDelay
    var enqueuedSampleCount: Int { output.enqueuedSampleCount }
    var bufferedSampleCount: Int { output.bufferedSampleCount }
    var bufferedByteCount: Int { output.bufferedByteCount }

    private let url: URL
    private let configuration: URLSessionConfiguration
    private let activeStop = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private var worker: HTTPFLVIngestWorker?
    private lazy var output = SampleBufferDisplaySink(
        onPlaying: { [weak self] in
            self?.report(.playing)
        },
        onFailure: { [weak self] failure in
            self?.fail(failure)
        }
    )
    private var retry: Task<Void, Never>?
    private var active = false
    private var state = PlaybackState.connecting

    init(url: URL, configuration: URLSessionConfiguration = .ephemeral) {
        let configuration = configuration.copy() as! URLSessionConfiguration
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = Self.stallTimeout
        configuration.timeoutIntervalForResource = .infinity
        self.configuration = configuration
        self.url = url
    }

    deinit {
        activeStop.withLock { stop in
            let action = stop
            stop = nil
            return action
        }?()
    }

    func start() {
        guard !active else { return }
        active = true
        state = .connecting
        connect()
    }

    func stop() {
        active = false
        retry?.cancel()
        retry = nil
        disconnect()
        detachDisplay()
    }

    func attachDisplay(
        _ displayLayer: AVSampleBufferDisplayLayer,
        onStateChange: @escaping (PlaybackState) -> Void
    ) throws {
        try output.attach(displayLayer, state: state, onStateChange: onStateChange)
    }

    func detachDisplay(_ displayLayer: AVSampleBufferDisplayLayer? = nil) {
        output.detach(displayLayer)
    }

    private func connect() {
        guard active else { return }
        let session = output.beginSession()
        let sink = output
        let workerConfiguration = configuration.copy() as! URLSessionConfiguration
        workerConfiguration.timeoutIntervalForRequest = stallTimeout
        let worker = HTTPFLVIngestWorker(
            url: url,
            configuration: workerConfiguration,
            stallTimeout: stallTimeout
        )
        self.worker = worker
        activeStop.withLock { $0 = { worker.stop() } }
        worker.start(
            onSamples: { [weak sink] batch in
                sink?.enqueueFromBackground(batch, session: session)
            },
            onFailure: { [weak self, weak worker] failure in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, let worker, self.worker === worker else { return }
                        self.fail(failure)
                    }
                }
            }
        )
    }

    private func disconnect() {
        activeStop.withLock { $0 = nil }
        worker?.stop()
        worker = nil
        output.reset()
    }

    private func fail(_ failure: PlaybackState) {
        guard active, retry == nil else { return }
        disconnect()
        report(failure)
        let delay = failure == .reconnecting ? retryDelay : failureRetryDelay
        retry = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.retry = nil
            self.connect()
        }
    }

    private func report(_ newState: PlaybackState) {
        guard state != newState else { return }
        state = newState
        output.report(newState)
    }
}

private final class HTTPFLVIngestWorker: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let untrustedCertificateCodes: [URLError.Code] = [
        .serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
    ]

    private let url: URL
    private let configuration: URLSessionConfiguration
    private let stallTimeout: TimeInterval
    private let queue = DispatchQueue(label: "com.exddc.meerkat.http-flv-ingest", qos: .userInitiated)
    private let delegateQueue: OperationQueue

    private var session: URLSession?
    private var stream: URLSessionDataTask?
    private var parser = FLVParser()
    private var builder = AVCSampleBuilder()
    private var watchdog: DispatchSourceTimer?
    private var lastFrame = ContinuousClock.now
    private var stopped = false
    private var onSamples: (@Sendable (SendableSampleBatch) -> Void)?
    private var onFailure: (@Sendable (PlaybackState) -> Void)?

    init(url: URL, configuration: URLSessionConfiguration, stallTimeout: TimeInterval) {
        self.url = url
        self.configuration = configuration
        self.stallTimeout = stallTimeout
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.underlyingQueue = queue
        self.delegateQueue = delegateQueue
    }

    func start(
        onSamples: @escaping @Sendable (SendableSampleBatch) -> Void,
        onFailure: @escaping @Sendable (PlaybackState) -> Void
    ) {
        queue.async { [self] in
            guard !stopped else { return }
            self.onSamples = onSamples
            self.onFailure = onFailure
            self.lastFrame = .now

            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
            self.session = session
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("video/x-flv", forHTTPHeaderField: "Accept")
            let stream = session.dataTask(with: request)
            self.stream = stream
            stream.resume()
            startWatchdog()
        }
    }

    func stop() {
        queue.async { [self] in
            teardown()
        }
    }

    private func teardown() {
        stopped = true
        watchdog?.cancel()
        watchdog = nil
        stream?.cancel()
        stream = nil
        session?.invalidateAndCancel()
        session = nil
        onSamples = nil
        onFailure = nil
    }

    private func fail(_ failure: PlaybackState) {
        guard !stopped else { return }
        let callback = onFailure
        teardown()
        callback?(failure)
    }

    private func fail(with error: Error?) {
        if let code = (error as? URLError)?.code, Self.untrustedCertificateCodes.contains(code) {
            fail(.untrusted)
        } else {
            fail(.reconnecting)
        }
    }

    private func startWatchdog() {
        watchdog = makeStallWatchdog(queue: queue, stallTimeout: stallTimeout) { [weak self] in
            guard let self, !self.stopped else { return }
            if self.lastFrame.duration(to: .now) > .seconds(self.stallTimeout) {
                self.fail(.reconnecting)
            }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !stopped, dataTask === stream else { return }
        do {
            var batch = [CMSampleBuffer]()
            for tag in try parser.append(data) {
                guard let sample = try builder.sample(for: tag) else { continue }
                lastFrame = .now
                batch.append(sample)
            }
            if !batch.isEmpty {
                onSamples?(SendableSampleBatch(samples: batch))
            }
        } catch FLVError.unsupportedCodec, FLVError.invalidHeader {
            fail(.unsupported)
        } catch {
            fail(.reconnecting)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard !stopped, dataTask === stream, let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        switch response.statusCode {
        case 200:
            completionHandler(.allow)
        case 401, 403:
            completionHandler(.cancel)
            fail(.unauthorized)
        case 429, 500...:
            completionHandler(.cancel)
            fail(.reconnecting)
        default:
            completionHandler(.cancel)
            fail(.unsupported)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard !stopped, task === stream else { return }
        fail(with: error)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (
            URLSession.AuthChallengeDisposition,
            URLCredential?
        ) -> Void
    ) {
        guard !stopped, session === self.session,
              challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              CameraCertificateTrust.allows(url: url, host: challenge.protectionSpace.host),
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
