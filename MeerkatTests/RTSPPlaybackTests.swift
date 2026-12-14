import AVFoundation
import Foundation
import Network
import Synchronization
import Testing
@testable import Meerkat

struct RTSPPlaybackTests {
    @MainActor
    @Test func invalidSavedPortFailsWithoutTrapping() throws {
        let ingest = RTSPIngest(url: URL(string: "rtsp://127.0.0.1:99999/live0")!)
        let display = AVSampleBufferDisplayLayer()
        var state = PlaybackState.connecting
        try ingest.attachDisplay(display) { state = $0 }
        defer { ingest.stop() }
        ingest.start()
        #expect(state == .unsupported)
    }

    @Test func digestMatchesRFC2617VectorAndIncrementsNonceCount() throws {
        var auth = try #require(RTSPAuthentication(
            challenge: #"Digest realm="testrealm@host.com", qop="auth,auth-int", nonce="dcd98b7102dd2f0e8b11d0f600bfb0c093", opaque="5ccc069c403ebaf9f0171e9517f40e41""#,
            user: "Mufasa", password: "Circle Of Life", cnonce: "0a4f113b"
        ))
        let header = auth.authorization(method: "GET", uri: "/dir/index.html")
        #expect(header.contains(#"response="6629fae49393a05397450978507c4ef1""#))
        #expect(header.contains("nc=00000001"))
        #expect(auth.authorization(method: "SETUP", uri: "/trackID=0").contains("nc=00000002"))
    }

    @Test func rejectsUnsupportedDigestChallenges() {
        for challenge in [#"Digest realm="camera""#, #"Digest realm="camera", nonce="n", qop="auth-int""#,
                          #"Digest realm="camera", nonce="n", algorithm=SHA-256"#] {
            #expect(RTSPAuthentication(challenge: challenge, user: "admin", password: "test") == nil)
        }
    }

    @Test func parserRejectsOversizedContentLengthWithoutOverflow() {
        var parser = RTSPMessageParser()
        #expect(throws: RTSPError.self) {
            try parser.append(Data("RTSP/1.0 200 OK\r\nContent-Length: \(Int.max)\r\n\r\n".utf8))
        }
    }

    private let sps = Data([0x67, 0x42, 0xc0, 0x16, 0xd9, 0, 0xa0, 0x2f, 0xf9, 0x70, 0x11,
                            0, 0, 3, 0, 1, 0, 0, 3, 0, 0x14, 0x0f, 0x16, 0x2e, 0x48])
    private let pps = Data([0x68, 0xcb, 0x83, 0xcb, 0x20])

    @Test func parsesSplitResponsesAndInterleavedPackets() throws {
        let body = Data("v=0\r\n".utf8)
        let response = Data("RTSP/1.0 200 OK\r\nCSeq: 1\r\nContent-Length: \(body.count)\r\n\r\n".utf8) + body
        let packet = Data([0x80, 0xe0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0x65])
        let interleaved = Data([0x24, 0, 0, UInt8(packet.count)]) + packet
        let bytes = response + interleaved

        for split in 0...bytes.count {
            var parser = RTSPMessageParser()
            let events = try parser.append(Data(bytes.prefix(split)))
                + parser.append(Data(bytes.dropFirst(split)))
            #expect(events == [
                .response(RTSPResponse(statusCode: 200, headers: [
                    "cseq": "1", "content-length": String(body.count),
                ], body: body)),
                .interleaved(channel: 0, packet: packet),
            ])
        }
    }

    @Test func parsesNegotiatedInterleavedChannels() throws {
        let transport = try #require(RTSPInterleavedTransport(
            header: "RTP/AVP;unicast;client_port=5000-5001, RTP/AVP/TCP;unicast;interleaved=4-5"
        ))

        #expect(transport.rtpChannel == 4)
        #expect(transport.rtcpChannel == 5)
        #expect(RTSPInterleavedTransport(header: "RTP/AVP/TCP;unicast") == nil)
    }

    @Test func classifiesTransientAndUnsupportedFailures() {
        #expect(RTSPError.invalidMessage.playbackState == .reconnecting)
        #expect(RTSPError.invalidRTP.playbackState == .reconnecting)
        #expect(RTSPError.invalidSDP.playbackState == .unsupported)
        #expect(RTSPError.unsupportedPacketization.playbackState == .unsupported)
    }

    @Test func depacketizesSingleAndFragmentedNALUnits() throws {
        var depacketizer = RTPH264Depacketizer()
        let single = rtp(sequence: 1, timestamp: 90, marker: true, payload: Data([0x41, 1, 2]))
        #expect(try depacketizer.append(single) == RTPH264Frame(
            timestamp: 90,
            nalUnits: [Data([0x41, 1, 2])]
        ))

        let first = rtp(sequence: 2, timestamp: 180, marker: false, payload: Data([0x7c, 0x85, 3, 4]))
        let last = rtp(sequence: 3, timestamp: 180, marker: true, payload: Data([0x7c, 0x45, 5, 6]))
        #expect(try depacketizer.append(first) == nil)
        #expect(try depacketizer.append(last) == RTPH264Frame(
            timestamp: 180,
            nalUnits: [Data([0x65, 3, 4, 5, 6])]
        ))
    }

    @Test func buildsSamplesFromSDPParameterSetsAndRTPFrames() throws {
        var builder = RTPH264SampleBuilder()
        builder.setParameterSets(sps: sps, pps: pps)

        let sample = try #require(try builder.sample(for: RTPH264Frame(
            timestamp: 9_000,
            nalUnits: [Data([0x65, 0x88])]
        )))

        #expect(sample.isSyncSample)
        #expect(CMSampleBufferGetDecodeTimeStamp(sample) == CMTime(value: 100, timescale: 1000))
        #expect(CMSampleBufferGetFormatDescription(sample) != nil)

        let block = try #require(CMSampleBufferGetDataBuffer(sample))
        var bytes = Data(count: 6)
        #expect(bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 6, destination: $0.baseAddress!)
        } == noErr)
        #expect(bytes == Data([0, 0, 0, 2, 0x65, 0x88]))

        let delta = try #require(try builder.sample(for: RTPH264Frame(
            timestamp: 12_000,
            nalUnits: [Data([0x00, 0x00, 0x41, 0x99, 0xaa]).dropFirst(2)]
        )))
        #expect(!delta.isSyncSample)

        var invalidBuilder = RTPH264SampleBuilder()
        invalidBuilder.setParameterSets(sps: Data([0x65, 0x01, 0x02, 0x03]), pps: pps)
        #expect(throws: RTSPError.self) {
            try invalidBuilder.sample(for: RTPH264Frame(timestamp: 9_000, nalUnits: [Data([0x65, 0x88])]))
        }
    }

    @Test func parserCompactsReadCursorAcrossLargeInterleavedTrafficAndResponses() throws {
        var parser = RTSPMessageParser()
        let packetPayload = Data(repeating: 0xab, count: 1_200)
        let rtpPacket = rtp(sequence: 1, timestamp: 90, marker: true, payload: packetPayload)
        let interleaved = Data([0x24, 0, UInt8(rtpPacket.count >> 8), UInt8(rtpPacket.count & 0xff)]) + rtpPacket
        let keepaliveResponse = Data("RTSP/1.0 200 OK\r\nCSeq: 4\r\n\r\n".utf8)

        var stream = Data()
        for _ in 0..<70 {
            stream.append(interleaved)
        }
        stream.append(keepaliveResponse)

        var interleavedCount = 0
        var responses = [RTSPResponse]()
        var offset = 0
        while offset < stream.count {
            let end = min(offset + 4_096, stream.count)
            for event in try parser.append(Data(stream[offset..<end])) {
                switch event {
                case .interleaved(let channel, let packet):
                    #expect(channel == 0)
                    #expect(packet == rtpPacket)
                    interleavedCount += 1
                case .response(let response):
                    responses.append(response)
                }
            }
            offset = end
        }
        #expect(interleavedCount == 70)
        #expect(responses == [RTSPResponse(statusCode: 200, headers: ["cseq": "4"], body: Data())])
    }

    @MainActor
    @Test func streamsInBackgroundReplaysOnAttachAndReleasesOnStop() async throws {
        let packet = rtp(sequence: 1, timestamp: 9_000, marker: true, payload: Data([0x65, 0x88]))
        let interleaved = Data([0x24, 0, UInt8(packet.count >> 8), UInt8(packet.count & 0xff)]) + packet
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1;sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())",
            "a=control:track0",
            "",
        ].joined(separator: "\r\n")

        let server = try LoopbackRTSPTestServer(sdp: sdp, streamPayload: interleaved)
        let port = try await server.start()
        defer { server.stop() }

        let view = SampleBufferVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let displayLayer = view.prepareLayer()
        var states = [PlaybackState]()
        var ingest: RTSPIngest? = RTSPIngest(url: URL(string: "rtsp://127.0.0.1:\(port)/live0")!)
        weak let releasedIngest = ingest
        ingest?.start()
        defer { ingest?.stop(); view.removeDisplayLayer() }

        await waitUntilRTSP { (ingest?.bufferedSampleCount ?? 0) > 0 }
        #expect(ingest?.enqueuedSampleCount == 0)

        try ingest?.attachDisplay(displayLayer) { states.append($0) }
        await waitUntilRTSP { (ingest?.enqueuedSampleCount ?? 0) > 0 && states.contains(.playing) }
        #expect(states.contains(.playing))

        ingest?.detachDisplay(displayLayer)
        view.removeDisplayLayer()
        #expect((ingest?.bufferedSampleCount ?? 0) > 0)

        let reattachedLayer = view.prepareLayer()
        let previousEnqueued = ingest?.enqueuedSampleCount ?? 0
        try ingest?.attachDisplay(reattachedLayer) { states.append($0) }
        await waitUntilRTSP { (ingest?.enqueuedSampleCount ?? 0) > previousEnqueued }

        ingest?.stop()
        ingest = nil
        await waitUntilRTSP { releasedIngest == nil }
        #expect(releasedIngest == nil)
    }

    private func rtp(
        sequence: UInt16,
        timestamp: UInt32,
        marker: Bool,
        payload: Data
    ) -> Data {
        Data([
            0x80, marker ? 0xe0 : 0x60,
            UInt8(sequence >> 8), UInt8(sequence & 0xff),
            UInt8(timestamp >> 24), UInt8((timestamp >> 16) & 0xff),
            UInt8((timestamp >> 8) & 0xff), UInt8(timestamp & 0xff),
            0, 0, 0, 1,
        ]) + payload
    }
}

