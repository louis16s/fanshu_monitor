import CryptoKit
import Foundation

nonisolated struct F50Readings: Equatable, Sendable {
    enum Limit: Equatable, Sendable {
        case unset
        case daily(UInt64)
        case monthly(UInt64)
        case billingCycle(UInt64, used: UInt64?)
    }

    fileprivate enum MonthSource: Sendable {
        case legacy, system, modem
    }

    fileprivate struct Cycle: Equatable, Sendable {
        var start: String?
        var end: String?
        var bytes: UInt64?

        func fillingMissing(from usage: Self) -> Self {
            // The two responses can straddle the device's settlement midnight.
            if let start, let other = usage.start, start != other { return self }
            if let end, let other = usage.end, end != other { return self }
            return Self(start: start ?? usage.start, end: end ?? usage.end, bytes: bytes ?? usage.bytes)
        }
    }

    struct Signal: Equatable, Sendable {
        enum Radio { case nr, lte }

        var networkType: String?
        var bars: UInt64?
        var rsrp5G: Double?
        var rsrq5G: Double?
        var snr5G: Double?
        var sinr5G: Double?
        var strength5G: Double?
        var band5G: UInt64?
        var channel5G: UInt64?
        var rsrpLTE: Double?
        var rsrqLTE: Double?
        var snrLTE: Double?
        var sinrLTE: Double?
        var rssi: Double?
        var carrierAggregation: Bool?

        // A handover can leave measurements for both radios in the same reply.
        // Prefer the declared connection, never an old value from another radio.
        var activeRadio: Radio? {
            let type = networkType?.uppercased() ?? ""
            if type.contains("5G") || type.hasPrefix("NR") || type == "NSA" || type == "SA" { return .nr }
            if type.contains("LTE") || type.contains("4G") { return .lte }
            guard type.isEmpty else { return nil }
            if rsrp5G != nil || strength5G != nil || rsrq5G != nil || sinr5G != nil || snr5G != nil { return .nr }
            if rsrpLTE != nil || rsrqLTE != nil || sinrLTE != nil || snrLTE != nil { return .lte }
            return nil
        }
    }

    struct Live: Equatable, Sendable {
        var download: UInt64?
        var upload: UInt64?
        var monthRX: UInt64?
        var monthTX: UInt64?
        var sessionRX: UInt64?
        var sessionTX: UInt64?
        var sessionTime: UInt64?
        var monthTime: UInt64?
        var wifiClients: UInt64?
        var provider: String?
        var pdpType: String?
        var mtu: UInt64?
        var pppStatus: String?

        private static func total(_ rx: UInt64?, _ tx: UInt64?) -> UInt64? {
            guard let rx, let tx else { return nil }
            let (bytes, overflow) = rx.addingReportingOverflow(tx)
            return overflow ? nil : bytes
        }

        var month: UInt64? { Self.total(monthRX, monthTX) }
        var session: UInt64? { Self.total(sessionRX, sessionTX) }
    }

    fileprivate(set) var live = Live()
    fileprivate(set) var signal = Signal()
    var download: UInt64? {
        get { live.download }
        set { live.download = newValue }
    }
    var upload: UInt64? {
        get { live.upload }
        set { live.upload = newValue }
    }
    var today: UInt64?
    var limit: Limit?
    var uptime: UInt64?
    var cpuTemperature: Double?
    var cpuUsage: Double?
    var memoryUsage: Double?
    var storageAvailable: UInt64?
    var storageTotal: UInt64?
    var storageUsed: UInt64?
    var settlementDay: UInt64?

    private var systemMonth: UInt64?
    fileprivate var modemMonth: UInt64?
    fileprivate var monthSource: MonthSource = .legacy
    fileprivate var usageCycle = Cycle()
    fileprivate var planCycle = Cycle()

    init(download: UInt64? = nil, upload: UInt64? = nil, today: UInt64? = nil,
         month: UInt64? = nil, limit: Limit? = nil) {
        live.download = download
        live.upload = upload
        self.today = today
        self.systemMonth = month
        self.limit = limit
    }

    var usesModemCounters: Bool { monthSource == .modem }

    var needsModemMonth: Bool {
        if monthSource == .legacy, case .monthly = limit { return systemMonth == nil }
        return usesModemCounters
    }

    var month: UInt64? {
        get {
            switch monthSource {
            case .modem: modemMonth
            case .system: systemMonth
            case .legacy: systemMonth ?? modemMonth
            }
        }
        set {
            if monthSource == .modem { modemMonth = newValue }
            else { systemMonth = newValue }
        }
    }

    mutating func applyPlan(_ plan: Self) {
        limit = plan.limit
        monthSource = plan.monthSource
        planCycle = plan.planCycle
        settlementDay = plan.settlementDay
    }

    mutating func applyLive(_ sample: Self) {
        applySignal(sample)
        live = sample.live
        // Only a directly constructed rates fixture can supply a total without directions.
        modemMonth = sample.modemMonth
        if modemMonth == nil, sample.monthSource == .legacy, sample.limit == nil {
            modemMonth = sample.systemMonth
        }
    }

    mutating func applySignal(_ sample: Self) {
        signal = sample.signal
    }

    private var cycle: Cycle { planCycle.fillingMissing(from: usageCycle) }
    var cycleStart: String? { cycle.start }
    var cycleEnd: String? { cycle.end }
    var cycleUsage: UInt64? {
        if case .billingCycle(_, let bytes?) = limit { return bytes }
        return cycle.bytes
    }

    var cap: UInt64? {
        switch limit {
        case .daily(let bytes), .monthly(let bytes), .billingCycle(let bytes, _): bytes
        case .unset, nil: nil
        }
    }

    var used: UInt64? {
        switch limit {
        case .daily: today
        case .monthly: month
        case .billingCycle: cycleUsage
        case .unset, nil: nil
        }
    }

    var remaining: UInt64? {
        guard let cap, let used else { return nil }
        return used >= cap ? 0 : cap - used
    }

    static func formatted(_ bytes: UInt64?, rate: Bool = false) -> String {
        guard let bytes else { return "--" }
        let units = ["B", "KB", "MB", "GB", "TB", "PB", "EB"]
        var amount = Double(bytes)
        var index = 0
        while amount >= 1024 && index < units.count - 1 {
            amount /= 1024
            index += 1
        }
        let value = amount.formatted(.number.precision(.fractionLength(0...(amount >= 100 ? 0 : 1))))
        return "\(value) \(units[index])" + (rate ? "/s" : "")
    }
}

