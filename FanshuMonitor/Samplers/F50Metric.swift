import Foundation

nonisolated enum F50HeaderPreference: String, CaseIterable, Sendable {
    case remaining, remainingPercent, today, month, speed
    case signal, noiseRatio, network
    case wifiClients, cpuTemperature
    case hidden

    // The text reading and the trailing signal bars are independent.
    var metric: F50Metric? {
        switch self {
        case .remaining: .remaining
        case .remainingPercent: .remainingPercent
        case .today: .today
        case .month: .month
        case .speed: .download
        case .signal: .currentRSRP
        case .noiseRatio: .noiseRatio
        case .network: .band5G
        case .wifiClients: .wifiClients
        case .cpuTemperature: .cpuTemperature
        case .hidden: nil
        }
    }

    var showsBars: Bool {
        self == .signal || self == .noiseRatio || self == .network || self == .hidden
    }

    func title(locale: Locale) -> String {
        let zh = locale.language.languageCode == .chinese
        guard let metric else { return zh ? "不显示" : "None" }
        return switch self {
        case .today: zh ? "今日用量" : "Today’s data"
        case .month: zh ? "本月用量" : "Monthly data"
        case .speed: zh ? "实时网速" : "Live speeds"
        case .signal: zh ? "信号强度" : "Signal"
        case .noiseRatio: zh ? "信噪比" : "SINR / SNR"
        case .network: zh ? "制式与频段" : "Network and band"
        default: metric.title(locale: locale)
        }
    }

    func value(in readings: F50Readings, locale: Locale) -> String {
        guard let metric else { return "" }
        let signal = readings.signal
        func reading(_ field: F50Metric) -> String {
            field.value(in: readings, locale: locale)
        }
        switch self {
        case .signal:
            let label: String
            let power: String
            switch signal.activeRadio {
            case .nr:
                label = "5G"
                power = reading(signal.rsrp5G == nil ? .strength5G : .rsrp5G)
            case .lte:
                label = "LTE"
                power = reading(.rsrpLTE)
            case nil:
                label = title(locale: locale)
                power = reading(.rssi)
            }
            return "\(label) \(power == "--" ? reading(.signalBars) : power)"
        case .network:
            switch signal.activeRadio {
            case .nr: return signal.band5G.map { "5G n\($0)" } ?? "5G"
            case .lte: return signal.carrierAggregation == true ? "LTE+" : "LTE"
            case nil: return signal.networkType ?? "\(F50Metric.networkType.title(locale: locale)) --"
            }
        case .speed:
            let down = reading(.download).replacingOccurrences(of: " ", with: "")
            let up = reading(.upload).replacingOccurrences(of: " ", with: "")
            return "↓\(down)  ↑\(up)"
        case .noiseRatio where signal.activeRadio == nil:
            return "\(title(locale: locale)) --"
        case .remainingPercent where readings.limit == .unset:
            return reading(.remaining)
        default:
            return "\(metric.panelTitle(in: readings, locale: locale)) \(reading(metric))"
        }
    }
}