private enum LoopbackRTSPServerError: Error {
    case cancelled
    case missingPort
}

private final class LoopbackRTSPTestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "meerkat.test.rtsp-server")
    private let sdp: String
    private let streamPayload: Data
    private var connections = [NWConnection]()

    init(sdp: String, streamPayload: Data) throws {
        self.sdp = sdp
        self.streamPayload = streamPayload
        self.listener = try NWListener(using: .tcp, on: .any)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { [weak self] state in
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    guard !alreadyResumed else { return false }
                    switch state {
                    case .ready, .failed, .cancelled:
                        alreadyResumed = true
                        return true
                    default:
                        return false
                    }
                }
                guard shouldResume else { return }
                switch state {
                case .ready:
                    if let port = self?.listener.port?.rawValue {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: LoopbackRTSPServerError.missingPort)
                    }
                case .failed(let error):
                    continuation.resume(throwing: error)
                case .cancelled:
                    continuation.resume(throwing: LoopbackRTSPServerError.cancelled)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, complete, error in
            guard let self, let data, !data.isEmpty, error == nil else { return }
            var current = buffer + data
            let delimiter = Data("\r\n\r\n".utf8)
            while let range = current.range(of: delimiter) {
                let text = String(data: current[..<range.lowerBound], encoding: .utf8) ?? ""
                current.removeSubrange(..<range.upperBound)
                self.respond(to: text, on: connection)
            }
            if !complete {
                self.receive(on: connection, buffer: current)
            }
        }
    }

    private func respond(to request: String, on connection: NWConnection) {
        let lines = request.components(separatedBy: "\r\n")
        let method = lines.first?.split(separator: " ").first.map(String.init) ?? ""
        let cseq = lines.first(where: { $0.lowercased().hasPrefix("cseq:") })?
            .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "1"
        switch method {
        case "DESCRIBE":
            let body = Data(sdp.utf8)
            let header = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nContent-Type: application/sdp\r\nContent-Length: \(body.count)\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .idempotent)
        case "SETUP":
            let header = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nSession: test123\r\nTransport: RTP/AVP/TCP;unicast;interleaved=0-1\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .idempotent)
        case "PLAY":
            let header = "RTSP/1.0 200 OK\r\nCSeq: \(cseq)\r\nSession: test123\r\n\r\n"
            connection.send(content: Data(header.utf8) + streamPayload, completion: .idempotent)
        default:
            break
        }
    }
}

