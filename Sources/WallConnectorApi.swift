import Foundation

// The charger itself, read the way the server reads it: the four endpoints a
// Gen 3 answers on port 80, put together into the same Live the server
// serves. The charger keeps no history, so every call that needs one throws.
struct WallConnectorApi: WCLApi {
    let base: URL
    var isDemo: Bool { false }
    var isDirect: Bool { true }

    // version, wifi_status and lifetime move slowly and the charger's web
    // server is small, so they are read once a minute; vitals every poll.
    private let slow: SlowReadings

    init(base: URL) {
        self.base = base
        slow = SlowReadings(base: base)
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 8
        return URLSession(configuration: config)
    }()

    fileprivate static func get<T: Decodable>(_ path: String, from base: URL) async throws -> T {
        guard let url = URL(string: path, relativeTo: base) else {
            throw URLError(.badURL)
        }
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func live() async throws -> Live {
        var vitals: Vitals = try await Self.get("/api/1/vitals", from: base)
        // 255 is what the handle thermistor reads while the button on the plug
        // is pressed (they share a wire pair), not a temperature.
        if let handle = vitals.handleTempC, handle >= 255 {
            vitals.handleTempC = nil
        }
        let (device, lifetime) = await slow.read()
        var live = Live()
        live.ts = Int(Date().timeIntervalSince1970)
        live.ok = true
        live.vitals = vitals
        live.powerW = vitals.contactorClosed == true ? Self.phasePower(vitals) : 0
        live.evseStateText = vitals.evseState.flatMap { Self.evseState[$0] }
        live.lifetime = lifetime
        live.device = device.isEmpty ? nil : device
        return live
    }

    // The charger reports per-phase volts and amps; idle phases read a volt or two.
    static func phasePower(_ v: Vitals) -> Double {
        (v.voltageA ?? 0) * (v.currentA ?? 0)
            + (v.voltageB ?? 0) * (v.currentB ?? 0)
            + (v.voltageC ?? 0) * (v.currentC ?? 0)
    }

    // State 7 comes right after plugging in, with no energy and no current: a
    // hand-shake, not the fault other lists call it.
    static let evseState: [Int: String] = [
        0: "Booting",
        1: "No vehicle connected",
        2: "Connected, not ready",
        4: "Connected, ready",
        6: "Negotiating",
        7: "Starting up",
        8: "Charging finished",
        9: "Waiting for vehicle",
        10: "Charging at reduced power",
        11: "Charging",
    ]

    struct NoHistory: LocalizedError {
        var errorDescription: String? { "The Wall Connector keeps no history" }
    }

    func sessions() async throws -> [ChargeSession] { throw NoHistory() }
    func session(id: Int) async throws -> ChargeSession? { throw NoHistory() }
    func history(hours: Int) async throws -> [HistoryPoint] { throw NoHistory() }
    func sessionSamples(id: Int) async throws -> [HistoryPoint] { throw NoHistory() }
    func wifi(hours: Int) async throws -> [WifiPoint] { throw NoHistory() }
    func lifetime(days: Int) async throws -> [LifetimeRow] { throw NoHistory() }

    func diagnostics() async throws -> Diagnostics {
        Diagnostics(live: try await live(), serverClock: nil, lastError: nil)
    }
}

// The three readings the server takes every five minutes, kept for a minute
// here. A failed read keeps what it had and tries again on the next poll.
private actor SlowReadings {
    let base: URL
    private var device: [String: JSONValue] = [:]
    private var lifetime: Lifetime?
    private var readAt = Date.distantPast

    init(base: URL) {
        self.base = base
    }

    func read() async -> (device: [String: JSONValue], lifetime: Lifetime?) {
        if Date().timeIntervalSince(readAt) < 60 {
            return (device, lifetime)
        }
        let version: [String: JSONValue]? = try? await WallConnectorApi.get("/api/1/version", from: base)
        let wifi: [String: JSONValue]? = try? await WallConnectorApi.get("/api/1/wifi_status", from: base)
        let counters: [String: JSONValue]? = try? await WallConnectorApi.get("/api/1/lifetime", from: base)
        if let version {
            device.merge(version) { $1 }
        }
        if let wifi {
            device.merge(wifi) { $1 }
            // wifi_ssid comes back base64-encoded
            if case .string(let coded)? = device["wifi_ssid"], let data = Data(base64Encoded: coded),
               let ssid = String(data: data, encoding: .utf8) {
                device["wifi_ssid"] = .string(ssid)
            }
        }
        if let counters {
            lifetime = Self.lifetime(counters)
        }
        if version != nil, wifi != nil, counters != nil {
            readAt = Date()
        }
        return (device, lifetime)
    }

    // The charger's own names; the server's table renames one of them.
    private static func lifetime(_ raw: [String: JSONValue]) -> Lifetime {
        func int(_ key: String) -> Int? { raw[key]?.number.map { Int($0) } }
        var lt = Lifetime()
        lt.energyWh = raw["energy_wh"]?.number
        lt.chargeStarts = int("charge_starts")
        lt.connectorCycles = int("connector_cycles")
        lt.chargingTimeS = int("charging_time_s")
        lt.contactorCycles = int("contactor_cycles")
        lt.thermalFoldbacks = int("thermal_foldbacks")
        lt.alertCount = int("alert_count")
        lt.cyclesLoaded = int("contactor_cycles_loaded")
        lt.uptimeS = int("uptime_s")
        return lt
    }
}
