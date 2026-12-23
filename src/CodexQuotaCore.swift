import AppKit
import Foundation

func dlog(_ s: String) {
    FileHandle.standardError.write(Data("[CQ] \(s)\n".utf8))
}

/// 启动参数：--show-settings（自动化验证用，不进菜单）
let launchShowSettings = CommandLine.arguments.contains("--show-settings")

// MARK: - 数据模型

struct WindowLimit {
    let usedPercent: Double
    let windowMinutes: Int
    let resetsAt: TimeInterval

    // 显示名统一走文件级 windowName()/windowLabel()，此处不再自带一份（避免两套口径）
    var remainingPercent: Double { max(0, min(100, 100 - usedPercent)) }
}

struct Quota {
    let planType: String?
    let primary: WindowLimit?
    let secondary: WindowLimit?
    let capturedAt: Date
}

// MARK: - Codex 本地 JWT（读 ~/.codex/auth.json，纯本地）

private func decodeJWTPayload(_ token: String) -> [String: Any]? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var payload = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while payload.count % 4 != 0 { payload += "=" }
    guard let data = Data(base64Encoded: payload) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func loadCodexAuthTokens() -> [String: Any]? {
    let authURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".codex/auth.json")
    guard let data = try? Data(contentsOf: authURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return obj["tokens"] as? [String: Any]
}

/// 当前登录的 Codex 用户名：优先 id_token.name，回落 email 的 @ 前部分
func codexAccountName() -> String? {
    guard let tokens = loadCodexAuthTokens(),
          let idToken = tokens["id_token"] as? String,
          let claims = decodeJWTPayload(idToken) else { return nil }
    if let name = claims["name"] as? String, !name.trimmingCharacters(in: .whitespaces).isEmpty {
        return name
    }
    if let email = claims["email"] as? String,
       let local = email.split(separator: "@").first, !local.isEmpty {
        return String(local)
    }
    return nil
}

/// 套餐类型（plan_type）的稳定来源：auth.json 的 id_token / access_token JWT 声明
/// `https://api.openai.com/auth` -> `chatgpt_plan_type`。
func codexPlanFromAuth() -> String? {
    guard let tokens = loadCodexAuthTokens() else { return nil }
    for key in ["id_token", "access_token"] {
        guard let tk = tokens[key] as? String,
              let claims = decodeJWTPayload(tk),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let plan = auth["chatgpt_plan_type"] as? String,
              !plan.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        return plan
    }
    return nil
}

/// 订阅到期时间（chatgpt_subscription_active_until，ISO8601 带时区）。
func codexSubEnd() -> Date? {
    let manualOverride = UserDefaults.standard.object(forKey: "codexSubscriptionExpiryOverride") as? Date
    guard let tokens = loadCodexAuthTokens() else { return manualOverride }
    let formatter = ISO8601DateFormatter()
    for key in ["id_token", "access_token"] {
        guard let tk = tokens[key] as? String,
              let claims = decodeJWTPayload(tk),
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let until = auth["chatgpt_subscription_active_until"] as? String,
              let date = formatter.date(from: until) else { continue }
        if let manualOverride, manualOverride > date { return manualOverride }
        return date
    }
    return manualOverride
}

// MARK: - 窗口命名（菜单 / tooltip / 通知 / probe 的唯一来源）

func windowName(minutes: Int) -> String {
    if minutes >= 1440 { return "\(minutes / 1440) 天" }
    if minutes >= 60 { return "\(minutes / 60) 小时" }
    return "\(minutes) 分钟"
}

func windowLabel(_ w: WindowLimit) -> String {
    windowName(minutes: w.windowMinutes) + "窗口"
}

// MARK: - Codex 会话快照解析

func num(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
}

private func windowLimit(_ v: Any?) -> WindowLimit? {
    guard let d = v as? [String: Any],
          let u = num(d["used_percent"]),
          let w = num(d["window_minutes"]),
          let r = num(d["resets_at"]) else { return nil }
    return WindowLimit(usedPercent: u, windowMinutes: Int(w), resetsAt: r)
}