@MainActor
@Suite(.enabled(
    if: ProcessInfo.processInfo.environment["MEERKAT_RTSP_TEST_URLS"] != nil
        || FileManager.default.fileExists(atPath: "/tmp/meerkat-rtsp-test-urls"),
    "Requires running mocks configured through MEERKAT_RTSP_TEST_URLS or /tmp/meerkat-rtsp-test-urls"
))
struct RTSPMockIntegrationTests {
    @Test func playsConfiguredMockServers() async throws {
        let configuredURLs = ProcessInfo.processInfo.environment["MEERKAT_RTSP_TEST_URLS"]
            ?? (try? String(contentsOfFile: "/tmp/meerkat-rtsp-test-urls", encoding: .utf8))
        guard let value = configuredURLs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return }
        let urls = try value.split(separator: ",").map {
            try #require(URL(string: String($0)))
        }
        for url in urls {
            let ingest = RTSPIngest(url: url)
            ingest.stallTimeout = 3
            var states = [PlaybackState]()
            let layer = AVSampleBufferDisplayLayer()
            try ingest.attachDisplay(layer) { states.append($0) }
            ingest.start()
            defer { ingest.stop() }

            await waitUntilRTSP {
                states.contains(.playing) && ingest.enqueuedSampleCount > 0
            }
            #expect(states.contains(.playing))
            #expect(ingest.enqueuedSampleCount > 0)
            ingest.stop()

            try await CameraEndpointCheck(url: url).check()

            var invalidCredentials = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            invalidCredentials.password = "incorrect-fixture-password"
            let rejected = RTSPIngest(url: try #require(invalidCredentials.url))
            var rejectedStates = [PlaybackState]()
            let rejectedLayer = AVSampleBufferDisplayLayer()
            try rejected.attachDisplay(rejectedLayer) { rejectedStates.append($0) }
            rejected.start()
            defer { rejected.stop() }
            await waitUntilRTSP { rejectedStates.contains(.unauthorized) }
            #expect(rejectedStates.contains(.unauthorized))
            rejected.stop()
        }
    }