nonisolated enum F50Metric: String, CaseIterable, Sendable, Hashable {
    case download, upload, today, month
    case period, cap, used, remaining, usedPercent, remainingPercent
    case cycleUsage, cycleStart, cycleEnd, settlementDay
    case monthDownload, monthUpload, monthTime
    case session, sessionDownload, sessionUpload, sessionTime
    case networkType, provider, wifiClients, pppStatus, pdpType, mtu
    case currentRSRP, currentRSRQ, noiseRatio
    case signalBars, rssi, rsrp5G, rsrq5G, snr5G, strength5G, band5G, channel5G
    case rsrpLTE, rsrqLTE, sinrLTE, carrierAggregation
    case uptime, cpuTemperature, cpuUsage, memoryUsage
    case storageAvailable, storageUsed, storageTotal, storagePercent

    static let defaults: Set<Self> = [.download, .upload, .today, .month]

    enum Group: String, CaseIterable, Sendable {
        case traffic, network, signal, device

        func title(locale: Locale) -> String {
            let zh = locale.language.languageCode == .chinese
            switch self {
            case .traffic: return zh ? "流量" : "Data"
            case .network: return zh ? "网络" : "Network"
            case .signal: return zh ? "信号" : "Signal"
            case .device: return zh ? "设备" : "Device"
            }
        }
    }

    var group: Group {
        switch self {
        case .download, .upload, .today, .month, .period, .cap, .used, .remaining, .usedPercent, .remainingPercent,
             .cycleUsage, .cycleStart, .cycleEnd, .settlementDay, .monthDownload, .monthUpload, .monthTime,
             .session, .sessionDownload, .sessionUpload, .sessionTime: .traffic
        case .networkType, .provider, .wifiClients, .pppStatus, .pdpType, .mtu: .network
        case .currentRSRP, .currentRSRQ, .noiseRatio, .signalBars, .rssi,
             .rsrp5G, .rsrq5G, .snr5G, .strength5G, .band5G, .channel5G,
             .rsrpLTE, .rsrqLTE, .sinrLTE, .carrierAggregation: .signal
        case .uptime, .cpuTemperature, .cpuUsage, .memoryUsage,
             .storageAvailable, .storageUsed, .storageTotal, .storagePercent: .device
        }
    }

    // The plan decides whether .month and the quota need a modem snapshot.
    var needsLiveData: Bool {
        switch self {
        case .download, .upload, .monthDownload, .monthUpload, .monthTime,
             .session, .sessionDownload, .sessionUpload, .sessionTime: true
        default: group == .network || group == .signal
        }
    }

    var needsSignalDetails: Bool {
        switch self {
        case .currentRSRQ, .noiseRatio, .rssi, .rsrq5G, .snr5G, .strength5G,
             .band5G, .channel5G, .rsrqLTE, .sinrLTE: true
        default: false
        }
    }

    func title(locale: Locale) -> String {
        let zh = locale.language.languageCode == .chinese
        return switch self {
        case .download: zh ? "下行" : "Down"
        case .upload: zh ? "上行" : "Up"
        case .today: zh ? "今日" : "Today"
        case .month: zh ? "本月" : "Month"
        case .period: zh ? "限额周期" : "Period"
        case .cap: zh ? "流量上限" : "Data cap"
        case .used: zh ? "本期已用" : "Data used"
        case .remaining: zh ? "剩余流量" : "Data left"
        case .usedPercent: zh ? "已用比例" : "Used %"
        case .remainingPercent: zh ? "剩余比例" : "Left %"
        case .cycleUsage: zh ? "账期流量" : "Cycle data"
        case .cycleStart: zh ? "账期开始" : "Cycle start"
        case .cycleEnd: zh ? "账期结束" : "Cycle end"
        case .settlementDay: zh ? "结算日" : "Reset day"
        case .monthDownload: zh ? "基带月下行" : "Month RX"
        case .monthUpload: zh ? "基带月上行" : "Month TX"
        case .monthTime: zh ? "本月在线" : "Month time"
        case .session: zh ? "本次流量" : "Session"
        case .sessionDownload: zh ? "本次下行" : "Session RX"
        case .sessionUpload: zh ? "本次上行" : "Session TX"
        case .sessionTime: zh ? "本次在线" : "Online"
        case .networkType: zh ? "网络制式" : "Network"
        case .provider: zh ? "运营商" : "Carrier"
        case .wifiClients: zh ? "连接设备" : "Wi-Fi clients"
        case .pppStatus: zh ? "拨号状态" : "PPP status"
        case .pdpType: zh ? "PDP 类型" : "PDP type"
        case .mtu: "MTU"
        case .currentRSRP: zh ? "RSRP（自动）" : "RSRP (Auto)"
        case .currentRSRQ: zh ? "RSRQ（自动）" : "RSRQ (Auto)"
        case .noiseRatio: zh ? "信噪比（自动）" : "SINR / SNR (Auto)"
        case .signalBars: zh ? "信号格" : "Signal bars"
        case .rssi: "RSSI"
        case .rsrp5G: "5G RSRP"
        case .rsrq5G: "5G RSRQ"
        case .snr5G: "5G SNR"
        case .strength5G: zh ? "5G 强度" : "5G power"
        case .band5G: zh ? "5G 频段" : "5G band"
        case .channel5G: zh ? "5G 频点" : "NR-ARFCN"
        case .rsrpLTE: "LTE RSRP"
        case .rsrqLTE: "LTE RSRQ"
        case .sinrLTE: "LTE SINR"
        case .carrierAggregation: zh ? "载波聚合" : "LTE CA"
        case .uptime: zh ? "运行时间" : "Uptime"
        case .cpuTemperature: zh ? "CPU 温度" : "CPU temp"
        case .cpuUsage: zh ? "CPU 占用" : "CPU usage"
        case .memoryUsage: zh ? "内存占用" : "Memory"
        case .storageAvailable: zh ? "可用存储" : "Free space"
        case .storageUsed: zh ? "已用存储" : "Space used"
        case .storageTotal: zh ? "存储容量" : "Capacity"
        case .storagePercent: zh ? "存储占用" : "Storage %"
        }
    }

    private func automaticReading(_ signal: F50Readings.Signal) -> (label: String, value: Double?, unit: String)? {
        guard self == .currentRSRP || self == .currentRSRQ || self == .noiseRatio else { return nil }
        return switch (self, signal.activeRadio) {
        case (.currentRSRP, .nr): ("5G RSRP", signal.rsrp5G, "dBm")
        case (.currentRSRP, .lte): ("LTE RSRP", signal.rsrpLTE, "dBm")
        case (.currentRSRQ, .nr): ("5G RSRQ", signal.rsrq5G, "dB")
        case (.currentRSRQ, .lte): ("LTE RSRQ", signal.rsrqLTE, "dB")
        case (.noiseRatio, .nr) where signal.sinr5G != nil: ("5G SINR", signal.sinr5G, "dB")
        case (.noiseRatio, .nr): ("5G SNR", signal.snr5G, "dB")
        case (.noiseRatio, .lte) where signal.sinrLTE != nil: ("LTE SINR", signal.sinrLTE, "dB")
        case (.noiseRatio, .lte): ("LTE SNR", signal.snrLTE, "dB")
        default: nil
        }
    }

    func panelTitle(in readings: F50Readings, locale: Locale) -> String {
        automaticReading(readings.signal)?.label ?? title(locale: locale)
    }

    func value(in readings: F50Readings, locale: Locale) -> String {
        let live = readings.live
        let signal = readings.signal
        let zh = locale.language.languageCode == .chinese
        let noLimit = zh ? "未设限" : "No limit"

        func percent(_ value: Double?) -> String {
            guard let value else { return "--" }
            return value.formatted(.number.locale(locale).precision(.fractionLength(0...1))) + "%"
        }

        func radio(_ value: Double?, _ unit: String) -> String {
            guard let value else { return "--" }
            return value.formatted(.number.locale(locale).precision(.fractionLength(0...1))) + " " + unit
        }

        func ratio(_ part: UInt64?, _ total: UInt64?) -> String {
            guard let part, let total, total > 0 else { return "--" }
            return percent(100 * Double(part) / Double(total))
        }

        func duration(_ total: UInt64?) -> String {
            guard let total else { return "--" }
            let days = total / 86_400, hours = total / 3_600 % 24
            let minutes = total / 60 % 60, seconds = total % 60
            if days > 0 { return zh ? "\(days)天\(hours)时" : "\(days)d \(hours)h" }
            if hours > 0 { return zh ? "\(hours)时\(minutes)分" : "\(hours)h \(minutes)m" }
            if minutes > 0 { return zh ? "\(minutes)分\(seconds)秒" : "\(minutes)m \(seconds)s" }
            return zh ? "\(seconds)秒" : "\(seconds)s"
        }

        switch self {
        case .download: return F50Readings.formatted(readings.download, rate: true)
        case .upload: return F50Readings.formatted(readings.upload, rate: true)
        case .today: return F50Readings.formatted(readings.today)
        case .month: return F50Readings.formatted(readings.month)
        case .period:
            switch readings.limit {
            case .daily: return zh ? "每日" : "Daily"
            case .monthly: return zh ? "每月" : "Monthly"
            case .billingCycle: return zh ? "账期" : "Billing cycle"
            case .unset: return noLimit
            case nil: return "--"
            }
        case .cap: return readings.limit == .unset ? noLimit : F50Readings.formatted(readings.cap)
        case .used: return F50Readings.formatted(readings.used)
        case .remaining: return readings.limit == .unset ? noLimit : F50Readings.formatted(readings.remaining)
        case .usedPercent: return ratio(readings.used, readings.cap)
        case .remainingPercent: return ratio(readings.remaining, readings.cap)
        case .cycleUsage: return F50Readings.formatted(readings.cycleUsage)
        case .cycleStart: return readings.cycleStart ?? "--"
        case .cycleEnd: return readings.cycleEnd ?? "--"
        case .settlementDay: return readings.settlementDay.map { zh ? "每月\($0)日" : "Day \($0)" } ?? "--"
        case .monthDownload: return F50Readings.formatted(live.monthRX)
        case .monthUpload: return F50Readings.formatted(live.monthTX)
        case .monthTime: return duration(live.monthTime)
        case .session: return F50Readings.formatted(live.session)
        case .sessionDownload: return F50Readings.formatted(live.sessionRX)
        case .sessionUpload: return F50Readings.formatted(live.sessionTX)
        case .sessionTime: return duration(live.sessionTime)
        case .networkType: return signal.networkType ?? "--"
        case .provider: return live.provider ?? "--"
        case .wifiClients: return live.wifiClients.map(String.init) ?? "--"
        case .pppStatus:
            switch live.pppStatus?.lowercased() {
            case "ppp_connected", "connected": return zh ? "已连接" : "Connected"
            case "ppp_disconnected", "disconnected": return zh ? "未连接" : "Disconnected"
            case "ppp_connecting", "connecting": return zh ? "连接中" : "Connecting"
            case "ppp_disconnecting", "disconnecting": return zh ? "断开中" : "Disconnecting"
            default: return live.pppStatus ?? "--"
            }
        case .pdpType: return live.pdpType ?? "--"
        case .mtu: return live.mtu.map(String.init) ?? "--"
        case .currentRSRP, .currentRSRQ, .noiseRatio:
            guard let reading = automaticReading(signal) else { return "--" }
            return radio(reading.value, reading.unit)
        case .signalBars: return signal.bars.map { zh ? "\($0) 格" : "\($0) \($0 == 1 ? "bar" : "bars")" } ?? "--"
        case .rssi: return radio(signal.rssi, "dBm")
        case .rsrp5G: return radio(signal.rsrp5G, "dBm")
        case .rsrq5G: return radio(signal.rsrq5G, "dB")
        case .snr5G: return radio(signal.snr5G, "dB")
        case .strength5G: return radio(signal.strength5G, "dBm")
        case .band5G: return signal.band5G.map { "n\($0)" } ?? "--"
        case .channel5G: return signal.channel5G.map(String.init) ?? "--"
        case .rsrpLTE: return radio(signal.rsrpLTE, "dBm")
        case .rsrqLTE: return radio(signal.rsrqLTE, "dB")
        case .sinrLTE: return radio(signal.sinrLTE, "dB")
        case .carrierAggregation:
            guard let active = signal.carrierAggregation else { return "--" }
            return active ? (zh ? "已聚合" : "On") : (zh ? "未聚合" : "Off")
        case .uptime: return duration(readings.uptime)
        case .cpuTemperature:
            guard let temperature = readings.cpuTemperature else { return "--" }
            return temperature.formatted(.number.locale(locale).precision(.fractionLength(0...2))) + "°C"
        case .cpuUsage: return percent(readings.cpuUsage)
        case .memoryUsage: return percent(readings.memoryUsage)
        case .storageAvailable: return F50Readings.formatted(readings.storageAvailable)
        case .storageUsed: return F50Readings.formatted(readings.storageUsed)
        case .storageTotal: return F50Readings.formatted(readings.storageTotal)
        case .storagePercent: return ratio(readings.storageUsed, readings.storageTotal)
        }
    }
}
