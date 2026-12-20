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
        AppLog.info("听歌足迹", "网易报告 type=\(type) code=\(jsonInt(obj, "code")) 周期秒=\(report.periodSeconds.map(String.init) ?? "无") 夜猫子=\(report.nightRatio.map { String(format: "%.3f", $0) } ?? "无") 每日条数=\(report.daily.count) 键=\(report.rawKeys)")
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
        return out
    }
}
