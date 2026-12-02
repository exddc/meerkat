import Foundation

struct CameraInput: Equatable {
    var address: String
    var username = ""
    var password = ""
    var requiresAuthentication = true

    init(_ input: String) {
        address = input
        importCredentials()
    }

    init(
        playbackURLString: String,
        authenticationRequired: Bool?,
        credentials: CameraCredentials? = nil
    ) {
        self.init(playbackURLString)
        let hadEmbeddedCredentials = Self.containsCredentials(in: playbackURLString)
        if !hadEmbeddedCredentials, let credentials {
            username = credentials.username
            password = credentials.password
        }
        requiresAuthentication = authenticationRequired
            ?? (playbackURLString.isEmpty || credentials != nil || hadEmbeddedCredentials)
        address = Self.defaultReolinkAddress(from: playbackURLString) ?? address
    }

    mutating func importCredentials() {
        guard var components = Self.components(address) else { return }
        let items = components.queryItems ?? []
        let user = items.first { $0.name == "user" }
        let password = items.first { $0.name == "password" }
        guard user != nil || password != nil || components.user != nil || components.password != nil else { return }
        username = user?.value ?? components.user ?? ""
        self.password = password?.value ?? components.password ?? ""
        requiresAuthentication = true
        components.user = nil
        components.password = nil
        let remaining = items.filter { $0.name != "user" && $0.name != "password" }
        components.queryItems = remaining.isEmpty ? nil : remaining
        address = components.string ?? address
    }

    var streamURL: URL? {
        guard var components = Self.components(address) else { return nil }
        let isRTSP = components.scheme == "rtsp"
        if !isRTSP, components.path.isEmpty || components.path == "/" {
            components.path = "/flv"
        }
        var items = (components.queryItems ?? []).filter { $0.name != "user" && $0.name != "password" }
        if !isRTSP, components.path == "/flv" {
            for (name, value) in [("port", "1935"), ("app", "bcs"), ("stream", "channel0_sub.bcs")] {
                if !items.contains(where: { $0.name == name }) {
                    items.append(URLQueryItem(name: name, value: value))
                }
            }
        }
        if requiresAuthentication {
            if isRTSP {
                components.user = username
                components.password = password
            } else {
                items.append(URLQueryItem(name: "user", value: username))
                items.append(URLQueryItem(name: "password", value: password))
            }
        }
        components.queryItems = items.isEmpty ? nil : items
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        if !isRTSP {
            components.user = nil
            components.password = nil
        }
        components.fragment = nil
        return components.url
    }

    var completeStreamURL: URL? {
        guard !requiresAuthentication || (!username.isEmpty && !password.isEmpty) else { return nil }
        return streamURL
    }

    var completeStreamURLs: [URL] {
        guard !requiresAuthentication || (!username.isEmpty && !password.isEmpty),
              let streamURL else { return [] }
        guard usesEndpointDiscovery,
              let components = Self.components(address) else { return [streamURL] }
        let ports: [Int?] = components.port.map { [$0] } ?? [nil, 8554, 8555]
        let rtspURLs = ports.flatMap { port in
            ["/stream1", "/stream2", "/live0", "/live1"].compactMap { path in
                rtspURL(components: components, port: port, percentEncodedPath: path)
            }
        }
        return [streamURL] + rtspURLs
    }

    var completeStreamURLGroups: [[URL]] {
        let urls = completeStreamURLs
        guard usesEndpointDiscovery else { return urls.isEmpty ? [] : [urls] }
        return [
            urls.filter { $0.path == "/flv" || $0.path == "/stream1" },
            urls.filter { $0.path == "/live0" },
            urls.filter { $0.path == "/stream2" },
            urls.filter { $0.path == "/live1" },
        ].filter { !$0.isEmpty }
    }

    var usesEndpointDiscovery: Bool {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.contains("://"), let components = Self.components(address) else { return false }
        return components.path.isEmpty || components.path == "/"
    }

    var onvifDeviceServiceURLs: [URL] {
        guard usesEndpointDiscovery, let components = Self.components(address) else { return [] }
        return (components.port.map { [$0] } ?? [80, 2020, 8000, 8080, 8899]).compactMap { port in
            var url = URLComponents()
            url.scheme = "http"
            url.percentEncodedHost = components.percentEncodedHost
            url.port = port
            url.path = "/onvif/device_service"
            return url.url
        }
    }

    func advertisedStreamURLs(_ uris: [String]) -> [URL] {
        guard let components = Self.components(address) else { return [] }
        var seen = Set<URL>()
        return uris.compactMap { uri in
            guard let advertised = URLComponents(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)),
                  advertised.scheme?.lowercased() == "rtsp",
                  advertised.host?.isEmpty == false,
                  advertised.port.map({ (1...65535).contains($0) }) ?? true,
                  let url = rtspURL(
                    components: components,
                    port: advertised.port,
                    percentEncodedPath: advertised.percentEncodedPath,
                    percentEncodedQuery: advertised.percentEncodedQuery
                  ),
                  seen.insert(url).inserted else { return nil }
            return url
        }
    }

    private func rtspURL(
        components: URLComponents,
        port: Int?,
        percentEncodedPath: String,
        percentEncodedQuery: String? = nil
    ) -> URL? {
        var components = components
        components.scheme = "rtsp"
        components.port = port
        components.percentEncodedPath = percentEncodedPath
        components.percentEncodedQuery = percentEncodedQuery
        components.fragment = nil
        if requiresAuthentication {
            components.user = username
            components.password = password
        } else {
            components.user = nil
            components.password = nil
        }
        return components.url
    }

    private static func containsCredentials(in input: String) -> Bool {
        guard let components = components(input) else { return false }
        let items = components.queryItems ?? []
        return components.user != nil
            || components.password != nil
            || items.contains { $0.name == "user" || $0.name == "password" }
    }

    private static func defaultReolinkAddress(from input: String) -> String? {
        guard let components = components(input), components.path == "/flv" else { return nil }
        let items = (components.queryItems ?? []).filter { $0.name != "user" && $0.name != "password" }
        let defaults = [
            URLQueryItem(name: "port", value: "1935"),
            URLQueryItem(name: "app", value: "bcs"),
            URLQueryItem(name: "stream", value: "channel0_sub.bcs"),
        ]
        guard items.count == defaults.count, defaults.allSatisfy(items.contains) else { return nil }
        guard let host = components.host else { return nil }
        return components.port.map { "\(host):\($0)" } ?? host
    }

    private static func components(_ input: String) -> URLComponents? {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.contains(where: { $0.isWhitespace }) else { return nil }
        let address = input.contains("://") ? input : "https://\(input)"
        guard var components = URLComponents(string: address),
              let scheme = components.scheme?.lowercased(), ["https", "rtsp"].contains(scheme),
              let host = components.host, !host.isEmpty,
              components.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        components.scheme = scheme
        return components
    }
}
