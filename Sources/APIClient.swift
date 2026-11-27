import Foundation

protocol WCLApi: Sendable {
    var isDemo: Bool { get }
    // Reads the charger itself: live readings only, nothing with history.
    var isDirect: Bool { get }
    func live() async throws -> Live
    func sessions() async throws -> [ChargeSession]
    func session(id: Int) async throws -> ChargeSession?
    func history(hours: Int) async throws -> [HistoryPoint]
    func sessionSamples(id: Int) async throws -> [HistoryPoint]
    func wifi(hours: Int) async throws -> [WifiPoint]
    func lifetime(days: Int) async throws -> [LifetimeRow]
    func diagnostics() async throws -> Diagnostics
}

extension WCLApi {
    // what the app is talking to, for the messages that name it
    var peer: String { isDirect ? "the Wall Connector" : "the server" }
}

// What the address in Settings points at: the logger, or the charger itself.
enum Source: String, CaseIterable {
    case server
    case wallConnector
}

enum Server {
    // "demo" is a reserved address: it switches the whole app to generated data.
    static func isDemo(_ raw: String) -> Bool {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "demo"
    }

    // Accepts a bare host, host:port or a pasted URL. A typed scheme is kept,
    // and a missing port then means that scheme's default. Without a scheme a
    // local address keeps plain http and the server's 4680, while any other
    // name is taken to sit behind a proxy with a certificate: https, no port.
    static func baseURL(_ raw: String, defaultPort: Int = 4680) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let typedScheme = s.contains("://")
        if !typedScheme { s = "http://" + s }
        guard var parts = URLComponents(string: s), let host = parts.host, !host.isEmpty else {
            return nil
        }
        if !typedScheme && parts.port == nil {
            if isLocal(host) {
                parts.port = defaultPort
            } else {
                parts.scheme = "https"
            }
        }
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    // The addresses NSAllowsLocalNetworking lets plain http reach: private and
    // loopback IPv4 ranges, link-local, .local names and single-label names.
    // IPv6 literals are treated as local too; nobody exposes a charger on one.
    static func isLocal(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || h.hasSuffix(".local") || !h.contains(".") || h.contains(":") {
            return true
        }
        let octets = h.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (169, 254), (192, 168), (172, 16...31):
            return true
        default:
            return false
        }
    }

    // Where the graphs live. A typed address wins. Otherwise the server's own
    // pointer from /api/live is followed the way its web page follows it - a
    // bare port on the server's host, a full URL as it is - but never a bare
    // port on an https server address: a proxy does not listen there, so that
    // case needs the field.
    static func grafanaURL(setting: String, server: String, live: Live?) -> URL? {
        if !setting.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return baseURL(setting, defaultPort: 3399)
        }
        guard let hint = live?.grafana, hint.up == true, let raw = hint.url, !raw.isEmpty,
              let base = baseURL(server) else { return nil }
        if raw.contains("://") { return baseURL(raw, defaultPort: 3399) }
        guard base.scheme == "http", let port = Int(raw.hasPrefix(":") ? String(raw.dropFirst()) : raw),
              var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        parts.port = port
        return parts.url
    }

    // A Wall Connector speaks plain http on port 80 and nothing else, so the
    // host and a typed port are all that is kept.
    static func chargerURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "http://" + s }
        guard var parts = URLComponents(string: s), let host = parts.host, !host.isEmpty else {
            return nil
        }
        parts.scheme = "http"
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    static func make(_ raw: String, source: Source) -> (any WCLApi)? {
        if isDemo(raw) { return DemoApi() }
        switch source {
        case .server: return baseURL(raw).map(HTTPApi.init)
        case .wallConnector: return chargerURL(raw).map(WallConnectorApi.init)
        }
    }
}

struct HTTPApi: WCLApi {
    let base: URL
    var isDemo: Bool { false }
    var isDirect: Bool { false }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        return URLSession(configuration: config)
    }()

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try await fetch(path).value
    }

    // The response's Date header is the server's clock: the one honest way to
    // see a server whose clock drifted, since every timestamp it logs is local.
    private func fetch<T: Decodable>(_ path: String) async throws -> (value: T, serverDate: Date?) {
        guard let url = URL(string: path, relativeTo: base) else {
            throw URLError(.badURL)
        }
        let (data, response) = try await Self.session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let stamp = http.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate.date(from:))
        return (try JSONDecoder().decode(T.self, from: data), stamp)
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()

    func live() async throws -> Live {
        try await get("/api/live")
    }

    // Walks the whole history newest first. Server 1.2 pages on `before`; an
    // older server ignores the parameters and answers the same 200 rows every
    // time, which the progress check turns into a single page.
    func sessions() async throws -> [ChargeSession] {
        var all: [ChargeSession] = []
        var before: Int?
        for _ in 0..<25 {
            let query = "/api/sessions?limit=\(Self.pageSize)" + (before.map { "&before=\($0)" } ?? "")
            let page: [ChargeSession] = try await get(query)
            guard let first = page.first, let last = page.last else { break }
            if let before, first.id >= before { break }
            all += page
            if page.count < Self.pageSize { break }
            before = last.id
        }
        return all
    }

    private static let pageSize = 200

    // One row, fetched the way the server's own page does it. A server older
    // than 1.2 ignores both parameters and answers with its newest 200, which
    // still hold the open session.
    func session(id: Int) async throws -> ChargeSession? {
        let rows: [ChargeSession] = try await get("/api/sessions?limit=1&before=\(id + 1)")
        return rows.first { $0.id == id }
    }

    func wifi(hours: Int) async throws -> [WifiPoint] {
        try await get("/api/wifi?hours=\(min(max(hours, 1), 720))")
    }

    func lifetime(days: Int) async throws -> [LifetimeRow] {
        try await get("/api/lifetime?days=\(min(max(days, 1), 366))")
    }

    func history(hours: Int) async throws -> [HistoryPoint] {
        try await get("/api/history?hours=\(min(max(hours, 1), 720))")
    }

    // Server 1.2 and later; older servers answer 404 and the caller falls back.
    func sessionSamples(id: Int) async throws -> [HistoryPoint] {
        try await get("/api/sessions/\(id)/samples")
    }

    func diagnostics() async throws -> Diagnostics {
        let (live, stamp): (Live, Date?) = try await fetch("/api/live")
        let errors: [PollError] = (try? await get("/api/errors")) ?? []
        return Diagnostics(live: live, serverClock: stamp, lastError: errors.first)
    }
}
