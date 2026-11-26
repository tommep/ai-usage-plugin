import XCTest
@testable import AIUsage

final class UsageTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_000_000)

    func testPopoverStaysInsideSmallScreenAtEveryEdge() {
        let screen = CGRect(x: 0, y: 40, width: 800, height: 560)
        let size = PopoverLayout.contentSize(in: screen)
        XCTAssertEqual(size.height, 500)
        for point in [CGPoint(x: -100, y: -300), CGPoint(x: 700, y: 500), CGPoint(x: 0, y: 50)] {
            let frame = PopoverLayout.constrained(CGRect(origin: point, size: size), to: screen)
            XCTAssertTrue(screen.contains(frame))
            XCTAssertEqual(frame.size, size)
        }
    }

    func testPopoverHandlesSecondaryDisplayWithNegativeOrigin() {
        let screen = CGRect(x: -1920, y: -200, width: 1920, height: 1000)
        let frame = PopoverLayout.constrained(CGRect(x: -100, y: 700, width: 380, height: 600), to: screen)
        XCTAssertTrue(screen.contains(frame))
        XCTAssertEqual(frame.maxX, screen.maxX - 8)
        XCTAssertEqual(frame.maxY, screen.maxY - 8)
    }
    func testCodexUsesNamedBucketAndActualWindow() throws {
        let data = Data(#"{"result":{"rateLimits":{"limitId":"other","primary":{"usedPercent":99,"windowDurationMins":300,"resetsAt":1100000}},"rateLimitsByLimitId":{"codex":{"limitId":"codex","primary":{"usedPercent":47,"windowDurationMins":10080,"resetsAt":1100000},"secondary":null,"planType":"pro"}}}}"#.utf8)
        let snapshot = try UsageParser.codex(data, at: now)
        XCTAssertEqual(snapshot.windows.count, 1)
        XCTAssertEqual(snapshot.windows[0].title, "Weekly")
        XCTAssertEqual(snapshot.windows[0].used, 47)
    }
    func testClaudeWindowsAndFractionalResetDates() throws {
        let data = Data(#"{"five_hour":{"utilization":0,"resets_at":"2026-10-01T20:00:00.000Z"},"seven_day":{"utilization":82.5,"resets_at":"2026-10-04T20:00:00Z"}}"#.utf8)
        let snapshot = try UsageParser.claude(data, at: now)
        XCTAssertEqual(snapshot.featured(weekly: false, at: now)?.used, 0)
        XCTAssertEqual(snapshot.featured(weekly: true, at: now)?.used, 82.5)
    }
    func testMissingAndInvalidDataNeverBecomeZero() {
        for body in [#"{"five_hour":null,"seven_day":null}"#, #"{"five_hour":{"utilization":120,"resets_at":"2026-10-01T20:00:00Z"}}"#, #"{"five_hour":{"utilization":50,"resets_at":"bad"}}"#] {
            XCTAssertThrowsError(try UsageParser.claude(Data(body.utf8), at: now))
        }
        XCTAssertThrowsError(try UsageParser.codex(Data(#"{"result":{"rateLimits":null}}"#.utf8), at: now))
    }

    func testCodexNullWindowLengthOrResetKeepsReportedPercentage() throws {
        let data = Data(#"{"result":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":38,"windowDurationMins":null,"resetsAt":null},"secondary":{"usedPercent":12,"windowDurationMins":10080}}}}"#.utf8)
        let snapshot = try UsageParser.codex(data, at: now)
        XCTAssertEqual(snapshot.windows.map(\.title), ["Primary limit", "Weekly"])
        XCTAssertEqual(snapshot.windows.map(\.used), [38, 12])
        XCTAssertNil(snapshot.windows[0].resetsAt)
        XCTAssertNil(snapshot.windows[1].resetsAt)
        XCTAssertEqual(snapshot.windows[0].detail(at: now), "38% used · reset time not provided")
        XCTAssertEqual(snapshot.featured(weekly: true, at: now)?.title, "Weekly")
        XCTAssertEqual(snapshot.featured(weekly: false, at: now)?.title, "Primary limit")
        XCTAssertNil(snapshot.resetCredits)
        // A reported zero length or impossible percentage is malformed, not merely absent.
        XCTAssertThrowsError(try UsageParser.codex(Data(#"{"result":{"rateLimits":{"primary":{"usedPercent":38,"windowDurationMins":0,"resetsAt":1100000}}}}"#.utf8), at: now))
        XCTAssertThrowsError(try UsageParser.codex(Data(#"{"result":{"rateLimits":{"primary":{"usedPercent":138,"windowDurationMins":null}}}}"#.utf8), at: now))
    }

    func testCodexResetCreditsFromCurrentResponseShape() throws {
        let bucket = #"{"limitId":"codex","limitName":null,"primary":{"usedPercent":38,"windowDurationMins":10080,"resetsAt":1100000},"secondary":null,"credits":{"hasCredits":true,"unlimited":false,"balance":"12.5"},"individualLimit":null,"spendControlReached":false,"planType":"pro","rateLimitReachedType":null}"#
        func reply(_ credits: String) -> Data {
            Data(#"{"id":2,"result":{"rateLimits":\#(bucket),"rateLimitsByLimitId":{"codex":\#(bucket)},"rateLimitResetCredits":\#(credits)}}"#.utf8)
        }
        // The redeemed and already-expired entries must not set the next expiry.
        let snapshot = try UsageParser.codex(reply(#"{"availableCount":2,"credits":[{"id":"a","resetType":"codexRateLimits","status":"available","grantedAt":900000,"expiresAt":1700000,"title":"Full reset","description":"One free reset."},{"id":"b","resetType":"codexRateLimits","status":"available","grantedAt":900000,"expiresAt":1190000,"title":null,"description":null},{"id":"c","resetType":"codexRateLimits","status":"redeemed","grantedAt":900000,"expiresAt":1000100},{"id":"d","resetType":"codexRateLimits","status":"available","grantedAt":900000,"expiresAt":999000}]}"#), at: now)
        XCTAssertEqual(snapshot.windows.map(\.title), ["Weekly"])
        XCTAssertEqual(snapshot.plan, "pro")
        XCTAssertEqual(snapshot.resetCredits, ResetCredits(available: 2, nextExpiry: Date(timeIntervalSince1970: 1_190_000)))
        XCTAssertEqual(snapshot.resetCredits?.detail(at: now), "2 available · next expires in 2d 4h")
        XCTAssertEqual(snapshot.resetCredits?.detail(at: now.addingTimeInterval(200_000)), "2 available")
        XCTAssertEqual(ResetCredits(available: 1, nextExpiry: now.addingTimeInterval(3600)).detail(at: now), "1 available · expires in 1h 0m")

        XCTAssertEqual(try UsageParser.codex(reply(#"{"availableCount":3,"credits":null}"#), at: now).resetCredits, ResetCredits(available: 3, nextExpiry: nil))
        XCTAssertNil(try UsageParser.codex(reply(#"{"availableCount":0,"credits":[]}"#), at: now).resetCredits)
        XCTAssertNil(try UsageParser.codex(reply("null"), at: now).resetCredits)
        // A changed credits shape must not cost the usage reading itself.
        let drifted = try UsageParser.codex(reply(#"{"availableCount":"two"}"#), at: now)
        XCTAssertNil(drifted.resetCredits)
        XCTAssertEqual(drifted.windows.first?.used, 38)
    }

    @MainActor
    func testResetCreditsSurviveRestartAndEarlierCachesStillLoad() async throws {
        let suite = "AIUsageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let date = Date()
        let window = UsageWindow(id: "primary", title: "Weekly", used: 38, resetsAt: date.addingTimeInterval(86400), minutes: 10080)
        let credits = ResetCredits(available: 2, nextExpiry: date.addingTimeInterval(700_000))
        let store = UsageStore(defaults: defaults, fetcher: { _ in UsageSnapshot(windows: [window], observedAt: date, plan: "pro", resetCredits: credits) })
        store.refresh(.codex)
        for _ in 0..<100 where !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(store.snapshots[.codex]?.resetCredits, credits)
        XCTAssertEqual(UsageStore(defaults: defaults).snapshots[.codex]?.resetCredits?.available, 2)

        // A reading saved before this field existed has no resetCredits key at all.
        let earlier = try JSONEncoder().encode(["Codex": UsageSnapshot(windows: [window], observedAt: date, plan: "pro")])
        XCTAssertFalse(String(decoding: earlier, as: UTF8.self).contains("resetCredits"))
        defaults.set(earlier, forKey: "lastKnownUsage.v1")
        let restored = UsageStore(defaults: defaults)
        XCTAssertEqual(restored.lastKnownWindow(.codex)?.used, 38)
        XCTAssertNil(restored.snapshots[.codex]?.resetCredits)
    }

    @MainActor
    func testWindowChoiceIsOfferedOnlyWhenTwoWindowsAreReported() {
        let suite = "AIUsageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        let weekly = UsageWindow(id: "primary", title: "Weekly", used: 38, resetsAt: now.addingTimeInterval(86400), minutes: 10080)
        let short = UsageWindow(id: "secondary", title: "5-hour", used: 5, resetsAt: now.addingTimeInterval(3600), minutes: 300)
        // Unknown usage is not evidence of a single window.
        XCTAssertNil(store.onlyWindowTitle(.codex))
        store.snapshots[.codex] = UsageSnapshot(windows: [weekly], observedAt: now, plan: nil)
        XCTAssertEqual(store.onlyWindowTitle(.codex), "Weekly")
        store.preferences.choices[.codex] = .short
        XCTAssertEqual(store.lastKnownWindow(.codex)?.title, "Weekly")
        store.snapshots[.codex] = UsageSnapshot(windows: [weekly, short], observedAt: now, plan: nil)
        XCTAssertNil(store.onlyWindowTitle(.codex))
        XCTAssertEqual(store.lastKnownWindow(.codex)?.title, "5-hour")
    }

    @MainActor
    func testClaudeWeeklyOnlyReplacesFiveHourWindowAndSurvivesRestart() async throws {
        // Ultra may omit the five-hour window or explicitly return null.
        for prefix in ["", #""five_hour":null,"#] {
            let suite = "AIUsageTests.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let date = Date()
            let reset = date.addingTimeInterval(86400).ISO8601Format()
            let body = Data("{\(prefix)\"seven_day\":{\"utilization\":64,\"resets_at\":\"\(reset)\"}}".utf8)
            let weeklyOnly = try UsageParser.claude(body, at: date)
            let store = UsageStore(defaults: defaults, fetcher: { _ in weeklyOnly })
            store.preferences.choices[.claude] = .short
            store.snapshots[.claude] = UsageSnapshot(windows: [
                UsageWindow(id: "five_hour", title: "5-hour", used: 95, resetsAt: date.addingTimeInterval(3600), minutes: 300)
            ], observedAt: date, plan: nil)

            store.refresh(.claude)
            for _ in 0..<100 where !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(store.refreshing.isEmpty)
            XCTAssertNil(store.failures[.claude])
            XCTAssertEqual(store.snapshots[.claude]?.windows.map(\.id), ["seven_day"])
            XCTAssertEqual(store.lastKnownWindow(.claude)?.title, "Weekly")
            XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 64)
            XCTAssertFalse(store.isStale(.claude))
            XCTAssertEqual(store.onlyWindowTitle(.claude), "Weekly")
            XCTAssertEqual(weeklyOnly.featured(weekly: false, at: date)?.id, "seven_day")
            XCTAssertEqual(weeklyOnly.featured(weekly: true, at: date)?.id, "seven_day")

            let restarted = UsageStore(defaults: defaults)
            XCTAssertEqual(restarted.preferences.choice(.claude), .short)
            XCTAssertEqual(restarted.lastKnownWindow(.claude)?.id, "seven_day")
            XCTAssertTrue(restarted.isStale(.claude))
        }
    }

    @MainActor
    func testClaudeNullResetKeepsBothReportedPercentagesAndCachesThem() throws {
        let body = Data(#"{"five_hour":{"utilization":0.0,"resets_at":null},"seven_day":{"utilization":2.0,"resets_at":"2026-10-06T12:00:00.215319+00:00"}}"#.utf8)
        let snapshot = try UsageParser.claude(body, at: now)
        XCTAssertEqual(snapshot.windows.count, 2)
        let short = try XCTUnwrap(snapshot.windows.first { $0.id == "five_hour" })
        XCTAssertEqual(short.used, 0)
        XCTAssertNil(short.resetsAt)
        XCTAssertEqual(short.detail(at: now), "0% used · reset time not provided")
        XCTAssertEqual(snapshot.featured(weekly: false, at: now)?.used, 0)
        XCTAssertEqual(snapshot.featured(weekly: true, at: now)?.used, 2)
        let decoded = try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(decoded.windows, snapshot.windows)
        let store = UsageStore()
        store.now = now
        store.snapshots[.claude] = snapshot
        XCTAssertFalse(store.isStale(.claude))
        XCTAssertNil(store.staleMessage(.claude))
    }

    func testMissingResetDoesNotInventUsageOrTriggerRenewalAlerts() throws {
        XCTAssertThrowsError(try UsageParser.claude(Data(#"{"five_hour":{"utilization":null,"resets_at":null}}"#.utf8), at: now))
        let body = Data(#"{"five_hour":{"utilization":25,"resets_at":null}}"#.utf8)
        let snapshot = try UsageParser.claude(body, at: now)
        XCTAssertEqual(snapshot.windows.first?.used, 25)
        XCTAssertNil(snapshot.windows.first?.resetsAt)
        var alerts = UsageAlertTracker()
        let exhausted = UsageSnapshot(windows: [UsageWindow(id: "five_hour", title: "5-hour", used: 100, resetsAt: now.addingTimeInterval(1), minutes: 300)], observedAt: now.addingTimeInterval(-1), plan: nil)
        XCTAssertTrue(alerts.observe(exhausted, provider: .claude, now: now).isEmpty)
        XCTAssertTrue(alerts.observe(snapshot, provider: .claude, now: now).isEmpty)
        let unknownExhaustion = UsageSnapshot(windows: [UsageWindow(id: "five_hour", title: "5-hour", used: 100, resetsAt: nil, minutes: 300)], observedAt: now.addingTimeInterval(1), plan: nil)
        XCTAssertTrue(alerts.observe(unknownExhaustion, provider: .claude, now: now.addingTimeInterval(1)).isEmpty)
    }
    func testExpiryAndFreshnessDoNotInventResetUsage() {
        let window = UsageWindow(id: "weekly", title: "Weekly", used: 90, resetsAt: now.addingTimeInterval(120), minutes: 10080)
        let snapshot = UsageSnapshot(windows: [window], observedAt: now, plan: nil)
        XCTAssertNotNil(snapshot.featured(weekly: true, at: now))
        XCTAssertNil(snapshot.featured(weekly: true, at: now.addingTimeInterval(120)))
        XCTAssertTrue(snapshot.isFresh(at: now.addingTimeInterval(599)))
        XCTAssertFalse(snapshot.isFresh(at: now.addingTimeInterval(600)))
        XCTAssertEqual(window.countdown(at: now.addingTimeInterval(120)), "Refreshing reset…")
    }

    func testInteractivePipeDoesNotWaitForFullBuffer() throws {
        let child = try ChildProcess(URL(fileURLWithPath: "/bin/sh"), ["-c", "printf 'ready\\n'; read reply; printf 'done\\n'"], timeout: 2)
        defer { child.close() }
        XCTAssertEqual(String(data: try XCTUnwrap(child.line()), encoding: .utf8), "ready")
        try child.send(["continue": true])
        XCTAssertEqual(String(data: try XCTUnwrap(child.line()), encoding: .utf8), "done")
        XCTAssertFalse(child.timedOut)
    }

    func testHungChildHasBoundedTimeout() throws {
        let child = try ChildProcess(URL(fileURLWithPath: "/bin/sleep"), ["3"], timeout: 0.1)
        defer { child.close() }
        let start = Date()
        XCTAssertThrowsError(try child.all())
        XCTAssertTrue(child.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    @MainActor
    func testRevokedLoginClearsOldUsage() async throws {
        let store = UsageStore(fetcher: { _ in throw UsageFailure.signIn })
        store.snapshots[.codex] = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 45, resetsAt: Date().addingTimeInterval(3600), minutes: 10080)], observedAt: Date(), plan: nil)
        store.refresh(.codex)
        while !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(store.snapshots[.codex])
        XCTAssertNil(store.lastKnownWindow(.codex))
        XCTAssertFalse(store.isStale(.codex))
        XCTAssertEqual(store.failures[.codex], .signIn)
    }

    @MainActor
    func testFailedRefreshKeepsStaleLastKnownPercentage() async throws {
        let store = UsageStore(fetcher: { _ in throw UsageFailure.unavailable })
        store.snapshots[.codex] = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 45, resetsAt: Date().addingTimeInterval(3600), minutes: 10080)], observedAt: Date(), plan: nil)
        store.refresh(.codex)
        while !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(store.snapshots[.codex])
        XCTAssertEqual(store.lastKnownWindow(.codex)?.used, 45)
        XCTAssertTrue(store.isStale(.codex))
        XCTAssertTrue(store.staleMessage(.codex)?.contains("Showing last known usage") == true)
        XCTAssertEqual(store.failures[.codex], .unavailable)
    }

    @MainActor
    func testExpiredSelectedWindowIsRetainedWithoutSwitchingToWeekly() {
        let suite = "AIUsageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UsageStore(defaults: defaults)
        store.preferences.choices[.claude] = .short
        store.now = now
        XCTAssertNil(store.lastKnownWindow(.claude))
        XCTAssertNil(store.staleMessage(.claude))
        store.snapshots[.claude] = UsageSnapshot(windows: [
            UsageWindow(id: "short", title: "5-hour", used: 80, resetsAt: now, minutes: 300),
            UsageWindow(id: "weekly", title: "Weekly", used: 2, resetsAt: now.addingTimeInterval(86400), minutes: 10080)
        ], observedAt: now, plan: nil)
        XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 80)
        XCTAssertTrue(store.isStale(.claude))
        store.preferences.choices[.claude] = .weekly
        XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 2)
        XCTAssertFalse(store.isStale(.claude))
        store.now = now.addingTimeInterval(600)
        XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 2)
        XCTAssertTrue(store.isStale(.claude))
    }

    @MainActor
    func testThrottleRetainsReadingAndManualRefreshHonorsCooldown() async throws {
        var attempts = 0
        let store = UsageStore(fetcher: { _ in attempts += 1; throw UsageFailure.throttled })
        store.snapshots[.claude] = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 2, resetsAt: Date().addingTimeInterval(86400), minutes: 10080)], observedAt: Date(), plan: nil)
        store.refresh(.claude)
        for _ in 0..<100 where !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(store.refreshing.isEmpty)
        XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 2)
        XCTAssertTrue(store.isStale(.claude))
        XCTAssertTrue(store.staleMessage(.claude)?.contains("Retrying in 15 min") == true)
        store.refresh(.claude)
        XCTAssertTrue(store.refreshing.isEmpty)
        XCTAssertEqual(attempts, 1)
        store.now = store.now.addingTimeInterval(120)
        XCTAssertTrue(store.staleMessage(.claude)?.contains("Retrying in 13 min") == true)
    }

    @MainActor
    func testSuccessfulRefreshReplacesStaleReadingAndClearsMessage() async throws {
        let fresh = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 12, resetsAt: Date().addingTimeInterval(86400), minutes: 10080)], observedAt: Date(), plan: nil)
        let store = UsageStore(fetcher: { _ in fresh })
        store.snapshots[.claude] = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 2, resetsAt: Date().addingTimeInterval(86400), minutes: 10080)], observedAt: Date().addingTimeInterval(-601), plan: nil)
        store.failures[.claude] = .unavailable
        XCTAssertTrue(store.isStale(.claude))
        store.refresh(.claude)
        for _ in 0..<100 where !store.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(store.refreshing.isEmpty)
        XCTAssertEqual(store.lastKnownWindow(.claude)?.used, 12)
        XCTAssertFalse(store.isStale(.claude))
        XCTAssertNil(store.staleMessage(.claude))
    }

    @MainActor
    func testRestartRestoresStaleUsageAndRevokedLoginClearsPersistedReading() async throws {
        let suite = "AIUsageTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let fresh = UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 2, resetsAt: Date().addingTimeInterval(86400), minutes: 10080)], observedAt: Date(), plan: nil)
        let original = UsageStore(defaults: defaults, fetcher: { _ in fresh })
        original.refresh(.claude)
        for _ in 0..<100 where !original.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(original.isStale(.claude))
        var failure = UsageFailure.throttled
        let restarted = UsageStore(defaults: defaults, fetcher: { _ in throw failure })
        XCTAssertEqual(restarted.lastKnownWindow(.claude)?.used, 2)
        XCTAssertTrue(restarted.isStale(.claude))
        restarted.refresh(.claude)
        for _ in 0..<100 where !restarted.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(restarted.lastKnownWindow(.claude)?.used, 2)
        XCTAssertTrue(restarted.staleMessage(.claude)?.contains("Retrying in 15 min") == true)
        failure = .signIn
        let revoked = UsageStore(defaults: defaults, fetcher: { _ in throw failure })
        revoked.refresh(.claude)
        for _ in 0..<100 where !revoked.refreshing.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(revoked.lastKnownWindow(.claude))
        XCTAssertNil(UsageStore(defaults: defaults).lastKnownWindow(.claude))
    }
}
