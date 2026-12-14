import AVFoundation
import CryptoKit
import Foundation
import Network
import os

@MainActor
final class RTSPIngest: CameraIngest {
    static let retryDelay = Duration.seconds(2)
    static let failureRetryDelay = Duration.seconds(30)
    static let stallTimeout: TimeInterval = 10

    var retryDelay = RTSPIngest.retryDelay
    var failureRetryDelay = RTSPIngest.failureRetryDelay
    var stallTimeout = RTSPIngest.stallTimeout
    var enqueuedSampleCount: Int { output.enqueuedSampleCount }
    var bufferedSampleCount: Int { output.bufferedSampleCount }

    private let url: URL
    private lazy var output = SampleBufferDisplaySink(
        onPlaying: { [weak self] in
            self?.report(.playing)
        },
        onFailure: { [weak self] failure in
            self?.fail(failure)
        }
    )
    private let activeStop = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private var worker: RTSPIngestWorker?
    private var retry: Task<Void, Never>?
    private var active = false
    private var state = PlaybackState.connecting

    init(url: URL) {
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
        output.detach()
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
        guard active, let host = url.host,
              let portNumber = UInt16(exactly: url.port ?? 554),
              let port = NWEndpoint.Port(rawValue: portNumber) else {
            fail(.unsupported)
            return
        }
        let session = output.beginSession()
        let sink = output
        let worker = RTSPIngestWorker(
            url: url,
            host: NWEndpoint.Host(host),
            port: port,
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

private final class RTSPIngestWorker: @unchecked Sendable {
    private enum Phase {
        case disconnected
        case describing
        case settingUp(URL)
        case playing
        case streaming
    }

    private let url: URL
    private let requestURL: URL
    private let host: NWEndpoint.Host
    private let port: NWEndpoint.Port
    private let stallTimeout: TimeInterval
    private let queue = DispatchQueue(label: "com.exddc.meerkat.rtsp-ingest", qos: .userInitiated)

    private var connection: NWConnection?
    private var parser = RTSPMessageParser()
    private var depacketizer = RTPH264Depacketizer()
    private var sampleBuilder = RTPH264SampleBuilder()
    private var phase = Phase.disconnected
    private var sequence = 0
    private var authentication: RTSPAuthentication?
    private var pendingRequest: (method: String, uri: URL, headers: [String: String], retried: Bool)?
    private var sessionID: String?
    private var rtpChannel: UInt8 = 0
    private var watchdog: DispatchSourceTimer?
    private var keepalive: DispatchSourceTimer?
    private var lastFrame = ContinuousClock.now
    private var stopped = false
    private var onSamples: (@Sendable (SendableSampleBatch) -> Void)?
    private var onFailure: (@Sendable (PlaybackState) -> Void)?

    init(url: URL, host: NWEndpoint.Host, port: NWEndpoint.Port, stallTimeout: TimeInterval) {
        self.url = url
        self.host = host
        self.port = port
        self.stallTimeout = stallTimeout
        if var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.user = nil
            components.password = nil
            self.requestURL = components.url ?? url
        } else {
            self.requestURL = url
        }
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

            let connection = NWConnection(host: host, port: port, using: .tcp)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self, weak connection] newState in
                guard let self, let connection, !self.stopped, self.connection === connection else { return }
                switch newState {
                case .ready:
                    self.phase = .describing
                    self.send("DESCRIBE", uri: self.requestURL, headers: ["Accept": "application/sdp"])
                case .failed:
                    self.fail(.reconnecting)
                default:
                    break
                }
            }
            receive(from: connection)
            connection.start(queue: queue)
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
        keepalive?.cancel()
        keepalive = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        phase = .disconnected
        onSamples = nil
        onFailure = nil
    }

    private func fail(_ failure: PlaybackState) {
        guard !stopped else { return }
        let callback = onFailure
        teardown()
        callback?(failure)
    }