func isValidWindow(_ w: WindowLimit?) -> Bool {
    guard let w else { return false }
    return w.windowMinutes > 0 && w.resetsAt > 0
}

/// - plus/team/enterprise：多窗口套餐，保留双行进度条
/// - pro/prolite/free 等单窗口套餐：只显示有效进度条
func planShowsDualWindows(_ plan: String?) -> Bool {
    guard let plan = plan?.lowercased() else { return false }
    return ["plus", "team", "enterprise"].contains(plan)
}

/// 读文件尾部（默认 512KB），避免整文件读入
private func tailLines(_ url: URL, budget: Int = 1 << 19) -> [String] {
    guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
    defer { try? fh.close() }
    guard let end = try? fh.seekToEnd() else { return [] }
    let offset = UInt64(max(0, Int(end) - budget))
    do { try fh.seek(toOffset: offset) } catch { return [] }
    var data = fh.readDataToEndOfFile()
    if offset > 0 {
        if let nl = data.firstIndex(of: UInt8(ascii: "\n")) {
            data = data.subdata(in: (nl + 1)..<data.count)
        } else {
            return []
        }
    }
    let text = String(decoding: data, as: UTF8.self)
    return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
}

/// 扫最新若干会话日志，取最后一条带 rate_limits 的 token_count 事件
func loadQuota() -> Quota? {
    let fm = FileManager.default
    let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")
    guard let e = fm.enumerator(at: base,
                                includingPropertiesForKeys: [.contentModificationDateKey],
                                options: []) else { return nil }
    var items: [(URL, Date)] = []
    while let u = e.nextObject() as? URL {
        guard u.pathExtension == "jsonl" else { continue }
        let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        items.append((u, d))
    }
    items.sort { $0.1 > $1.1 }

    let budgets = [1 << 19, 1 << 21, 1 << 23]
    let fractionalISO = ISO8601DateFormatter()
    fractionalISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let plainISO = ISO8601DateFormatter()

    for (u, _) in items.prefix(8) {
        for budget in budgets {
            for line in tailLines(u, budget: budget).reversed() {
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let payload = obj["payload"] as? [String: Any],
                      payload["type"] as? String == "token_count",
                      let rl = payload["rate_limits"] as? [String: Any] else { continue }
                let eventTimestamp = (obj["timestamp"] as? String)
                    .flatMap { fractionalISO.date(from: $0) ?? plainISO.date(from: $0) } ?? .distantPast
                return Quota(planType: (rl["plan_type"] as? String) ?? codexPlanFromAuth(),
                             primary: windowLimit(rl["primary"]),
                             secondary: windowLimit(rl["secondary"]),
                             capturedAt: eventTimestamp)
            }
        }
    }
    return nil
}

// MARK: - Codex App-Server 实时客户端

/// 用官方 Codex CLI app-server 的 account/rateLimits/read 获取当前账号额度。
/// 这是一次只读请求；失败时调用方继续保留本地 JSONL 最后快照。
enum CodexAppServerClient {
    enum FetchError: LocalizedError {
        case cliUnavailable
        case serverClosed
        case serverError(String)
        case noRateLimitData

        var errorDescription: String? {
            switch self {
            case .cliUnavailable: return "找不到 Codex CLI（app-server）"
            case .serverClosed: return "Codex app-server 未返回额度数据"
            case .serverError(let message): return "Codex app-server：\(message)"
            case .noRateLimitData: return "Codex app-server 响应中没有有效额度窗口"
            }
        }
    }

