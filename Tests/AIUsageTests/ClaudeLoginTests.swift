import XCTest
@testable import AIUsage

final class ClaudeLoginTests: XCTestCase {
    private func data(_ token: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": token]])
    }

    func testAuthoritativeKeychainDoesNotResurrectOldFileLogin() throws {
        XCTAssertEqual(try ClaudeLogin.savedLogin(keychainData: data("current"), keychainStatus: 0,
                                                file: { XCTFail("Must not read fallback"); return self.data("old") }).accessToken, "current")
        for value in [Data("{}".utf8), Data("invalid".utf8)] {
            XCTAssertThrowsError(try ClaudeLogin.savedLogin(keychainData: value, keychainStatus: 0,
                                                          file: { XCTFail("Logout must not resurrect file"); return self.data("old") })) {
                XCTAssertEqual($0 as? UsageFailure, .signIn)
            }
        }
    }

    func testOnlyMissingKeychainAllowsFileFallback() throws {
        XCTAssertEqual(try ClaudeLogin.savedLogin(keychainData: Data(), keychainStatus: 44,
                                                file: { self.data("file") }).accessToken, "file")
        for status: Int32? in [1, 36, nil] {
            XCTAssertThrowsError(try ClaudeLogin.savedLogin(keychainData: Data(), keychainStatus: status,
                                                          file: { XCTFail("Access failure must not switch accounts"); return self.data("old") })) {
                XCTAssertEqual($0 as? UsageFailure, .unavailable)
            }
        }
    }

    @MainActor
    func testExternalLoginAutomaticallyRecoversAndUnchangedLoginDoesNotPollUsage() async throws {
        var identity: String? = nil
        var failRead = false
        var calls = 0
        let store = UsageStore(fetcher: { _ in
            calls += 1
            return UsageSnapshot(windows: [UsageWindow(id: "five_hour", title: "5-hour", used: 34,
                resetsAt: Date().addingTimeInterval(3600), minutes: 300)], observedAt: Date(), plan: nil)
        }, loginReader: {
            if failRead { throw UsageFailure.unavailable }
            return identity
        })
        await store.checkClaudeLogin()
        store.failures[.claude] = .signIn
        identity = "new-login"
        await store.checkClaudeLogin()
        for _ in 0..<100 where store.refreshing.contains(.claude) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(store.snapshots[.claude]?.windows.first?.used, 34)
        XCTAssertNil(store.failures[.claude])
        await store.checkClaudeLogin()
        XCTAssertEqual(calls, 1)
        failRead = true
        await store.checkClaudeLogin()
        XCTAssertNotNil(store.snapshots[.claude], "Keychain denial is not logout")
        failRead = false
        identity = nil
        await store.checkClaudeLogin()
        XCTAssertNil(store.snapshots[.claude])
        XCTAssertEqual(store.failures[.claude], .signIn)
    }

