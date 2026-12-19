import Foundation
import UIKit

/// 应用内日志（用户 2026-12-12 定：做个日志加到软件里面，酷狗一播放
/// 还崩，要靠日志定位崩溃前最后一步）。
///
/// - 持久化到 Library/Logs/colder.log，重启/崩溃后还在；
/// - 每条带时间戳、级别、分类；同步落盘（写完 synchronizeFile），
///   崩溃时最后几行不丢在内存里；
/// - 超过 1MB 滚动截断，只留最后约 512KB；
/// - 未捕获异常 + 常见致命信号写 breadcrumb 再放行，不吞崩溃；
/// - 启动标版本/build；上次没正常退出标“上次疑似崩溃”；
/// - 绝不记凭证值：消息统一过 scrub，URL 只记域名+路径首段，参数不记。
enum AppLog {
    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    private static let lock = NSLock()
    private static var started = false
    private static var handle: FileHandle?
    private static var bytesWritten: UInt64 = 0
    private static let maxBytes: UInt64 = 1_048_576
    private static let keepBytes: UInt64 = 524_288

    static var logDirectory: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Logs", isDirectory: true)
    }

    static var logFileURL: URL {
        logDirectory.appendingPathComponent("colder.log")
    }

    private static var runningMarkerURL: URL {
        logDirectory.appendingPathComponent(".running")
    }

    // MARK: - 启动 / 崩溃捕获

    static func start() {
        lock.lock()
        if started { lock.unlock(); return }
        started = true
        lock.unlock()

        let fm = FileManager.default
        try? fm.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: logFileURL.path) {
            fm.createFile(atPath: logFileURL.path, contents: nil)
        }
        // 信号 breadcrumb 用的裸 fd：预先打开，handler 里只 write()。
        AppLogSignalFD = open(logFileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)

        // 运行标记存 版本|build|状态。旧版只存 "1"，更新覆盖安装 /
        // 后台被系统回收 / 手动划掉都会误报“疑似崩溃”（2026-12-13
        // 日志三次：两次是装新版覆盖、一次后台暂停后被回收，均无
        // signal/异常行）。新口径：旧标记无版本=更新覆盖不判崩溃；
        // 版本不同=更新覆盖；上次停在后台=系统回收/手动划掉；
        // 同版本且停在前台无正常退出，才标疑似崩溃。
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let previous = (try? String(contentsOf: runningMarkerURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        writeRunningMarker(version: version, build: build, state: "foreground")

        installCrashHandlers()

        let ios = UIDevice.current.systemVersion
        info("启动", "colder \(version) (build \(build)) iOS \(ios) 启动")
        if let previous, !previous.isEmpty {
            let parts = previous.split(separator: "|").map(String.init)
            if parts.count < 3 {
                info("启动", "上次为旧版运行标记（更新覆盖安装），不判崩溃")
            } else if parts[0] != version || parts[1] != build {
                info("启动", "上次为 \(parts[0]) (build \(parts[1]))，本次更新覆盖启动，不判崩溃")
            } else if parts[2] == "background" {
                info("启动", "上次停在后台退出（系统回收/手动划掉），不判崩溃")
            } else {
                warn("启动", "上次疑似崩溃（同版本前台运行无正常退出标记），崩溃前最后日志就在本行上方")
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in
            AppLog.writeRunningMarker(version: version, build: build, state: "background")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in
            AppLog.writeRunningMarker(version: version, build: build, state: "foreground")
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.willTerminateNotification, object: nil, queue: nil
        ) { _ in
            AppLog.info("启动", "App 正常退出")
            try? FileManager.default.removeItem(at: AppLog.runningMarkerURL)
        }
    }

    private static func writeRunningMarker(version: String, build: String, state: String) {
        try? Data("\(version)|\(build)|\(state)".utf8)
            .write(to: runningMarkerURL, options: .atomic)
    }

    private static var previousExceptionHandler: NSUncaughtExceptionHandler?

    private static func installCrashHandlers() {
        previousExceptionHandler = NSGetUncaughtExceptionHandler()
        NSSetUncaughtExceptionHandler { exception in
            let stack = exception.callStackSymbols.prefix(30).joined(separator: "\n")
            AppLog.error("崩溃", "未捕获异常 \(exception.name.rawValue)：\(exception.reason ?? "无原因")\n\(stack)")
            AppLog.previousExceptionHandler?(exception)
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGTRAP] {
            signal(sig) { s in
                // async-signal-safe：只 write 预打开的 fd，不分配、不加锁。
                let fd = AppLogSignalFD
                if fd >= 0 {
                    var buf: [UInt8] = Array("\n[CRASH] 收到致命信号 signal=".utf8)
                    var n = Int(s)
                    var digits: [UInt8] = []
                    if n == 0 { digits = [48] }
                    while n > 0 { digits.insert(UInt8(48 + n % 10), at: 0); n /= 10 }
                    buf.append(contentsOf: digits)
                    buf.append(contentsOf: Array("，进程即将终止；崩溃前最后一步见上一行日志\n".utf8))
                    buf.withUnsafeBufferPointer { ptr in
                        if let base = ptr.baseAddress {
                            _ = Darwin.write(fd, base, ptr.count)
                        }
                    }
                    fsync(fd)
                }
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    // MARK: - 写日志

    static func debug(_ category: String, _ message: String) { write(.debug, category, message) }
    static func info(_ category: String, _ message: String) { write(.info, category, message) }
    static func warn(_ category: String, _ message: String) { write(.warn, category, message) }
    static func error(_ category: String, _ message: String) { write(.error, category, message) }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func write(_ level: Level, _ category: String, _ message: String) {
        if !started { start() }
        let clean = scrub(message)
        // 阻塞锁串行写：旧 try-lock 裸 fd 直写与 truncate 关 fd 竞态，
        // 并发高峰（取链+歌词+会员同打日志）疑似 SIGTRAP 面之一
        // （2026-12-12 日志定位）。信号 handler 仍走预打开 fd，不受影响。
        lock.lock()
        defer { lock.unlock() }
        let line = "[\(stampFormatter.string(from: Date()))] [\(level.rawValue)] [\(category)] \(clean)\n"
        let data = Data(line.utf8)
        if handle == nil {
            handle = try? FileHandle(forWritingTo: logFileURL)
            _ = try? handle?.seekToEnd()
            bytesWritten = (try? handle?.offset()) ?? 0
        }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            bytesWritten += UInt64(data.count)
        } catch {
            return
        }
        if bytesWritten > maxBytes {
            truncateLocked()
        }
    }

    /// 滚动截断：只留最后 keepBytes，截断点对齐到行首。
    private static func truncateLocked() {
        guard let data = try? Data(contentsOf: logFileURL), data.count > Int(keepBytes) else { return }
        var tail = data.suffix(Int(keepBytes))
        if let nl = tail.firstIndex(of: 0x0A) {
            tail = tail[tail.index(after: nl)...]
        }
        let header = Data("[日志已滚动截断，只保留最近部分]\n".utf8)
        try? handle?.close()
        handle = nil
        try? (header + tail).write(to: logFileURL, options: .atomic)
        if AppLogSignalFD >= 0 { close(AppLogSignalFD) }
        AppLogSignalFD = open(logFileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        bytesWritten = UInt64(header.count + tail.count)
    }

    // MARK: - 读 / 清空 / 导出

    static func readAll() -> String {
        lock.lock()
        defer { lock.unlock() }
        return (try? String(contentsOf: logFileURL, encoding: .utf8)) ?? ""
    }

    static func clear() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
        try? Data().write(to: logFileURL, options: .atomic)
        if AppLogSignalFD >= 0 { close(AppLogSignalFD) }
        AppLogSignalFD = open(logFileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        bytesWritten = 0
    }

    /// 导出副本（带时间戳文件名），给系统分享面板用。
    static func exportFileURL() -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("colder-log-\(f.string(from: Date())).log")
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.copyItem(at: logFileURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    static var fileSize: Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: logFileURL.path)
        return (attrs?[.size] as? Int) ?? 0
    }

    // MARK: - 脱敏

    /// URL 只留 scheme+host+路径首段（+扩展名），参数一律不记
    /// （2026-12-19 日志：完整音频直链路径带签名段全进了日志）。
    /// 本地文件只留文件名，不记容器路径。
    static func safeURL(_ url: URL) -> String {
        if url.isFileURL { return "file://…/\(url.lastPathComponent)" }
        let scheme = url.scheme ?? "?"
        let host = url.host ?? "?"
        let segments = url.path.split(separator: "/").map(String.init)
        guard let first = segments.first else { return "\(scheme)://\(host)" }
        var out = "\(scheme)://\(host)/\(first)"
        if segments.count > 1 {
            out += "/…"
            let ext = url.pathExtension
            if !ext.isEmpty, ext.count <= 5 { out += ".\(ext)" }
        }
        return out
    }

    static func safeURLString(_ s: String) -> String {
        if let url = URL(string: s) { return safeURL(url) }
        return "(非法URL，长度\(s.count))"
    }

    private static let scrubPatterns: [NSRegularExpression] = {
        let keys = "MUSIC_U|musickey|music_key|token|access_token|refresh_token|cookie|password|passwd|authorization|secret|session|uin|qqmusic_key|qm_keyst|psrf_qqopenid|psrf_qqaccess_token|p_skey|skey|dfid|mid|guid|openid|unionid"
        let pats = [
            "(?i)\\b(\(keys))\\s*[:=]\\s*[^\\s;,&\"']+",
            "(?i)\\b(Bearer)\\s+[^\\s\"']+",
        ]
        return pats.compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    /// 抹掉消息里疑似凭证的值（key=value / key: value / Bearer xxx），
    /// 并把消息里任何完整 URL 收缩成 safeURL 形态（LX 脚本
    /// console.log 会把带签名路径的直链整条打进日志）。
    static func scrub(_ s: String) -> String {
        var out = s
        for re in scrubPatterns {
            out = re.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out),
                withTemplate: "$1=***")
        }
        if let re = try? NSRegularExpression(
            pattern: #"(?:https?|file)://[^\s\"']+"#) {
            let matches = re.matches(in: out, range: NSRange(out.startIndex..., in: out))
            for m in matches.reversed() {
                guard let r = Range(m.range, in: out) else { continue }
                var raw = String(out[r])
                // 句尾标点不属于 URL，保留在收缩结果之后。
                var suffix = ""
                while let last = raw.last, "，。；、）)".contains(last) {
                    suffix = String(last) + suffix
                    raw.removeLast()
                }
                let masked = URL(string: raw).map { safeURL($0) } ?? "(URL已打码)"
                out.replaceSubrange(r, with: masked + suffix)
            }
        }
        return out
    }
}

/// 信号 handler 用的裸 fd（全局，handler 是 C 函数不能捕获）。
private var AppLogSignalFD: Int32 = -1

/// 取消判定统一口径：切歌/离页取消不是失败，各处 catch 先问它，
/// 是取消就降 DEBUG 静默收尾，不记 WARN/ERROR、不计源失败。
func isCancellationError(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if (error as? URLError)?.code == .cancelled { return true }
    let ns = error as NSError
    return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
}