    private func receive(from connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, !self.stopped, self.connection === connection else { return }
            if let data, !data.isEmpty {
                do {
                    try self.process(data)
                } catch let error as RTSPError {
                    self.fail(error.playbackState)
                    return
                } catch {
                    self.fail(.reconnecting)
                    return
                }
            }
            guard !self.stopped, self.connection === connection else { return }
            if complete || error != nil {
                self.fail(.reconnecting)
            } else {
                self.receive(from: connection)
            }
        }
    }

    private func process(_ data: Data) throws {
        var batch = [CMSampleBuffer]()
        for event in try parser.append(data) {
            guard !stopped else { return }
            switch event {
            case .response(let response):
                process(response)
            case .interleaved(let channel, let packet):
                guard case .streaming = phase, channel == rtpChannel,
                      let frame = try depacketizer.append(packet),
                      let sample = try sampleBuilder.sample(for: frame) else { continue }
                lastFrame = .now
                batch.append(sample)
            }
        }
        if !batch.isEmpty, !stopped {
            onSamples?(SendableSampleBatch(samples: batch))
        }
    }

    private func process(_ response: RTSPResponse) {
        guard response.headers["cseq"] == String(sequence), let request = pendingRequest else { return }
        pendingRequest = nil
        if response.statusCode == 401, !request.retried,
           let challenge = response.headers["www-authenticate"],
           let credentials = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let user = credentials.user, let password = credentials.password,
           let authentication = RTSPAuthentication(challenge: challenge, user: user, password: password) {
            self.authentication = authentication
            send(request.method, uri: request.uri, headers: request.headers, retried: true)
            return
        }
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401 || response.statusCode == 403 {
                fail(.unauthorized)
            } else if response.statusCode == 404 || response.statusCode == 405
                        || response.statusCode == 415 || response.statusCode == 461 {
                fail(.unsupported)
            } else {
                fail(.reconnecting)
            }
            return
        }

        switch phase {
        case .describing:
            guard let description = RTSPSessionDescription(response: response, requestURL: requestURL) else {
                fail(.unsupported)
                return
            }
            sampleBuilder.setParameterSets(sps: description.sps, pps: description.pps)
            phase = .settingUp(description.trackURL)
            send(
                "SETUP",
                uri: description.trackURL,
                headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1"]
            )
        case .settingUp:
            guard let session = response.headers["session"]?.split(separator: ";").first,
                  !session.isEmpty else {
                fail(.unsupported)
                return
            }
            if let header = response.headers["transport"] {
                guard let transport = RTSPInterleavedTransport(header: header) else {
                    fail(.unsupported)
                    return
                }
                rtpChannel = transport.rtpChannel
            }
            sessionID = String(session)
            phase = .playing
            send("PLAY", uri: requestURL)
        case .playing:
            phase = .streaming
            startKeepalive()
        case .streaming, .disconnected:
            break
        }
    }

    private func send(_ method: String, uri: URL, headers: [String: String] = [:], retried: Bool = false) {
        guard let connection, !stopped else { return }
        guard pendingRequest == nil else { return }
        pendingRequest = (method, uri, headers, retried)
        sequence += 1
        var fields = headers
        fields["CSeq"] = String(sequence)
        fields["User-Agent"] = "Meerkat"
        if let sessionID {
            fields["Session"] = sessionID
        }
        if let authorization = authentication?.authorization(method: method, uri: uri.absoluteString) {
            fields["Authorization"] = authorization
        }
        let headerLines = fields.map { "\($0.key): \($0.value)" }.sorted()
        let request = (["\(method) \(uri.absoluteString) RTSP/1.0"] + headerLines + ["", ""])
            .joined(separator: "\r\n")
        connection.send(content: Data(request.utf8), completion: .contentProcessed { [weak self, weak connection] error in
            guard error != nil, let self, let connection, !self.stopped, self.connection === connection else { return }
            self.fail(.reconnecting)
        })
    }

    private func startWatchdog() {
        watchdog = makeStallWatchdog(queue: queue, stallTimeout: stallTimeout) { [weak self] in
            guard let self, !self.stopped else { return }
            if self.lastFrame.duration(to: .now) > .seconds(self.stallTimeout) {
                self.fail(.reconnecting)
            }
        }
    }

    private func startKeepalive() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(20), repeating: .seconds(20), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped else { return }
            self.send("OPTIONS", uri: self.requestURL)
        }
        keepalive = timer
        timer.resume()
    }
}

