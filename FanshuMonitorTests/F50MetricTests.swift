import Foundation
import Testing
@testable import FanshuMonitor

struct F50MetricTests {
    private let zh = Locale(identifier: "zh-Hans")
    private let en = Locale(identifier: "en")

    private func decode(_ endpoint: F50Client.Endpoint, _ json: String) throws -> F50Readings {
        try F50Client.decode(Data(json.utf8), for: endpoint)
    }

    private func monthly(_ reference: String, cap: Int = 100) throws -> F50Readings {
        try decode(.limit, """
            {"data_flow_max_limit":\(cap),"data_flow_check_daily_or_monthly":"monthly",
             "data_check_reference":"\(reference)","data_flow_limit_enabled":"0"}
            """)
    }

    @Test func defaultMonthRequiresTwoMatchingModemCounters() throws {
        var sample = try decode(.usage, #"{"daily_data":7,"monthly_data":"81"}"#)
        sample.applyPlan(try monthly("default"))
        #expect(sample.needsModemMonth)
        #expect(sample.month == nil)
        #expect(sample.used == nil)
        #expect(sample.cap == 100)
        #expect(sample.remaining == nil)
        #expect(F50Metric.month.value(in: sample, locale: en) == "--")
        sample.applyLive(try decode(.rates, #"{"monthly_rx_bytes":"20","monthly_tx_bytes":5}"#))
        #expect(sample.today == 7)
        #expect(sample.month == 25)
        #expect(sample.used == 25)
        #expect(sample.remaining == 75)
        #expect(F50Metric.month.value(in: sample, locale: zh) == "25 B")
        #expect(F50Metric.usedPercent.value(in: sample, locale: zh) == "25%")
        #expect(F50Metric.remainingPercent.value(in: sample, locale: en) == "75%")

        for partial in [
            #"{"monthly_rx_bytes":31}"#, #"{"monthly_tx_bytes":"4"}"#,
            #"{"monthly_rx_bytes":"18446744073709551615","monthly_tx_bytes":1}"#
        ] {
            sample.applyLive(try decode(.rates, partial))
            #expect(sample.month == nil)
            #expect(sample.remaining == nil)
            #expect(F50Metric.remainingPercent.value(in: sample, locale: zh) == "--")
        }
        sample.applyLive(try decode(.rates, #"{"monthly_rx_bytes":0,"monthly_tx_bytes":"0"}"#))
        #expect(sample.remaining == 100)
    }

    @Test func onlyExplicitSystemReferencesUseAndroidMonth() throws {
        let live = try decode(.rates, #"{"monthly_rx_bytes":"9","monthly_tx_bytes":3,"realtime_rx_thrpt":8}"#)
        for reference in ["android", "ufi"] {
            var sample = try decode(.usage, #"{"monthly_data":70}"#)
            sample.applyPlan(try monthly(reference))
            sample.applyLive(live)
            #expect(!sample.needsModemMonth)
            #expect(sample.month == 70)
            #expect(sample.remaining == 30)
            #expect(F50Metric.monthDownload.value(in: sample, locale: en) == "9 B")
            sample.applyPlan(try monthly("other"))
            #expect(sample.needsModemMonth)
            #expect(sample.month == 12)
            #expect(sample.download == 8)
            sample.applyPlan(try monthly(reference))
            #expect(sample.month == 70)

            var missing = F50Readings(today: 4)
            missing.applyPlan(try monthly(reference))
            missing.applyLive(live)
            #expect(missing.month == nil)
            #expect(missing.remaining == nil)
        }
    }

    @Test func noCapStillRespectsTheDeviceMonthSource() throws {
        var sample = F50Readings(month: 90)
        for cap in [0, -1] {
            sample.applyPlan(try monthly("default", cap: cap))
            #expect(sample.limit == .unset)
            #expect(sample.needsModemMonth)
            sample.applyLive(try decode(.rates, #"{"monthly_rx_bytes":25,"monthly_tx_bytes":"5"}"#))
            #expect(sample.month == 30)
            #expect(sample.used == nil)
            #expect(sample.cap == nil)
            #expect(sample.remaining == nil)
            #expect(F50Metric.remaining.value(in: sample, locale: zh) == "未设限")
            #expect(F50Metric.cap.value(in: sample, locale: en) == "No limit")
            #expect(F50Metric.remainingPercent.value(in: sample, locale: en) == "--")
            sample.applyPlan(try monthly("ufi", cap: cap))
            #expect(!sample.needsModemMonth)
            #expect(sample.month == 90)
        }
    }

    @Test func alertAndReusedLiveSnapshotsCannotExchangeMonthSources() throws {
        let plan = try monthly("default")
        #expect(plan.needsModemMonth)
        let rates = try decode(.rates, #"{"monthly_rx_bytes":2,"monthly_tx_bytes":9}"#)
        var alert = plan
        alert.applyLive(rates)
        #expect(alert.remaining == 89)

        var cached = try decode(.usage, #"{"monthly_data":78}"#)
        alert.applyLive(cached)
        #expect(alert.remaining == nil)
        cached.applyPlan(try monthly("android"))
        cached.applyLive(rates)
        alert.applyLive(cached)
        #expect(cached.month == 78)
        #expect(alert.month == 11)
        #expect(alert.remaining == 89)
        var reversed = rates
        reversed.applyPlan(try monthly("ufi"))
        #expect(reversed.month == nil)
        reversed.applyPlan(plan)
        #expect(reversed.month == 11)
    }

    @Test func directAndLegacyPlansKeepTheirOriginalCounterSemantics() throws {
        var direct = F50Readings(month: 40, limit: .monthly(100))
        direct.applyLive(F50Readings(month: 75))
        #expect(direct.remaining == 60)
        direct.month = .max
        #expect(direct.remaining == 0)
        #expect(F50Metric.remainingPercent.value(in: direct, locale: en) == "0%")
        var legacy = F50Readings(today: 7)
        legacy.applyPlan(try decode(.limit, #"{"data_flow_max_limit":"100","data_flow_check_daily_or_monthly":"monthly"}"#))
        #expect(legacy.needsModemMonth)
        legacy.applyLive(F50Readings(month: 75))
        #expect(legacy.remaining == 25)
        legacy.applyPlan(try decode(.limit, """
            {"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"daily","data_check_reference":"default"}
            """))
        #expect(legacy.used == 7)
        #expect(legacy.remaining == 93)
        #expect(F50Metric.period.value(in: legacy, locale: en) == "Daily")
    }

    @Test func billingCyclesNeverBorrowCalendarOrPreviousCycleData() throws {
        var sample = try decode(.usage, """
            {"monthly_data":91,"daily_data":5,"billing_cycle_data":21,
             "billing_cycle_start":"2026-11-15","billing_cycle_end":"2026-12-14"}
            """)
        sample.applyPlan(try decode(.limit, """
            {"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle",
             "data_flow_settlement_day":"15","data_check_reference":"android"}
            """))
        #expect(sample.cycleStart == "2026-11-15")
        #expect(sample.cycleEnd == "2026-12-14")
        #expect(sample.used == 21)
        #expect(sample.remaining == 79)
        #expect(F50Metric.settlementDay.value(in: sample, locale: zh) == "每月15日")
        sample.applyPlan(try decode(.limit, """
            {"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle",
             "billing_cycle_data":"33","billing_cycle_start":"2026-11-15"}
            """))
        #expect(sample.limit == .billingCycle(100, used: 33))
        #expect(sample.remaining == 67)
        sample.applyPlan(try decode(.limit, """
            {"data_flow_max_limit":100,"data_flow_check_daily_or_monthly":"billing_cycle",
             "billing_cycle_data":null,"billing_cycle_start":"2026-12-15"}
            """))
        sample.applyLive(F50Readings(month: 12))
        #expect(sample.cycleStart == "2026-12-15")
        #expect(sample.cycleEnd == nil)
        #expect(sample.used == nil)
        #expect(sample.remaining == nil)
        #expect(F50Metric.cycleUsage.value(in: sample, locale: en) == "--")
    }

    @Test func metricCatalogIsLocalizedAndOnlyModemMetricsRequireLiveData() {
        #expect(F50Metric.defaults == [.download, .upload, .today, .month])
        #expect(F50Metric.Group.allCases.map { $0.title(locale: zh) } == ["流量", "网络", "信号", "设备"])
        #expect(F50Metric.Group.allCases.map { $0.title(locale: en) } == ["Data", "Network", "Signal", "Device"])
        let liveTraffic: Set<F50Metric> = [
            .download, .upload, .monthDownload, .monthUpload, .monthTime,
            .session, .sessionDownload, .sessionUpload, .sessionTime
        ]
        for locale in [en, zh] {
            let titles = F50Metric.allCases.map { $0.title(locale: locale) }
            #expect(!titles.contains(""))
            #expect(Set(titles).count == titles.count)
            for metric in F50Metric.allCases {
                #expect(metric.value(in: F50Readings(), locale: locale) == "--")
                let live = metric.group == .network || metric.group == .signal || liveTraffic.contains(metric)
                #expect(metric.needsLiveData == live)
            }
        }
    }

    @Test func deviceUnitsAndStorageSurviveLiveUpdates() throws {
        var sample = try decode(.usage, """
            {"boot_time":"90000999","cpu_temp":47880,"cpu_usage":"9.4","mem_usage":62.2,
             "internal_available_storage":1073741824,"internal_used_storage":"3221225472",
             "internal_total_storage":"4294967296","realtime_rx_thrpt":"99"}
            """)
        #expect(sample.download == nil)
        sample.applyPlan(try monthly("android"))
        sample.applyLive(try decode(.rates, #"{"realtime_rx_thrpt":0,"daily_data":7,"cpu_temp":88}"#))
        #expect(sample.today == nil)
        #expect(sample.cpuTemperature == 47.88)
        #expect(sample.limit == .monthly(100))
        #expect(F50Metric.uptime.value(in: sample, locale: en) == "1d 1h")
        #expect(F50Metric.cpuTemperature.value(in: sample, locale: zh) == "47.88°C")
        #expect(F50Metric.cpuUsage.value(in: sample, locale: en) == "9.4%")
        #expect(F50Metric.memoryUsage.value(in: sample, locale: en) == "62.2%")
        #expect(F50Metric.storageAvailable.value(in: sample, locale: en) == "1 GB")
        #expect(F50Metric.storageUsed.value(in: sample, locale: en) == "3 GB")
        #expect(F50Metric.storageTotal.value(in: sample, locale: en) == "4 GB")
        #expect(F50Metric.storagePercent.value(in: sample, locale: en) == "75%")
        let degrees = try decode(.usage, #"{"cpu_temp":"45.5","boot_time":"0"}"#)
        #expect(F50Metric.cpuTemperature.value(in: degrees, locale: en) == "45.5°C")
        #expect(F50Metric.uptime.value(in: degrees, locale: zh) == "0秒")
    }

    @Test func liveCountersNetworkAndRadioUseTheirOwnUnits() throws {
        var sample = F50Readings(today: 11)
        sample.applyLive(try decode(.rates, """
            {"realtime_rx_thrpt":1024,"realtime_tx_thrpt":"0",
             "realtime_rx_bytes":"768","realtime_tx_bytes":256,"realtime_time":"3665","monthly_time":90000,
             "wifi_access_sta_num":"3","network_type":"5G SA","network_provider":" Test Mobile ",
             "Z5g_rsrp":"-107 dBm","lte_rsrp":"","rssi":"3","network_signalbar":"",
             "pdp_type":"IPv4v6","mtu":"1500","Lte_ca_status":"off","ppp_status":"ppp_connected"}
            """))
        let expected: [F50Metric: String] = [
            .download: "1 KB/s", .upload: "0 B/s", .sessionDownload: "768 B", .sessionUpload: "256 B",
            .session: "1 KB", .sessionTime: "1h 1m", .monthTime: "1d 1h", .wifiClients: "3",
            .networkType: "5G SA", .provider: "Test Mobile", .signalBars: "3 bars", .rsrp5G: "-107 dBm",
            .rsrpLTE: "--", .pdpType: "IPv4v6", .mtu: "1500", .carrierAggregation: "Off", .pppStatus: "Connected"
        ]
        for (metric, value) in expected {
            #expect(metric.value(in: sample, locale: en) == value)
        }
        sample.applyLive(try decode(.rates, """
            {"network_type":"LTE","lte_rsrp":-98,"rssi":1,"network_signalbar":"4",
             "Lte_ca_status":"on","ppp_status":"disconnected","wifi_access_sta_num":0}
            """))
        #expect(sample.today == 11)
        #expect(sample.download == nil)
        #expect(F50Metric.session.value(in: sample, locale: en) == "--")
        #expect(F50Metric.wifiClients.value(in: sample, locale: zh) == "0")
        #expect(F50Metric.signalBars.value(in: sample, locale: zh) == "4 格")
        #expect(F50Metric.rsrpLTE.value(in: sample, locale: en) == "-98 dBm")
        #expect(F50Metric.rsrp5G.value(in: sample, locale: en) == "--")
        #expect(F50Metric.carrierAggregation.value(in: sample, locale: zh) == "已聚合")
        #expect(F50Metric.pppStatus.value(in: sample, locale: zh) == "未连接")
    }

    @Test func invalidFieldsDoNotCreateZeroesOrInvalidateOtherMetrics() throws {
        var sample = try decode(.usage, """
            {"daily_data":"0","cpu_temp":"NaN","cpu_usage":-1,"mem_usage":100.1,
             "internal_used_storage":"0","internal_total_storage":0,"billing_cycle_start":"2026-02-30"}
            """)
        sample.applyLive(try decode(.rates, """
            {"network_provider":"  ","rssi":-80,"network_signalbar":"6","Z5g_rsrp":"0","lte_rsrp":-1,
             "mtu":0,"realtime_rx_bytes":"18446744073709551615","realtime_tx_bytes":1}
            """))
        #expect(sample.today == 0)
        let missing: [F50Metric] = [
            .cpuTemperature, .cpuUsage, .memoryUsage, .storagePercent, .cycleStart, .provider,
            .signalBars, .rsrp5G, .rsrpLTE, .mtu, .session
        ]
        for metric in missing {
            #expect(metric.value(in: sample, locale: en) == "--")
        }
        #expect(throws: F50Error.unexpectedResponse) {
            try decode(.usage, #"{"cpu_usage":"Infinity","mem_usage":false,"daily_data":"-1"}"#)
        }
        #expect(throws: F50Error.unexpectedResponse) {
            try decode(.rates, #"{"network_type":"null","network_signalbar":"","rssi":-1}"#)
        }
    }

    @Test func radioFieldsRespectUnitsAndDoNotTreatBarsAsPower() throws {
        var sample = try decode(.ratesWithSignalDetails, """
            {"network_type":"5G","network_signalbar":"","rssi":"5","Z5g_rsrp":"-85","nr_rsrp":"-86",
             "nr_rsrq":"-6.5 dB","Nr_snr":"-1","Nr_signal_strength":"-85dBm",
             "Nr_bands":"41","Nr_fcn":"504990","monthly_rx_bytes":3,"monthly_tx_bytes":7,"realtime_rx_thrpt":"7"}
            """)
        for (metric, value) in [(F50Metric.signalBars, "5 格"), (.rsrp5G, "-86 dBm"), (.rsrq5G, "-6.5 dB"),
                                (.snr5G, "-1 dB"), (.strength5G, "-85 dBm"), (.band5G, "n41"),
                                (.channel5G, "504990"), (.rssi, "--")] {
            #expect(metric.value(in: sample, locale: zh) == value)
        }
        sample.applySignal(try decode(.signalDetails, """
            {"network_type":"LTE","lte_rsrp":-99,"lte_rsrq":"-10 dB","lte_sinr":0,"rssi":-76,
             "network_signalbar":"3","monthly_rx_bytes":500,"realtime_rx_thrpt":"1"}
            """))
        #expect(sample.download == 7 && sample.month == 10)
        #expect(F50Metric.rsrp5G.value(in: sample, locale: en) == "--")
        #expect(F50Metric.rsrqLTE.value(in: sample, locale: en) == "-10 dB")
        #expect(F50Metric.sinrLTE.value(in: sample, locale: en) == "0 dB")
        #expect(F50Metric.rssi.value(in: sample, locale: en) == "-76 dBm")
        #expect(F50Metric.signalBars.value(in: sample, locale: en) == "3 bars")
        let invalid = try decode(.signalDetails, """
            {"network_type":"5G","rssi":6,"network_rssi":"5","Z5g_rsrp":"0","nr_rsrp":"-92 dB",
             "nr_rsrq":"-2 dBm","Nr_snr":"nan","Nr_signal_strength":-999,"Nr_fcn":"-1","Nr_bands":"n9999"}
            """)
        for metric in F50Metric.allCases where metric.group == .signal {
            #expect(metric.value(in: invalid, locale: zh) == "--")
        }
        #expect(throws: F50Error.unexpectedResponse) { try decode(.signal, #"{"realtime_rx_thrpt":12}"#) }
    }

    @MainActor @Test func headerRespectsCurrentRadioAndDoesNotGuessMissingPower() throws {
        func label(_ json: String, _ locale: Locale) throws -> String {
            F50HeaderPreference.signal.value(in: try decode(.signal, json), locale: locale)
        }
        #expect(try label(#"{"network_type":"5G NSA","Z5g_rsrp":"-91","lte_rsrp":-97}"#, zh) == "5G -91 dBm")
        #expect(try label(#"{"network_type":"4G","Z5g_rsrp":"-91","lte_rsrp":-97}"#, en) == "LTE -97 dBm")
        #expect(try label(#"{"network_type":"LTE","Z5g_rsrp":-85,"rssi":2}"#, zh) == "LTE 2 格")
        #expect(try label(#"{"network_type":"5G","rssi":"1"}"#, en) == "5G 1 bar")
        #expect(try label(#"{"rssi":"0"}"#, zh) == "信号强度 0 格")
        #expect(try label(#"{"nr_rsrp":"-100.5dBm"}"#, zh) == "5G -100.5 dBm")
        #expect(F50HeaderPreference.signal.value(in: F50Readings(), locale: en) == "Signal --")
    }

    @Test func headerFormatsRealMeasurementsAndDoesNotAssumeMissingValuesAreZero() throws {
        var data = F50Readings(today: 1024, month: 4096, limit: .daily(4096))
        data.cpuTemperature = 45.5
        data.applyLive(try decode(.ratesWithSignalDetails, """
            {"network_type":"5G NSA","Nr_bands":"n41","Nr_snr":13,"nr_rsrp":-87,
             "realtime_rx_thrpt":1048576,"realtime_tx_thrpt":2048,"wifi_access_sta_num":4}
            """))
        let expected: [F50HeaderPreference: String] = [
            .remaining: "剩余流量 3 KB", .remainingPercent: "剩余比例 75%", .today: "今日 1 KB", .month: "本月 4 KB",
            .speed: "↓1MB/s  ↑2KB/s", .signal: "5G -87 dBm", .noiseRatio: "5G SNR 13 dB", .network: "5G n41",
            .wifiClients: "连接设备 4", .cpuTemperature: "CPU 温度 45.5°C", .hidden: ""
        ]
        for choice in F50HeaderPreference.allCases {
            #expect(choice.value(in: data, locale: zh) == expected[choice])
            let emptyValue = choice.value(in: F50Readings(), locale: en)
            #expect(choice == .hidden ? emptyValue.isEmpty : emptyValue.contains("--"))
        }
        #expect(F50HeaderPreference.hidden.title(locale: zh) == "不显示")
        #expect(F50HeaderPreference.hidden.title(locale: en) == "None")
        #expect(F50HeaderPreference.allCases.filter(\.showsBars) == [.signal, .noiseRatio, .network, .hidden])
        data.applyLive(try decode(.ratesWithSignalDetails, """
            {"network_type":"LTE","Lte_ca_status":"on","Nr_bands":"n41","lte_sinr":0,"realtime_rx_thrpt":0}
            """))
        #expect(F50HeaderPreference.speed.value(in: data, locale: en) == "↓0B/s  ↑--")
        #expect(F50HeaderPreference.network.value(in: data, locale: en) == "LTE+")
        #expect(F50HeaderPreference.noiseRatio.value(in: data, locale: en) == "LTE SINR 0 dB")
        data.limit = .unset
        #expect(F50HeaderPreference.remainingPercent.value(in: data, locale: en) == "No limit")
    }

    @MainActor @Test func headersRequestOnlyRelevantDataEvenWhenCollapsed() {
        for header in F50HeaderPreference.allCases {
            let demand = F50Monitor.Demand(header: header, metrics: [])
            let live: F50Client.Endpoint? = switch header {
            case .signal, .hidden: .signal
            case .noiseRatio, .network: .signalDetails
            case .wifiClients, .speed: .rates
            default: nil
            }
            #expect(demand.live == live)
            #expect(demand.usage == (live == nil))
            #expect(demand.month == (header == .month))
        }
        let combined = F50Monitor.Demand(header: .speed, metrics: [.noiseRatio, .month])
        #expect(combined.live == .ratesWithSignalDetails && combined.month && combined.usage)
        let barsAndDetails = F50Monitor.Demand(header: .hidden, metrics: [.download, .snr5G])
        #expect(barsAndDetails.live == .ratesWithSignalDetails && !barsAndDetails.usage)
    }

    @Test func signalOnlyCommandsExcludeCountersAndDetailsAreOptIn() throws {
        let client = F50Client(password: "fixture-only")
        func fields(_ endpoint: F50Client.Endpoint) throws -> Set<String> {
            let url = try #require(client.request(endpoint).url)
            let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            let command = try #require(items.first { $0.name == "cmd" }?.value)
            return Set(command.split(separator: ",").map(String.init))
        }
        let header = try fields(.signal)
        #expect(header == ["network_type", "network_signalbar", "rssi", "Z5g_rsrp", "lte_rsrp", "Lte_ca_status"])
        let details = try fields(.signalDetails)
        #expect(details.subtracting(header) == ["network_information", "lte_rsrq", "lte_snr", "lte_sinr", "network_rssi", "lte_rssi"])
        #expect(try fields(.ratesWithSignalDetails) == fields(.rates).union(details))
    }

    @MainActor @Test func automaticSignalUsesServingRadioWithHonestLabelsAndNoDuplicateRows() throws {
        let nr = try decode(.signalDetails, """
            {"network_type":"5G","nr_rsrp":-86,"nr_rsrq":-7,"Nr_snr":"13","lte_sinr":"-2",
             "neighbor_cell_info":[{"sinr":40}]}
            """)
        let rows = F50PanelRow.detailRows([.currentRSRP,.currentRSRQ,.noiseRatio,.rsrp5G,.rsrq5G,.snr5G],
                                         data: nr, locale: zh)
        #expect(rows.map(\.name.rawValue) == ["5G RSRP", "5G RSRQ", "5G SNR"])
        #expect(rows.map(\.value) == ["-86 dBm", "-7 dB", "13 dB"])
        for (json, label, value) in [
            (#"{"network_type":"LTE","lte_sinr":0,"lte_snr":20,"Nr_snr":11}"#, "LTE SINR", "0 dB"),
            (#"{"network_type":"4G","lte_snr":-1,"Nr_snr":22}"#, "LTE SNR", "-1 dB"),
            (#"{"network_type":"NR","Nr_sinr":14.5,"Nr_snr":10}"#, "5G SINR", "14.5 dB"),
            (#"{"network_type":"5G","lte_sinr":17,"neighbor_cell_info":[{"sinr":50}]}"#, "5G SNR", "--")
        ] {
            let sample = try decode(.signalDetails, json)
            #expect(F50Metric.noiseRatio.panelTitle(in: sample, locale: en) == label)
            #expect(F50Metric.noiseRatio.value(in: sample, locale: zh) == value)
        }
        let demand = F50Monitor.Demand(header: .signal, metrics: [.noiseRatio])
        #expect(demand.live == .signalDetails && !demand.usage)
    }

    @Test func requestOnlyIncludesApprovedReadings() throws {
        let client = F50Client(password: "fixture-only")
        let request = try client.request(.rates)
        let url = try #require(request.url)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.map(\.name) == ["multi_data", "isTest", "cmd", "_"])
        let command = try #require(items.first { $0.name == "cmd" }?.value)
        let allowed: Set<String> = [
            "realtime_rx_thrpt", "realtime_tx_thrpt", "monthly_rx_bytes", "monthly_tx_bytes",
            "realtime_rx_bytes", "realtime_tx_bytes", "realtime_time", "monthly_time",
            "wifi_access_sta_num", "network_type", "network_provider", "Z5g_rsrp", "lte_rsrp",
            "rssi", "network_signalbar", "pdp_type", "mtu", "Lte_ca_status", "ppp_status"
        ]
        let fields = command.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        #expect(Set(fields) == allowed)
        #expect(fields.count == allowed.count)
        #expect(try client.request(.usage).url?.query == nil)
        #expect(try client.request(.limit).url?.query == nil)
    }
}
