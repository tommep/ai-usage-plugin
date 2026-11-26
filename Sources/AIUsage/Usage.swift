import Foundation

enum Provider: String, CaseIterable, Identifiable {
    case codex = "Codex", claude = "Claude"
    var id: String { rawValue }
}

struct UsageWindow: Identifiable, Equatable, Codable {
    let id: String
    let title: String
    let used: Double
    let resetsAt: Date?
    let minutes: Int

    // A missing reset does not invalidate a percentage the provider just reported.
    func active(at now: Date) -> Bool { resetsAt.map { $0 > now } ?? true }
    func countdown(at now: Date) -> String {
        guard let resetsAt else { return "Reset time not provided" }
        let seconds = max(0, Int(resetsAt.timeIntervalSince(now)))
        return seconds == 0 ? "Refreshing reset…" : shortDuration(seconds)
    }

    func detail(at now: Date) -> String {
        guard active(at: now) else { return "Waiting for reset data" }
        let reset = resetsAt == nil ? "reset time not provided" : "resets in \(countdown(at: now))"
        return "\(Int(used.rounded()))% used · \(reset)"
    }
}

private func shortDuration(_ seconds: Int) -> String {
    if seconds >= 86400 { return "\(seconds / 86400)d \((seconds % 86400) / 3600)h" }
    if seconds >= 3600 { return "\(seconds / 3600)h \((seconds % 3600) / 60)m" }
    return "\(max(1, seconds / 60))m"
}

// Codex grants one-time resets that refill the current allowance when redeemed.
struct ResetCredits: Equatable, Codable {
    let available: Int
    let nextExpiry: Date?

    func detail(at now: Date) -> String {
        guard let nextExpiry, nextExpiry > now else { return "\(available) available" }
        let lead = available == 1 ? "expires" : "next expires"
        return "\(available) available · \(lead) in \(shortDuration(Int(nextExpiry.timeIntervalSince(now))))"
    }
}

struct UsageSnapshot: Codable {
    let windows: [UsageWindow]
    let observedAt: Date
    let plan: String?
    // Optional and defaulted so readings cached by earlier versions still decode.
    var resetCredits: ResetCredits? = nil
    func isFresh(at now: Date) -> Bool { now.timeIntervalSince(observedAt) < 600 }
    func featured(weekly: Bool, at now: Date) -> UsageWindow? {
        let active = windows.filter { $0.active(at: now) }
        return (weekly ? active.max { $0.minutes < $1.minutes } : active.min { $0.minutes < $1.minutes })
    }
}

enum UsageFailure: Error, LocalizedError {
    case signIn, missingCLI, unavailable, timeout, throttled, invalidData
    var errorDescription: String? {
        switch self {
        case .signIn: return "Sign in to continue"
        case .missingCLI: return "Install the provider’s command line app"
        case .timeout: return "Refresh timed out. Try again."
        case .throttled: return "Provider is limiting refreshes. Trying again later."
        case .invalidData: return "Usage data is unavailable for this account"
        case .unavailable: return "Couldn’t reach your usage. Try again."
        }
    }
}