struct RTSPResponse: Equatable {
    let statusCode: Int
    let headers: [String: String]
    let body: Data
}

enum RTSPEvent: Equatable {
    case response(RTSPResponse)
    case interleaved(channel: UInt8, packet: Data)
}

struct RTSPAuthentication {
    private let user: String
    private let password: String
    private let fields: [String: String]
    private let basic: Bool
    private let cnonce: String
    private var nonceCount = 0

    init?(challenge: String, user: String, password: String, cnonce: String = UUID().uuidString) {
        guard ![challenge, user, cnonce].contains(where: { $0.contains("\r") || $0.contains("\n") }) else { return nil }
        let parts = challenge.split(separator: " ", maxSplits: 1)
        guard let scheme = parts.first?.lowercased(), ["basic", "digest"].contains(scheme) else { return nil }
        basic = scheme == "basic"
        var fields = [String: String]()
        if !basic {
            guard parts.count == 2,
                  let expression = try? NSRegularExpression(pattern: #"(\w+)\s*=\s*(?:"((?:\\.|[^"\\])*)"|([^,\s]+))"#) else { return nil }
            let parameters = String(parts[1])
            for match in expression.matches(in: parameters, range: NSRange(parameters.startIndex..., in: parameters)) {
                guard let keyRange = Range(match.range(at: 1), in: parameters),
                      let valueRange = Range(match.range(at: match.range(at: 2).location == NSNotFound ? 3 : 2), in: parameters) else { continue }
                fields[String(parameters[keyRange]).lowercased()] = String(parameters[valueRange])
                    .replacingOccurrences(of: #"\""#, with: "\"")
                    .replacingOccurrences(of: #"\\"#, with: #"\"#)
            }
            guard fields["realm"] != nil, let nonce = fields["nonce"], !nonce.isEmpty,
                  ["md5", "md5-sess"].contains(fields["algorithm", default: "MD5"].lowercased()) else { return nil }
            if let qop = fields["qop"] {
                guard qop.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "auth" }) else { return nil }
            }
        }
        self.fields = fields
        self.user = user
        self.password = password
        self.cnonce = cnonce
    }

    mutating func authorization(method: String, uri: String) -> String {
        if basic { return "Basic \(Data("\(user):\(password)".utf8).base64EncodedString())" }
        let realm = fields["realm", default: ""]
        let nonce = fields["nonce", default: ""]
        let algorithm = fields["algorithm", default: "MD5"]
        nonceCount += 1
        let nc = String(format: "%08x", nonceCount)
        var ha1 = Self.md5("\(user):\(realm):\(password)")
        if algorithm.lowercased() == "md5-sess" { ha1 = Self.md5("\(ha1):\(nonce):\(cnonce)") }
        let ha2 = Self.md5("\(method):\(uri)")
        let response = fields["qop"] == nil
            ? Self.md5("\(ha1):\(nonce):\(ha2)")
            : Self.md5("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)")
        var values = ["username=\(Self.quoted(user))", "realm=\(Self.quoted(realm))",
                      "nonce=\(Self.quoted(nonce))", "uri=\(Self.quoted(uri))",
                      "response=\(Self.quoted(response))", "algorithm=\(algorithm)"]
        if let opaque = fields["opaque"] { values.append("opaque=\(Self.quoted(opaque))") }
        if fields["qop"] != nil { values += ["qop=auth", "nc=\(nc)"] }
        if fields["qop"] != nil || algorithm.lowercased() == "md5-sess" {
            values.append("cnonce=\(Self.quoted(cnonce))")
        }
        return "Digest " + values.joined(separator: ", ")
    }

    private static func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

struct RTSPMessageParser {
    private static let maximumBufferedBytes = 1024 * 1024
    private static let headerDelimiter = Data("\r\n\r\n".utf8)
    private var buffer = CompactingByteBuffer()

    mutating func append(_ data: Data) throws -> [RTSPEvent] {
        buffer.append(data)
        guard buffer.unreadCount <= Self.maximumBufferedBytes else { throw RTSPError.invalidMessage }
        var events = [RTSPEvent]()
        var offset = buffer.readOffset
        defer { buffer.consume(to: offset) }
        while offset < buffer.count {
            if buffer.byte(at: offset) == 0x24 {
                guard buffer.count - offset >= 4 else { break }
                let size = Int(buffer.integer(at: offset + 2, count: 2))
                guard buffer.count - offset >= size + 4 else { break }
                events.append(.interleaved(
                    channel: buffer.byte(at: offset + 1),
                    packet: buffer.slice((offset + 4)..<(offset + 4 + size))
                ))
                offset += size + 4
                continue
            }

            guard let headerEnd = buffer.range(of: Self.headerDelimiter, from: offset) else { break }
            let headerData = buffer.slice(offset..<headerEnd.lowerBound)
            guard let header = String(data: headerData, encoding: .utf8) else {
                throw RTSPError.invalidMessage
            }
            let lines = header.components(separatedBy: "\r\n")
            guard let status = lines.first?.split(separator: " "), status.count >= 2,
                  status[0] == "RTSP/1.0", let statusCode = Int(status[1]) else {
                throw RTSPError.invalidMessage
            }
            let fields: [(String, String)] = lines.dropFirst().compactMap { line in
                guard let separator = line.firstIndex(of: ":") else { return nil }
                let name = line[..<separator].lowercased()
                let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
                return (name, value)
            }
            let headers = fields.reduce(into: [String: String]()) { result, field in
                if field.0 == "www-authenticate", result[field.0]?.lowercased().hasPrefix("digest ") == true { return }
                result[field.0] = field.1
            }
            guard let contentLength = Int(headers["content-length"] ?? "0"),
                  contentLength >= 0, contentLength <= Self.maximumBufferedBytes else {
                throw RTSPError.invalidMessage
            }
            let bodyStartOffset = headerEnd.upperBound
            guard buffer.count >= bodyStartOffset + contentLength else { break }
            let body = buffer.slice(bodyStartOffset..<(bodyStartOffset + contentLength))
            events.append(.response(RTSPResponse(
                statusCode: statusCode,
                headers: headers,
                body: body
            )))
            offset = bodyStartOffset + contentLength
        }
        return events
    }
}

struct RTSPInterleavedTransport: Equatable {
    let rtpChannel: UInt8
    let rtcpChannel: UInt8

    init?(header: String) {
        for specification in header.split(separator: ",") {
            let fields = specification.split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard fields.first?.uppercased() == "RTP/AVP/TCP" else { continue }
            guard let value = fields.dropFirst().compactMap({ field -> Substring? in
                let parts = field.split(separator: "=", maxSplits: 1)
                guard parts.count == 2, parts[0].lowercased() == "interleaved" else { return nil }
                return parts[1]
            }).first else { continue }
            let channels = value.split(separator: "-", maxSplits: 1)
            guard channels.count == 2,
                  let rtpChannel = UInt8(channels[0]),
                  let rtcpChannel = UInt8(channels[1]) else { return nil }
            self.rtpChannel = rtpChannel
            self.rtcpChannel = rtcpChannel
            return
        }
        return nil
    }
}

private struct RTSPSessionDescription {
    let trackURL: URL
    let sps: Data?
    let pps: Data?

    init?(response: RTSPResponse, requestURL: URL) {
        guard let text = String(data: response.body, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: .newlines)
        guard let videoStart = lines.firstIndex(where: { $0.lowercased().hasPrefix("m=video ") }) else {
            return nil
        }
        let videoLines = lines[videoStart...].prefix { line in
            line == lines[videoStart] || !line.lowercased().hasPrefix("m=")
        }
        guard videoLines.contains(where: {
            $0.lowercased().hasPrefix("a=rtpmap:") && $0.lowercased().contains("h264/90000")
        }) else { return nil }
        let control = videoLines.first(where: { $0.lowercased().hasPrefix("a=control:") })?
            .dropFirst("a=control:".count)
        guard let control, !control.isEmpty, control != "*" else { return nil }
        let base = response.headers["content-base"].flatMap(URL.init(string:)) ?? requestURL
        guard let trackURL = URL(string: String(control), relativeTo: base)?.absoluteURL else { return nil }

        let parameterText = videoLines.first(where: { $0.lowercased().contains("sprop-parameter-sets=") })
        let values = parameterText.flatMap { line -> [Substring]? in
            guard let range = line.range(of: "sprop-parameter-sets=", options: .caseInsensitive) else {
                return nil
            }
            return line[range.upperBound...].split(separator: ";", maxSplits: 1)[0].split(separator: ",")
        }
        self.trackURL = trackURL
        sps = values?.first.flatMap { Data(base64Encoded: String($0)) }
        pps = values.flatMap { $0.count > 1 ? Data(base64Encoded: String($0[1])) : nil }
    }
}

struct RTPH264Frame: Equatable {
    let timestamp: UInt32
    let nalUnits: [Data]
}

struct RTPH264Depacketizer {
    private var timestamp: UInt32?
    private var nalUnits = [Data]()
    private var fragment = Data()
    private var hasFragment = false
    private var lastSequence: UInt16?

    mutating func append(_ packet: Data) throws -> RTPH264Frame? {
        guard packet.count >= 12, packet.byte(at: 0) >> 6 == 2 else { throw RTSPError.invalidRTP }
        let firstByte = packet.byte(at: 0)
        let marker = packet.byte(at: 1) & 0x80 != 0
        let sequence = UInt16(packet.integer(at: 2, count: 2))
        let packetTimestamp = UInt32(packet.integer(at: 4, count: 4))
        var offset = 12 + Int(firstByte & 0x0f) * 4
        guard offset <= packet.count else { throw RTSPError.invalidRTP }
        if firstByte & 0x10 != 0 {
            guard offset + 4 <= packet.count else { throw RTSPError.invalidRTP }
            let extensionWords = Int(packet.integer(at: offset + 2, count: 2))
            offset += 4 + extensionWords * 4
            guard offset <= packet.count else { throw RTSPError.invalidRTP }
        }
        var payloadEnd = packet.count
        if firstByte & 0x20 != 0 {
            guard let padding = packet.last, padding > 0, Int(padding) <= payloadEnd - offset else {
                throw RTSPError.invalidRTP
            }
            payloadEnd -= Int(padding)
        }
        guard offset < payloadEnd else { throw RTSPError.invalidRTP }

        if let lastSequence, sequence != lastSequence &+ 1 {
            resetFrame()
        }
        self.lastSequence = sequence
        if let timestamp, timestamp != packetTimestamp {
            resetFrame()
        }
        timestamp = packetTimestamp
        let baseIndex = packet.startIndex
        let payload = packet[(baseIndex + offset)..<(baseIndex + payloadEnd)]
        try appendPayload(payload, detachSlice: !marker)

        guard marker else { return nil }
        guard !hasFragment, !nalUnits.isEmpty else {
            resetFrame()
            return nil
        }
        let frame = RTPH264Frame(timestamp: packetTimestamp, nalUnits: nalUnits)
        resetFrame()
        return frame
    }

    private mutating func appendPayload(_ payload: Data, detachSlice: Bool) throws {
        let firstByte = payload.byte(at: 0)
        let type = firstByte & 0x1f
        switch type {
        case 1...23:
            hasFragment = false
            nalUnits.append(detachSlice ? Data(payload) : payload)
        case 24:
            hasFragment = false
            var offset = 1
            let baseIndex = payload.startIndex
            while offset < payload.count {
                guard offset + 2 <= payload.count else { throw RTSPError.invalidRTP }
                let size = Int(payload.integer(at: offset, count: 2))
                offset += 2
                guard size > 0, offset + size <= payload.count else { throw RTSPError.invalidRTP }
                let nal = payload[(baseIndex + offset)..<(baseIndex + offset + size)]
                nalUnits.append(detachSlice ? Data(nal) : nal)
                offset += size
            }
        case 28:
            guard payload.count >= 2 else { throw RTSPError.invalidRTP }
            let secondByte = payload.byte(at: 1)
            let start = secondByte & 0x80 != 0
            let end = secondByte & 0x40 != 0
            if start {
                let header = (firstByte & 0xe0) | (secondByte & 0x1f)
                fragment.removeAll(keepingCapacity: true)
                fragment.append(header)
                fragment.append(payload.dropFirst(2))
                hasFragment = true
            } else if hasFragment {
                fragment.append(payload.dropFirst(2))
            }
            if end, hasFragment {
                nalUnits.append(fragment)
                hasFragment = false
            }
        default:
            throw RTSPError.unsupportedPacketization
        }
    }

    private mutating func resetFrame() {
        timestamp = nil
        nalUnits.removeAll(keepingCapacity: true)
        fragment.removeAll(keepingCapacity: true)
        hasFragment = false
    }
}

struct RTPH264SampleBuilder {
    private var builder = AVCSampleBuilder()
    private var sps: Data?
    private var pps: Data?
    private var configuredSPS: Data?
    private var configuredPPS: Data?
    private var timestampEpoch: UInt64 = 0
    private var lastTimestamp: UInt32?

    mutating func setParameterSets(sps: Data?, pps: Data?) {
        if let sps, self.sps != sps { self.sps = Data(sps) }
        if let pps, self.pps != pps { self.pps = Data(pps) }
    }

    mutating func sample(for frame: RTPH264Frame) throws -> CMSampleBuffer? {
        var videoNALs = [Data]()
        videoNALs.reserveCapacity(frame.nalUnits.count)
        var keyframe = false
        for nal in frame.nalUnits where !nal.isEmpty {
            switch nal.byte(at: 0) & 0x1f {
            case 7:
                if sps != nal { sps = Data(nal) }
            case 8:
                if pps != nal { pps = Data(nal) }
            case 9: break
            case 5:
                keyframe = true
                videoNALs.append(nal)
            default:
                videoNALs.append(nal)
            }
        }
        try configureIfNeeded()
        guard !videoNALs.isEmpty else { return nil }
        if let lastTimestamp, frame.timestamp < lastTimestamp,
           lastTimestamp - frame.timestamp > UInt32.max / 2 {
            timestampEpoch += 1 << 32
        }
        lastTimestamp = frame.timestamp
        let milliseconds = UInt32(((timestampEpoch + UInt64(frame.timestamp)) / 90) & UInt64(UInt32.max))
        return try builder.sample(
            nalUnits: videoNALs,
            timestamp: milliseconds,
            isKeyframe: keyframe
        )
    }

    private mutating func configureIfNeeded() throws {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty,
              sps != configuredSPS || pps != configuredPPS else { return }
        guard sps.count <= Int(UInt16.max), pps.count <= Int(UInt16.max), sps.count >= 4,
              sps.byte(at: 0) & 0x1f == 7, pps.byte(at: 0) & 0x1f == 8 else {
            throw RTSPError.invalidSDP
        }
        do {
            try builder.configure(sps: sps, pps: pps)
        } catch {
            throw RTSPError.invalidSDP
        }
        configuredSPS = sps
        configuredPPS = pps
    }
}

enum RTSPError: Error {
    case invalidMessage
    case invalidRTP
    case invalidSDP
    case unsupportedPacketization

    var playbackState: PlaybackState {
        switch self {
        case .invalidMessage, .invalidRTP:
            .reconnecting
        case .invalidSDP, .unsupportedPacketization:
            .unsupported
        }
    }
}