    private static func executableURL() -> URL? {
        var candidates = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent("codex") }
        candidates += [
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex")
        ]
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") {
            candidates.append(app.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func fetch() throws -> Quota {
        guard let executable = executableURL() else { throw FetchError.cliUnavailable }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["app-server", "--stdio"]
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        try? inputPipe.fileHandleForReading.close()
        try? outputPipe.fileHandleForWriting.close()

        let input = inputPipe.fileHandleForWriting
        let output = outputPipe.fileHandleForReading
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 45, execute: timeout)
        defer {
            timeout.cancel()
            try? input.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }

        func send(_ message: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed])
            data.append(0x0A)
            try input.write(contentsOf: data)
        }

        var pending = Data()
        func response(id: Int) throws -> [String: Any] {
            while true {
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = Data(pending[..<newline])
                    pending.removeSubrange(...newline)
                    guard !line.isEmpty,
                          let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    guard (message["id"] as? NSNumber)?.intValue == id else { continue }
                    if let error = message["error"] as? [String: Any] {
                        throw FetchError.serverError(error["message"] as? String ?? "请求失败")
                    }
                    return message
                }
                let chunk = output.availableData
                guard !chunk.isEmpty else { throw FetchError.serverClosed }
                pending.append(chunk)
            }
        }

        try send(["method": "initialize", "id": 1,
                  "params": ["clientInfo": ["name": "CodexQuotaProbe", "version": "1.0.0"]]])
        _ = try response(id: 1)
        try send(["method": "initialized", "params": [:]])
        try send(["method": "account/rateLimits/read", "id": 2,
                  "params": ["excludeResetCreditDetails": true]])
        let reply = try response(id: 2)
        guard let result = reply["result"] as? [String: Any] else { throw FetchError.serverClosed }

        let byLimit = result["rateLimitsByLimitId"] as? [String: [String: Any]]
        let limits = byLimit?["codex"] ?? (result["rateLimits"] as? [String: Any]) ?? result
        func liveWindow(_ key: String) -> WindowLimit? {
            guard let value = limits[key] as? [String: Any],
                  let used = num(value["usedPercent"]),
                  let minutes = num(value["windowDurationMins"]),
                  let reset = num(value["resetsAt"]), minutes > 0, reset > 0 else { return nil }
            return WindowLimit(usedPercent: used, windowMinutes: Int(minutes), resetsAt: reset)
        }
        let primary = liveWindow("primary")
        let secondary = liveWindow("secondary")
        guard primary != nil || secondary != nil else { throw FetchError.noRateLimitData }
        return Quota(planType: (limits["planType"] as? String) ?? (result["planType"] as? String) ?? codexPlanFromAuth(),
                     primary: primary, secondary: secondary, capturedAt: Date())
    }
}

// MARK: - 格式化与配色

func pct(_ v: Double) -> String { String(format: "%.0f%%", v) }

func countdown(_ at: TimeInterval) -> String {
    let s = Int(at - Date().timeIntervalSince1970)
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    let time = f.string(from: Date(timeIntervalSince1970: at))
    if s <= 0 { return "已到期" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return String(format: "%d 天 %02d:%02d (%@)", d, h, m, time) }
    return String(format: "%d:%02d (%@)", h, m, time)
}

