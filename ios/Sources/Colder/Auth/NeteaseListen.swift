import Foundation

/// 网易云村听歌足迹取数（照官方接口族，2026-12-20 查）：
///   总时长  eapi POST /api/content/activity/listen/data/total
///   周/月/年 eapi POST /api/content/activity/listen/data/report {type: week/month/year}
///   实时    /api/content/activity/listen/data/realtime/report {type}
/// 回包字段名以真机日志为准：解析时递归找时长/夜猫子相关字段，
/// 键名与数值记日志（不记凭证），找不到如实回 nil 不编。
enum NeteaseListen {
    struct Report {
        var totalSeconds: Int?
        var periodSeconds: Int?
        var nightRatio: Double?
        /// 每日秒数（日期串 -> 秒），报告里有每日明细才有。
        var daily: [String: Int] = [:]
        var rawKeys: String = ""
        /// 官方曲风/年代/语言占比（名称, 百分比0-100；无百分比为 -1）
        var styles: [(String, Double)] = []
        var ages: [(String, Double)] = []
        var languages: [(String, Double)] = []
        var achievementTitle: String = ""
    }

    static func fetchTotal() async -> Int? {
        guard let obj = await eapi("/content/activity/listen/data/total", [:]) else { return nil }
        let sec = findSeconds(obj, preferred: ["totalDuration", "totalListenTime", "totalTime",
                                               "listenDuration", "duration", "total"])
        AppLog.info("听歌足迹", "网易总时长接口 code=\(jsonInt(obj, "code")) 解析秒=\(sec.map(String.init) ?? "无") 键=\(keys(of: obj))")
        return sec
    }

    static func fetchReport(type: String) async -> Report {
        var report = Report()
        guard let obj = await eapi("/content/activity/listen/data/report", ["type": type]) else {
            return report
        }
        report.rawKeys = keys(of: obj)
        report.periodSeconds = findSeconds(obj, preferred: ["duration", "listenDuration",
                                                            "totalDuration", "listenTime", "totalTime"])
        report.nightRatio = findRatio(obj)
        report.daily = findDaily(obj)
        let data = jsonDict(obj["data"])
        let dist = jsonDict(data["listenTimeDistributionBlock"])
        report.achievementTitle = jsonStr(dist, "achievementTitle")
        if report.nightRatio == nil { report.nightRatio = nightFromBlocks(data) }
        report.styles = blockPercents(jsonDict(data["topStyleBlock"]),
                                     nameKeys: ["genreName", "styleName", "name", "title"])
        report.ages = blockPercents(jsonDict(data["topAgeBlock"]),
                                    nameKeys: ["age", "ageName", "name", "title", "text"])
        report.languages = blockPercents(jsonDict(data["topLanguageBlock"]),
                                         nameKeys: ["languageName", "language", "name", "title"])
        AppLog.info("听歌足迹", "网易报告 type=\(type) code=\(jsonInt(obj, "code")) 周期秒=\(report.periodSeconds.map(String.init) ?? "无") 夜猫子=\(report.nightRatio.map { String(format: "%.3f", $0) } ?? "无") 每日条数=\(report.daily.count) 称号=\(report.achievementTitle) 曲风=\(report.styles.count) 年代=\(report.ages.count) 语言=\(report.languages.count) 键=\(report.rawKeys)")
        return report
    }

    // MARK: eapi（与 NeteaseAuth 同口径：AES-ECB + PC UA + 设备 cookie）

    private static func eapi(_ path: String, _ payload: [String: Any]) async -> [String: Any]? {
        guard let cred: NeteaseAuth.Credential =
                ColderKeychain.load(NeteaseAuth.Credential.self, for: .netease),
              !(cred.cookies["MUSIC_U"] ?? "").isEmpty else { return nil }
        let csrf = cred.cookies["__csrf"] ?? ""
        guard let params = NetEaseCrypto.eapi(apiPath: "/api" + path, object: payload, csrf: csrf),
              let url = URL(string: "https://music.163.com/eapi" + path) else { return nil }
        var jar = NeteaseAuth.deviceCookies()
        for (k, v) in cred.cookies { jar[k] = v }
        let headers = [
            "Content-Type": "application/x-www-form-urlencoded",
            "Referer": "https://music.163.com",
            "Origin": "https://music.163.com",
            "User-Agent": NeteaseAuth.desktopUA,
            "Cookie": AuthHTTP.cookieHeader(jar),
        ]
        return try? await AuthHTTP.json(url: url, method: "POST", headers: headers,
                                        body: AuthHTTP.formBody([("params", params)])).obj
    }