    @Test func discoversConfiguredMockServersFromBareHost() async throws {
        let configuredURLs = ProcessInfo.processInfo.environment["MEERKAT_RTSP_TEST_URLS"]
            ?? (try? String(contentsOfFile: "/tmp/meerkat-rtsp-test-urls", encoding: .utf8))
        guard let value = configuredURLs?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return }
        let urls = try value.split(separator: ",").map {
            try #require(URL(string: String($0)))
        }
        let credentials = try #require(URLComponents(url: urls[0], resolvingAgainstBaseURL: false))
        let host = try #require(credentials.host)
        let expectedEndpoints = Set(urls.map { "\($0.port ?? 554)|\($0.path)" })
        let container = Persistence.preview(cameras: [])
        var cameras = [Camera]()

        for _ in urls {
            let camera = Camera(name: "Mock", streamURLString: "https://old.test/live")
            camera.authenticationRequired = false
            container.mainContext.insert(camera)
            try container.mainContext.save()
            let editor = CameraConfigurationEditor(
                camera: camera, debounceDuration: .zero, streamDiscovery: { _ in [] }
            )
            var input = CameraInput(host)
            input.username = credentials.user ?? ""
            input.password = credentials.password ?? ""
            input.requiresAuthentication = credentials.user != nil || credentials.password != nil

            editor.input = input
            await waitUntilRTSP(timeout: .seconds(10)) {
                guard let discovered = camera.playableStreamURL else { return false }
                let endpoint = "\(discovered.port ?? 554)|\(discovered.path)"
                return discovered.scheme == "rtsp" && expectedEndpoints.contains(endpoint)
            }
            cameras.append(camera)
        }

        let discoveredEndpoints = Set(cameras.compactMap { camera -> String? in
            guard let url = camera.playableStreamURL else { return nil }
            return "\(url.port ?? 554)|\(url.path)"
        })
        #expect(discoveredEndpoints == expectedEndpoints)
    }
}

@MainActor
private func waitUntilRTSP(
    timeout: Duration = .seconds(4),
    _ condition: @MainActor () -> Bool
) async {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(condition(), "RTSP condition not met before \(timeout)")
}