nonisolated enum F50Error: Error {
    case rejected, unexpectedResponse
}

nonisolated final class F50Client: Sendable {
    static let baseAddress = "http://\(F50Network.gateway):2333"

    enum Endpoint: Sendable, Equatable {
        case usage, limit, rates, monthTotals, signal, signalDetails, ratesWithSignalDetails

        var onlySignal: Bool { self == .signal || self == .signalDetails }

        var path: String {
            switch self {
            case .usage: "/api/baseDeviceInfo"
            case .limit: "/api/get_data_limit"
            case .rates, .monthTotals, .signal, .signalDetails, .ratesWithSignalDetails:
                "/api/goform/goform_get_cmd_process"
            }
        }
    }

    private enum Key: String, CodingKey {
        case rx = "realtime_rx_thrpt", tx = "realtime_tx_thrpt"
        case monthRX = "monthly_rx_bytes", monthTX = "monthly_tx_bytes"
        case sessionRX = "realtime_rx_bytes", sessionTX = "realtime_tx_bytes"
        case sessionTime = "realtime_time", monthTime = "monthly_time"
        case wifiClients = "wifi_access_sta_num", networkType = "network_type", provider = "network_provider"
        case rsrp5G = "Z5g_rsrp", rsrpLTE = "lte_rsrp", bars = "network_signalbar", rssi
        case radio = "network_information", nrRSRP = "nr_rsrp", nrRSRQ = "nr_rsrq", nrSNR = "Nr_snr"
        case nrStrength = "Nr_signal_strength", nrBand = "Nr_bands", nrChannel = "Nr_fcn", nrSINR = "Nr_sinr"
        case rsrqLTE = "lte_rsrq", snrLTE = "lte_snr", sinrLTE = "lte_sinr"
        case networkRSSI = "network_rssi", lteRSSI = "lte_rssi"
        case pdpType = "pdp_type", mtu, aggregation = "Lte_ca_status", pppStatus = "ppp_status"
        case daily = "daily_data", monthly = "monthly_data"
        case maxBytes = "data_flow_max_limit", period = "data_flow_check_daily_or_monthly"
        case reference = "data_check_reference", settlementDay = "data_flow_settlement_day"
        case cycle = "billing_cycle_data", cycleStart = "billing_cycle_start", cycleEnd = "billing_cycle_end"
        case uptime = "boot_time", cpuTemperature = "cpu_temp", cpuUsage = "cpu_usage", memoryUsage = "mem_usage"
        case available = "internal_available_storage", total = "internal_total_storage", used = "internal_used_storage"
    }

    private static let signalCommands = [
        Key.networkType, .rsrp5G, .rsrpLTE, .rssi, .bars, .aggregation
    ].map(\.rawValue).joined(separator: ",")
    // On F50, network_information expands into top-level NR fields. Only
    // request this bundle for selected details; never decode cell identifiers.
    private static let signalDetails = [
        Key.radio, .rsrqLTE, .snrLTE, .sinrLTE, .networkRSSI, .lteRSSI
    ].map(\.rawValue).joined(separator: ",")
    private static let rateCommands = [
        Key.rx, .tx, .monthRX, .monthTX, .sessionRX, .sessionTX, .sessionTime, .monthTime,
        .wifiClients, .provider, .pdpType, .mtu, .pppStatus
    ].map(\.rawValue).joined(separator: ",") + "," + signalCommands

    private let authorization: String
    private let session: URLSession

    init(password: String) {
        authorization = Self.hex(SHA256.hash(data: Data(password.utf8)))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0
        ]
        configuration.timeoutIntervalForResource = 5
        configuration.timeoutIntervalForRequest = 3
        session = URLSession(configuration: configuration)
    }

    func invalidate() { session.invalidateAndCancel() }
    deinit { invalidate() }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    // UFI-TOOLS 4.1.x public request format (API_Doc.md §1.2). The protocol
    // constant is independent of the user's password; the query is not signed.
    static func signature(_ endpoint: Endpoint, millis: String) -> String {
        let key = SymmetricKey(data: Data("minikano_kOyXz0Ciz4V7wR0IeKmJFYFQ20jd".utf8))
        let input = Data("minikanoGET\(endpoint.path)\(millis)".utf8)
        let mac = Data(HMAC<Insecure.MD5>.authenticationCode(for: input, using: key))
        let halves = Data(SHA256.hash(data: mac.prefix(8))) + Data(SHA256.hash(data: mac.suffix(8)))
        return hex(SHA256.hash(data: halves))
    }

    func request(_ endpoint: Endpoint, now: Date = Date()) throws -> URLRequest {
        let millis = String(Int64(now.timeIntervalSince1970 * 1000))
        let commands: String? = switch endpoint {
        case .usage, .limit: nil
        case .rates: Self.rateCommands
        case .signal: Self.signalCommands
        case .signalDetails: Self.signalCommands + "," + Self.signalDetails
        case .ratesWithSignalDetails: Self.rateCommands + "," + Self.signalDetails
        case .monthTotals: "\(Key.monthRX.rawValue),\(Key.monthTX.rawValue)"
        }
        let query = commands.map { "?multi_data=1&isTest=false&cmd=\($0)&_=\(millis)" } ?? ""
        guard let url = URL(string: "\(Self.baseAddress)\(endpoint.path)\(query)") else {
            throw F50Error.unexpectedResponse
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(authorization, forHTTPHeaderField: "authorization")
        request.setValue(millis, forHTTPHeaderField: "kano-t")
        request.setValue(Self.signature(endpoint, millis: millis), forHTTPHeaderField: "kano-sign")
        return request
    }

    @concurrent func read(_ endpoint: Endpoint) async throws -> F50Readings {
        let (data, http) = try await MonitorHTTP.read(request(endpoint), session: session, maxLength: 64 * 1024)
        if [401, 403].contains(http.statusCode) { throw F50Error.rejected }
        guard http.statusCode == 200 else { throw F50Error.unexpectedResponse }
        return try Self.decode(data, for: endpoint)
    }

    private struct Fields: Decodable {
        let values: KeyedDecodingContainer<Key>

        init(from decoder: Decoder) throws { values = try decoder.container(keyedBy: Key.self) }

        func text(_ key: Key) -> String? {
            guard let raw = try? values.decode(String.self, forKey: key) else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.count <= 64, value.rangeOfCharacter(from: .controlCharacters) == nil,
                  !["", "--", "null", "n/a", "undefined", "unknown", "-1"].contains(value.lowercased())
            else { return nil }
            return value
        }

        func number(_ key: Key, in range: ClosedRange<UInt64> = 0 ... .max) -> UInt64? {
            let value = (try? values.decode(UInt64.self, forKey: key)) ?? text(key).flatMap(UInt64.init)
            guard let value, range.contains(value) else { return nil }
            return value
        }

        func signed(_ key: Key) -> Int64? {
            if let value = try? values.decode(Int64.self, forKey: key) { return value }
            return (try? values.decode(String.self, forKey: key)).flatMap(Int64.init)
        }

        func percentage(_ key: Key) -> Double? {
            guard let value = decimal(key), (0...100).contains(value) else { return nil }
            return value
        }

        private func decimal(_ key: Key) -> Double? {
            (try? values.decode(Double.self, forKey: key)) ?? text(key).flatMap(Double.init)
        }

        var temperature: Double? {
            guard let raw = decimal(.cpuTemperature) else { return nil }
            let celsius = raw >= 1_000 ? raw / 1_000 : raw
            return (0...150).contains(celsius) ? celsius : nil
        }

        private func radioValue(_ key: Key, unit: String, range: ClosedRange<Double>) -> Double? {
            let value: Double?
            if let number = try? values.decode(Double.self, forKey: key) {
                value = number
            } else {
                // Unlike byte counters, a measured signal-to-noise ratio can be -1 dB.
                guard let raw = try? values.decode(String.self, forKey: key), raw.utf8.count <= 32 else { return nil }
                var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if text.hasSuffix(unit) { text.removeLast(unit.count) }
                value = Double(text.trimmingCharacters(in: .whitespaces))
            }
            guard let value, range.contains(value) else { return nil }
            return value
        }

        var signal: F50Readings.Signal {
            func power(_ key: Key) -> Double? { radioValue(key, unit: "dbm", range: -160 ... -30) }
            func quality(_ key: Key) -> Double? { radioValue(key, unit: "db", range: -50 ... 0) }
            func noiseRatio(_ key: Key) -> Double? { radioValue(key, unit: "db", range: -30 ... 60) }
            let band = text(.nrBand)?.lowercased()
            let prefixedBand = band.flatMap { $0.hasPrefix("n") ? UInt64($0.dropFirst()) : nil }
            return .init(
                networkType: text(.networkType),
                bars: number(.bars, in: 0...5) ?? number(.rssi, in: 0...5),
                rsrp5G: power(.nrRSRP) ?? power(.rsrp5G), rsrq5G: quality(.nrRSRQ), snr5G: noiseRatio(.nrSNR),
                sinr5G: noiseRatio(.nrSINR), strength5G: power(.nrStrength),
                band5G: number(.nrBand, in: 1...1024) ?? prefixedBand.flatMap { (1...1024).contains($0) ? $0 : nil },
                channel5G: number(.nrChannel, in: 1...3_279_165),
                rsrpLTE: power(.rsrpLTE), rsrqLTE: quality(.rsrqLTE),
                snrLTE: noiseRatio(.snrLTE), sinrLTE: noiseRatio(.sinrLTE),
                rssi: power(.networkRSSI) ?? power(.lteRSSI) ?? power(.rssi),
                carrierAggregation: carrierAggregation
            )
        }

        var carrierAggregation: Bool? {
            if let value = number(.aggregation, in: 0...1) { return value == 1 }
            switch text(.aggregation)?.lowercased() {
            case "on", "enabled", "true": return true
            case "off", "disabled", "false": return false
            default: return try? values.decode(Bool.self, forKey: .aggregation)
            }
        }

        private func date(_ key: Key) -> String? {
            let style = Date.ISO8601FormatStyle().year().month().day()
            guard let value = text(key), let date = try? style.parse(value),
                  style.format(date) == value else { return nil }
            return value
        }

        var cycle: F50Readings.Cycle {
            .init(start: date(.cycleStart), end: date(.cycleEnd), bytes: number(.cycle))
        }
    }

    static func decode(_ data: Data, for endpoint: Endpoint) throws -> F50Readings {
        guard let fields = try? JSONDecoder().decode(Fields.self, from: data) else {
            throw F50Error.unexpectedResponse
        }
        switch endpoint {
        case .monthTotals:
            var totals = F50Readings()
            totals.live.monthRX = fields.number(.monthRX)
            totals.live.monthTX = fields.number(.monthTX)
            guard let month = totals.live.month else { throw F50Error.unexpectedResponse }
            totals.modemMonth = month
            return totals
        case .signal, .signalDetails:
            var sample = F50Readings()
            sample.signal = fields.signal
            guard sample.signal != .init() else { throw F50Error.unexpectedResponse }
            return sample
        case .rates, .ratesWithSignalDetails:
            let live = F50Readings.Live(
                download: fields.number(.rx), upload: fields.number(.tx),
                monthRX: fields.number(.monthRX), monthTX: fields.number(.monthTX),
                sessionRX: fields.number(.sessionRX), sessionTX: fields.number(.sessionTX),
                sessionTime: fields.number(.sessionTime), monthTime: fields.number(.monthTime),
                wifiClients: fields.number(.wifiClients), provider: fields.text(.provider),
                pdpType: fields.text(.pdpType), mtu: fields.number(.mtu, in: 1...65_535),
                pppStatus: fields.text(.pppStatus)
            )
            var rates = F50Readings()
            rates.signal = fields.signal
            guard live != .init() || rates.signal != .init() else { throw F50Error.unexpectedResponse }
            rates.live = live
            rates.modemMonth = live.month
            return rates
        case .limit:
            // UFI-TOOLS stores the cap in bytes. Its enforcement switch is independent of the plan.
            guard let raw = fields.signed(.maxBytes), raw >= -1 else { throw F50Error.unexpectedResponse }
            var plan = F50Readings(limit: .unset)
            if fields.values.contains(.reference) {
                switch fields.text(.reference) {
                case "android", "ufi": plan.monthSource = .system
                default: plan.monthSource = .modem
                }
            }
            plan.planCycle = fields.cycle
            plan.settlementDay = fields.number(.settlementDay, in: 1...31)
            guard raw > 0 else { return plan }
            let cap = UInt64(raw)
            switch fields.text(.period) {
            case "daily": plan.limit = .daily(cap)
            case "monthly": plan.limit = .monthly(cap)
            case "billing_cycle": plan.limit = .billingCycle(cap, used: plan.planCycle.bytes)
            default: throw F50Error.unexpectedResponse
            }
            return plan
        case .usage:
            var usage = F50Readings(today: fields.number(.daily), month: fields.number(.monthly))
            usage.usageCycle = fields.cycle
            usage.uptime = fields.number(.uptime).map { $0 / 1_000 }
            usage.cpuTemperature = fields.temperature
            usage.cpuUsage = fields.percentage(.cpuUsage)
            usage.memoryUsage = fields.percentage(.memoryUsage)
            usage.storageAvailable = fields.number(.available)
            usage.storageTotal = fields.number(.total)
            usage.storageUsed = fields.number(.used)
            guard usage != F50Readings() else { throw F50Error.unexpectedResponse }
            usage.monthSource = .system
            return usage
        }
    }
}