    // MARK: 通用字段查找（字段名未实测，递归找并记日志核对）

    private static func keys(of obj: [String: Any]) -> String {
        var out: [String] = []
        func walk(_ d: [String: Any], _ prefix: String, _ depth: Int) {
            guard depth < 3 else { return }
            for k in d.keys.sorted() {
                out.append(prefix + k)
                if let sub = d[k] as? [String: Any] { walk(sub, prefix + k + ".", depth + 1) }
                if let arr = d[k] as? [[String: Any]], let first = arr.first {
                    walk(first, prefix + k + "[].", depth + 1)
                }
            }
        }
        walk(obj, "", 0)
        return out.prefix(60).joined(separator: ",")
    }

    /// 找时长秒数：优先键名精确命中；键名含 minute 按分钟换算，
    /// 含 hour 按小时；纯 duration/time 字段数值过大（>10万）按秒、
    /// 否则按分钟（足迹总时长量级为千小时，分钟数即十万级）。
    private static func findSeconds(_ obj: [String: Any], preferred: [String]) -> Int? {
        var found: [(key: String, value: Double)] = []
        func walk(_ d: [String: Any]) {
            for (k, v) in d {
                if let n = v as? NSNumber { found.append((k, n.doubleValue)) }
                if let sub = v as? [String: Any] { walk(sub) }
            }
        }
        walk(obj)
        for name in preferred {
            if let hit = found.first(where: { $0.key == name && $0.value > 0 }) {
                return convert(key: hit.key, value: hit.value)
            }
        }
        let candidates = found.filter {
            let k = $0.key.lowercased()
            return $0.value > 0 && (k.contains("duration") || k.contains("listentime")
                                    || k.contains("playtime") || k.contains("totaltime"))
        }
        guard let best = candidates.max(by: { $0.value < $1.value }) else { return nil }
        return convert(key: best.key, value: best.value)
    }

    private static func convert(key: String, value: Double) -> Int {
        let k = key.lowercased()
        if k.contains("minute") || k.hasSuffix("min") { return Int(value * 60) }
        if k.contains("hour") { return Int(value * 3600) }
        if k.contains("second") || k.hasSuffix("sec") { return Int(value) }
        // 无单位：足迹时长官方多以分钟计；数值 < 200000 按分钟，
        // 更大按秒（2679小时=160740分 / 9644400秒，两档可分）。
        return value < 200_000 ? Int(value * 60) : Int(value)
    }

    private static func findRatio(_ obj: [String: Any]) -> Double? {
        var result: Double?
        func walk(_ d: [String: Any]) {
            for (k, v) in d {
                let lk = k.lowercased()
                if let n = v as? NSNumber,
                   lk.contains("night") && (lk.contains("ratio") || lk.contains("percent") || lk.contains("rate")) {
                    result = n.doubleValue > 1 ? n.doubleValue / 100 : n.doubleValue
                }
                if let sub = v as? [String: Any] { walk(sub) }
            }
        }
        walk(obj)
        return result
    }

    /// 每日明细：数组元素含 date/day + duration/time 字段时提取。
    private static func findDaily(_ obj: [String: Any]) -> [String: Int] {
        var out: [String: Int] = [:]
        func walk(_ any: Any) {
            if let arr = any as? [[String: Any]] {
                for item in arr {
                    let date = jsonStr(item, "date", "day", "statDate", "time")
                    if date.count >= 8, let sec = findSeconds(item, preferred: ["duration", "listenDuration", "listenTime", "time"]) {
                        out[String(date.prefix(10))] = sec
                    }
                    walk(item)
                }
            } else if let d = any as? [String: Any] {
                for v in d.values { walk(v) }
            }
        }
        walk(obj)
        // durationDetails 可能是纯数字数组（按周期起始日顺序）
        if out.isEmpty {
            let data = jsonDict(obj["data"])
            let dist = jsonDict(data["listenTimeDistributionBlock"])
            if let arr = dist["durationDetails"] as? [Any] {
                let startMs = (data["startTime"] as? NSNumber)?.doubleValue ?? 0
                if startMs > 0 {
                    let start = Date(timeIntervalSince1970: startMs > 1e12 ? startMs / 1000 : startMs)
                    let cal = Calendar.current
                    for (i, item) in arr.enumerated() {
                        var sec: Int?
                        if let n = item as? NSNumber { sec = convert(key: "duration", value: n.doubleValue) }
                        else if let d = item as? [String: Any] {
                            sec = findSeconds(d, preferred: ["duration", "playDuration", "listenDuration", "value"])
                        }
                        if let sec, let day = cal.date(byAdding: .day, value: i, to: start) {
                            out[ListeningSyncStore.dayString(day)] = sec
                        }
                    }
                }
            }
        }
        return out
    }