enum UsageParser {
    static func codex(_ data: Data, at date: Date) throws -> UsageSnapshot {
        let reply = try JSONDecoder().decode(CodexReply.self, from: data)
        guard let bucket = reply.result?.rateLimitsByLimitId?["codex"] ?? reply.result?.rateLimits,
              bucket.limitId == nil || bucket.limitId == "codex" else { throw UsageFailure.invalidData }
        let windows = try [("primary", bucket.primary), ("secondary", bucket.secondary)].enumerated().compactMap { order, entry -> UsageWindow? in
            guard let window = entry.1 else { return nil }
            guard valid(window.usedPercent) else { throw UsageFailure.invalidData }
            // The protocol allows a null reset or length. Neither invalidates the percentage.
            let reset = window.resetsAt.map { Date(timeIntervalSince1970: $0) }
            guard let mins = window.windowDurationMins else {
                // Unknown length: neutral label, and slot order stands in for the sort key.
                return UsageWindow(id: entry.0, title: order == 0 ? "Primary limit" : "Secondary limit", used: window.usedPercent, resetsAt: reset, minutes: order + 1)
            }
            guard mins > 0 else { throw UsageFailure.invalidData }
            let title = mins >= 10080 ? "Weekly" : mins == 300 ? "5-hour" : "\(mins / 60 > 0 ? "\(mins / 60)-hour" : "\(mins)-minute")"
            return UsageWindow(id: entry.0, title: title, used: window.usedPercent, resetsAt: reset, minutes: mins)
        }
        guard !windows.isEmpty else { throw UsageFailure.invalidData }
        let credits = reply.result?.rateLimitResetCredits.flatMap { summary -> ResetCredits? in
            guard summary.availableCount > 0 else { return nil }
            let expiry = summary.credits?.filter { $0.status == nil || $0.status == "available" }
                .compactMap { $0.expiresAt.map { Date(timeIntervalSince1970: $0) } }.filter { $0 > date }.min()
            return ResetCredits(available: summary.availableCount, nextExpiry: expiry)
        }
        return UsageSnapshot(windows: windows, observedAt: date, plan: bucket.planType, resetCredits: credits)
    }

    static func claude(_ data: Data, at date: Date) throws -> UsageSnapshot {
        let reply = try JSONDecoder().decode(ClaudeReply.self, from: data)
        let windows = try [("five_hour", "5-hour", 300, reply.five_hour), ("seven_day", "Weekly", 10080, reply.seven_day)].compactMap { key, title, mins, window -> UsageWindow? in
            guard let window else { return nil }
            guard let used = window.utilization, valid(used) else { throw UsageFailure.invalidData }
            let reset: Date?
            if let value = window.resets_at {
                guard let parsed = parseDate(value) else { throw UsageFailure.invalidData }
                reset = parsed
            } else { reset = nil }
            return UsageWindow(id: key, title: title, used: used, resetsAt: reset, minutes: mins)
        }
        guard !windows.isEmpty else { throw UsageFailure.invalidData }
        return UsageSnapshot(windows: windows, observedAt: date, plan: nil)
    }

    static func valid(_ percent: Double) -> Bool { percent.isFinite && (0...100).contains(percent) }
    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

private struct CodexReply: Decodable { let result: CodexResult? }
private struct CodexResult: Decodable {
    let rateLimits: CodexBucket?; let rateLimitsByLimitId: [String: CodexBucket]?; let rateLimitResetCredits: CodexResetCredits?
    enum CodingKeys: String, CodingKey { case rateLimits, rateLimitsByLimitId, rateLimitResetCredits }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rateLimits = try values.decodeIfPresent(CodexBucket.self, forKey: .rateLimits)
        rateLimitsByLimitId = try values.decodeIfPresent([String: CodexBucket].self, forKey: .rateLimitsByLimitId)
        // An extra, not the reading: a shape change here must not cost the usage percentage.
        rateLimitResetCredits = try? values.decodeIfPresent(CodexResetCredits.self, forKey: .rateLimitResetCredits)
    }
}
private struct CodexResetCredits: Decodable { let availableCount: Int; let credits: [CodexResetCredit]? }
private struct CodexResetCredit: Decodable { let status: String?; let expiresAt: Double? }
private struct CodexBucket: Decodable {
    let limitId: String?; let primary: CodexWindow?; let secondary: CodexWindow?; let planType: String?
}
private struct CodexWindow: Decodable { let usedPercent: Double; let windowDurationMins: Int?; let resetsAt: Double? }
private struct ClaudeReply: Decodable { let five_hour: ClaudeWindow?; let seven_day: ClaudeWindow? }
private struct ClaudeWindow: Decodable { let utilization: Double?; let resets_at: String? }