    @MainActor
    func testLoginBecomesReadableAfterInitialKeychainFailure() async throws {
        var accessible = false
        var calls = 0
        let store = UsageStore(fetcher: { _ in
            calls += 1
            return UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 10,
                resetsAt: Date().addingTimeInterval(3600), minutes: 10080)], observedAt: Date(), plan: nil)
        }, loginReader: {
            guard accessible else { throw UsageFailure.unavailable }
            return "existing-login"
        })
        await store.checkClaudeLogin()
        store.failures[.claude] = .unavailable
        accessible = true
        await store.checkClaudeLogin()
        for _ in 0..<100 where store.refreshing.contains(.claude) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(calls, 1)
        XCTAssertNil(store.failures[.claude])
        XCTAssertNotNil(store.snapshots[.claude])
    }

    @MainActor
    func testLoginChangeDiscardsOldInflightUsageAndFetchesNewLogin() async throws {
        var identity: String? = "old"
        var oldResponse: CheckedContinuation<UsageSnapshot, Error>?
        var calls = 0
        let store = UsageStore(fetcher: { _ in
            calls += 1
            if calls == 1 { return try await withCheckedThrowingContinuation { oldResponse = $0 } }
            return UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly", used: 10,
                resetsAt: Date().addingTimeInterval(3600), minutes: 10080)], observedAt: Date(), plan: nil)
        }, loginReader: { identity })
        await store.checkClaudeLogin()
        store.refresh(.claude)
        for _ in 0..<100 where oldResponse == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(oldResponse)
        identity = "new"
        await store.checkClaudeLogin()
        oldResponse?.resume(returning: UsageSnapshot(windows: [UsageWindow(id: "weekly", title: "Weekly",
            used: 99, resetsAt: Date().addingTimeInterval(3600), minutes: 10080)], observedAt: Date(), plan: nil))
        for _ in 0..<100 where store.refreshing.contains(.claude) { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(store.snapshots[.claude]?.windows.first?.used, 10)
    }
    private func credential(_ token: String = "old", seconds: Double = -60, refresh: String = "renew") -> ClaudeCredential {
        let data = try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": [
            "accessToken": token, "expiresAt": Date().addingTimeInterval(seconds).timeIntervalSince1970 * 1000,
            "refreshToken": refresh]])
        return ClaudeCredential(data)!
    }

    func testFreshLoginDoesNotStartCLI() throws {
        XCTAssertEqual(try ClaudeLogin.token(read: { self.credential(seconds: 3600) }, renew: { _ in
            XCTFail("Fresh login must not renew"); return "unexpected"
        }), "old")
    }

    func testExpiredAndNearlyExpiredLoginRenewBeforeReadingUsage() throws {
        for seconds in [-60.0, 120.0] {
            var attempts = 0
            let token = try ClaudeLogin.token(read: { self.credential(seconds: seconds) }, renew: { _ in
                attempts += 1; return "new"
            })
            XCTAssertEqual(token, "new")
            XCTAssertEqual(attempts, 1)
        }
    }

    func testProactiveFailureKeepsUsableTokenButExpiredFailureRemainsStale() throws {
        XCTAssertEqual(try ClaudeLogin.token(read: { self.credential(seconds: 120) }, renew: { _ in throw UsageFailure.timeout }), "old")
        XCTAssertThrowsError(try ClaudeLogin.token(read: { self.credential() }, renew: { _ in throw UsageFailure.timeout })) {
            XCTAssertEqual($0 as? UsageFailure, .timeout)
        }
    }

    func testUnrenewableExpiredLoginRequiresSignIn() {
        XCTAssertThrowsError(try ClaudeLogin.token(read: { self.credential(refresh: "") }, renew: { _ in
            XCTFail("Missing refresh token must not start CLI"); return "new"
        })) { XCTAssertEqual($0 as? UsageFailure, .signIn) }
    }

    func testRejectionUsesConcurrentRotationOrOneRenewal() throws {
        XCTAssertEqual(try ClaudeLogin.recover(rejectedToken: "old", read: { self.credential("new", seconds: 3600) }, renew: { _ in
            XCTFail("Another session already renewed"); return "unexpected"
        }), "new")
        var attempts = 0
        XCTAssertThrowsError(try ClaudeLogin.recover(rejectedToken: "old", read: { self.credential(seconds: 3600) }, renew: { _ in
            attempts += 1; return "old"
        })) { XCTAssertEqual($0 as? UsageFailure, .signIn) }
        XCTAssertEqual(attempts, 1)
    }

    func testRenewalProcessOnlyReceivesControlMessageAndWaitsForSavedToken() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let executable = folder.appendingPathComponent("claude")
        let marker = folder.appendingPathComponent("saved")
        // A fake official CLI saves new credentials only after receiving initialize.
        let script = "#!/usr/bin/python3\nimport sys,json,time\nx=json.loads(sys.stdin.readline())\nassert x['type']=='control_request' and x['request']['subtype']=='initialize'\nassert '--safe-mode' in sys.argv and '--no-session-persistence' in sys.argv\nopen(\(String(reflecting: marker.path)), 'w').write('saved')\ntime.sleep(10)\n"
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var reads = 0
        let token = try ClaudeLogin.renew(credential(), read: {
            reads += 1
            if reads == 1 { throw UsageFailure.unavailable }
            return FileManager.default.fileExists(atPath: marker.path) ? self.credential("new", seconds: 3600) : self.credential()
        }, executable: executable, timeout: 3)
        XCTAssertEqual(token, "new")
    }

    func testRenewalTimeoutIsBoundedWithoutInventingLoginSuccess() throws {
        let start = Date()
        XCTAssertThrowsError(try ClaudeLogin.renew(credential(), read: { self.credential() }, executable: URL(fileURLWithPath: "/usr/bin/yes"), timeout: 0.1)) {
            XCTAssertEqual($0 as? UsageFailure, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