    /// 夜猫子占比：时段分布 circleTimePeriodDurations 里夜间时段
    /// 时长/总时长；或 block 文案里「xx%时间晚上听歌」。
    private static func nightFromBlocks(_ data: [String: Any]) -> Double? {
        var texts: [String] = []
        func collect(_ any: Any) {
            if let d = any as? [String: Any] { for v in d.values { collect(v) } }
            else if let a = any as? [Any] { for v in a { collect(v) } }
            else if let t = any as? String { texts.append(t) }
        }
        collect(jsonDict(data["listenTimeDistributionBlock"]))
        collect(jsonDict(data["listenTimeBlock"]))
        for t in texts where t.contains("晚上") || t.contains("夜") {
            if let r = t.range(of: #"([0-9]+(?:\.[0-9]+)?)\s*%"#, options: .regularExpression),
               let v = Double(t[r].dropLast().trimmingCharacters(in: .whitespaces)) {
                return v / 100
            }
        }
        // circleTimePeriodDurations: [{period/timePeriod, duration}] 或字典
        let circle = jsonDict(data["listenTimeBlock"])["circleTimePeriodDurations"]
        var night = 0.0, total = 0.0
        func scan(_ any: Any, _ keyHint: String) {
            if let d = any as? [String: Any] {
                let label = jsonStr(d, "period", "timePeriod", "name", "title", "type") + keyHint
                let dur = findSeconds(d, preferred: ["duration", "playDuration", "listenDuration"]).map(Double.init) ?? 0
                if dur > 0 {
                    total += dur
                    let l = label.lowercased()
                    if label.contains("夜") || label.contains("晚") || l.contains("night") { night += dur }
                }
                for (k, v) in d where !(v is NSNumber) { scan(v, k) }
            } else if let a = any as? [Any] {
                for v in a { scan(v, keyHint) }
            }
        }
        if let circle { scan(circle, "") }
        if total > 0, night > 0 { return night / total }
        return nil
    }

    /// top*Block 占比：递归找含名称字段的条目，百分比取
    /// percent/ratio/rate/proportion 字段或文案里的 xx%。
    private static func blockPercents(_ block: [String: Any],
                                      nameKeys: [String]) -> [(String, Double)] {
        var out: [(String, Double)] = []
        var seen = Set<String>()
        func percent(in d: [String: Any]) -> Double {
            for k in ["percent", "percentage", "ratio", "rate", "proportion", "share"] {
                if let n = d[k] as? NSNumber {
                    return n.doubleValue <= 1 ? n.doubleValue * 100 : n.doubleValue
                }
            }
            for v in d.values {
                if let t = v as? String,
                   let r = t.range(of: #"([0-9]+(?:\.[0-9]+)?)\s*%"#, options: .regularExpression),
                   let n = Double(t[r].dropLast().trimmingCharacters(in: .whitespaces)) {
                    return n
                }
            }
            return -1
        }
        func walk(_ any: Any) {
            if let d = any as? [String: Any] {
                let name = jsonStr(d, nameKeys[0], nameKeys.count > 1 ? nameKeys[1] : nameKeys[0],
                                   nameKeys.count > 2 ? nameKeys[2] : nameKeys[0],
                                   nameKeys.count > 3 ? nameKeys[3] : nameKeys[0],
                                   nameKeys.count > 4 ? nameKeys[4] : nameKeys[0])
                let pct = percent(in: d)
                if !name.isEmpty, pct >= 0, !seen.contains(name),
                   !name.contains("%"), name.count <= 20 {
                    seen.insert(name)
                    out.append((name, pct))
                }
                for v in d.values { walk(v) }
            } else if let a = any as? [Any] {
                for v in a { walk(v) }
            }
        }
        walk(block)
        return Array(out.sorted { $0.1 > $1.1 }.prefix(5))
    }
}