func countdownCompact(_ at: TimeInterval) -> String {
    let s = Int(at - Date().timeIntervalSince1970)
    if s <= 0 { return "已到期" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60, sec = s % 60
    if d > 0 { return String(format: "%d天 %02d:%02d:%02d", d, h, m, sec) }
    return String(format: "%02d:%02d:%02d", h, m, sec)
}

let batteryOutline = NSColor(name: nil) { appearance in
    let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    return isDark ? NSColor.white.withAlphaComponent(0.45)
                  : NSColor.black.withAlphaComponent(0.22)
}

private enum Tier { case t1, t2, t3, t4 }  // 红 / 黄 / 蓝 / 绿

private func tier(forRemain r: Double) -> Tier {
    if r <= 20 { return .t1 }
    if r <= 50 { return .t2 }
    if r <= 80 { return .t3 }
    return .t4
}

func barTextTint(forRemain r: Double) -> NSColor {
    switch tier(forRemain: r) {
    case .t1: return NSColor(calibratedRed: 0.353, green: 0.059, blue: 0.047, alpha: 1) // #5A0F0C
    case .t2: return NSColor(calibratedRed: 0.361, green: 0.278, blue: 0.000, alpha: 1) // #5C4700
    case .t3: return NSColor(calibratedRed: 0.020, green: 0.165, blue: 0.302, alpha: 1) // #052A4D
    case .t4: return NSColor(calibratedRed: 0.039, green: 0.247, blue: 0.114, alpha: 1) // #0A3F1D
    }
}

func barColor(forRemain r: Double, dark: Bool = false) -> NSColor {
    switch tier(forRemain: r) {
    case .t1: return dark ? NSColor(srgbRed: 1.00, green: 0.271, blue: 0.227, alpha: 1)   // #FF453A
                          : NSColor(srgbRed: 1.00, green: 0.231, blue: 0.188, alpha: 1)   // #FF3B30
    case .t2: return dark ? NSColor(srgbRed: 1.00, green: 0.839, blue: 0.039, alpha: 1)   // #FFD60A
                          : NSColor(srgbRed: 1.00, green: 0.800, blue: 0.000, alpha: 1)   // #FFCC00
    case .t3: return dark ? NSColor(srgbRed: 0.039, green: 0.518, blue: 1.000, alpha: 1)  // #0A84FF
                          : NSColor(srgbRed: 0.000, green: 0.478, blue: 1.000, alpha: 1)  // #007AFF
    case .t4: return dark ? NSColor(srgbRed: 0.188, green: 0.820, blue: 0.345, alpha: 1)  // #30D158
                          : NSColor(srgbRed: 0.157, green: 0.780, blue: 0.349, alpha: 1)  // #34C759
    }
}

func absolute(_ at: TimeInterval) -> String {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f.string(from: Date(timeIntervalSince1970: at))
}

func dateOnly(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MM-dd"
    return f.string(from: d)
}

func dateTime(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return f.string(from: d)
}

func isStale(_ q: Quota) -> Bool {
    -q.capturedAt.timeIntervalSinceNow > 30 * 60
}

func subLeftText(_ end: Date, quota: Quota?) -> String {
    let secondsLeft = end.timeIntervalSinceNow
    if secondsLeft >= 0 {
        let daysLeft = Int(ceil(secondsLeft / 86400))
        return "剩\(daysLeft)天"
    }
    if let q = quota, !isStale(q) { return "待凭证刷新" }
    return "已过期"
}

func subValueAttr(_ end: Date, quota: Quota?, ps: NSParagraphStyle) -> NSAttributedString {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    let left = Int(end.timeIntervalSinceNow / 86400)
    let leftText = subLeftText(end, quota: quota)
    let stateColor: NSColor
    if leftText == "已过期" {
        stateColor = .systemRed
    } else if leftText == "待凭证刷新" {
        stateColor = .systemYellow
    } else if left <= 3 {
        stateColor = .systemRed
    } else {
        stateColor = .secondaryLabelColor
    }
    let attr = NSMutableAttributedString()
    let dateText = leftText == "待凭证刷新" ? "—" : dateOnly(end)
    attr.append(NSAttributedString(string: dateText + " ",
                                   attributes: [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: ps]))
    attr.append(NSAttributedString(string: "（\(leftText)）",
                                   attributes: [.font: font, .foregroundColor: stateColor, .paragraphStyle: ps]))
    return attr
}

func budgetValueAttr(remaining: Double?, budget: Double, low: Bool, ps: NSParagraphStyle) -> NSAttributedString {
    let font = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    let remText = remaining.map { String(format: "$%.2f", $0) } ?? "—"
    let budgetText = String(format: "$%.2f", budget)
    let attr = NSMutableAttributedString()
    attr.append(NSAttributedString(string: remText,
                                   attributes: [.font: font,
                                                .foregroundColor: low ? NSColor.systemRed : NSColor.labelColor,
                                                .paragraphStyle: ps]))
    attr.append(NSAttributedString(string: " / \(budgetText)",
                                   attributes: [.font: font,
                                                .foregroundColor: NSColor.secondaryLabelColor,
                                                .paragraphStyle: ps]))
    return attr
}

func statusText(for q: Quota) -> String {
    guard let p = q.primary else { return "—" }
    return "\(Int(round(p.remainingPercent)))%"
}

func relativeStamp(_ d: Date) -> String {
    if d == .distantPast { return "时间未知" }
    let s = Int(-d.timeIntervalSinceNow)
    if s < 5 { return "刚刚" }
    if s < 60 { return "\(s) 秒前" }
    if s < 3600 { return "\(s / 60) 分钟前" }
    if s < 86400 { return "\(s / 3600) 小时前" }
    return "\(s / 86400) 天前"
}
