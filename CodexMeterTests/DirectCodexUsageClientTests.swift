import XCTest
@testable import CodexMeterShared

extension DirectCodexUsageClientTests {
    /// CLI 桶按固定周期映射，保留真实零额度和时间，忽略布尔值及禁用额度。
    func testGeminiMacStatusLineMapsMeasuredWindows() throws {
        let measuredAt = Date(timeIntervalSince1970: 1_795_575_000)
        let data = Data(#"{"gemini-5h":{"remaining_fraction":0.3833,"reset_in_seconds":600},"gemini-weekly":{"remaining_fraction":0.8383,"reset_time":"2026-12-02T03:20:31.123Z"},"3p-5h":{"remaining_fraction":false},"3p-weekly":{"remaining_fraction":1,"disabled":true}}"#.utf8)
        let snapshot = try XCTUnwrap(AntigravityCLIQuota.parse(data, fetchedAt: measuredAt, source: .geminiMacCLI))
        let group = try XCTUnwrap(snapshot.groups.first)
        XCTAssertEqual(snapshot.source, .geminiMacCLI)
        XCTAssertEqual(snapshot.fetchedAt, measuredAt)
        XCTAssertEqual(snapshot.groups.count, 1)
        XCTAssertEqual(group.id, "gemini-models")
        XCTAssertEqual(group.windows.map(\.bucketId), ["gemini-5h", "gemini-weekly"])
        XCTAssertEqual(group.windows.map(\.remainingFraction), [0.3833, 0.8383])
        XCTAssertEqual(group.windows.map { $0.rateLimitWindow?.windowDurationMins }, [300, 10_080])
        XCTAssertEqual(group.windows.first?.resetsAt, measuredAt.addingTimeInterval(600))
        XCTAssertNotNil(group.windows.last?.resetsAt)
        let free = Data(#"{"gemini-weekly":{"remaining_fraction":0}}"#.utf8)
        let standalone = AntigravityCLIQuota.parse(free, fetchedAt: measuredAt, source: .antigravityCLI)
        XCTAssertEqual(standalone?.source, .antigravityCLI)
        XCTAssertEqual(standalone?.groups.first?.windows.map(\.remainingPercent), [0])
    }

    /// 验证桌面进程没有登录 Shell 的 PATH 时仍能发现官方安装位置，也能使用 PATH 中的其他安装。
    func testAntigravityCLIUsesDefaultInstallPathAndPATH() throws {
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: home) }
        let defaultDirectory = home.appendingPathComponent(".local/bin", isDirectory: true)
        let customDirectory = home.appendingPathComponent("tools", isDirectory: true)
        try files.createDirectory(at: defaultDirectory, withIntermediateDirectories: true)
        try files.createDirectory(at: customDirectory, withIntermediateDirectories: true)
        let custom = customDirectory.appendingPathComponent("agy")
        let installed = defaultDirectory.appendingPathComponent("agy")
        let environment = ["PATH": customDirectory.path]
        XCTAssertTrue(files.createFile(atPath: custom.path, contents: Data(), attributes: [.posixPermissions: 0o700]))
        XCTAssertEqual(AntigravityCLIQuota.standaloneExecutable(homeDirectory: home, environment: environment), custom)
        XCTAssertTrue(files.createFile(atPath: installed.path, contents: Data(), attributes: [.posixPermissions: 0o600]))
        XCTAssertEqual(AntigravityCLIQuota.standaloneExecutable(homeDirectory: home, environment: environment), custom)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
        XCTAssertEqual(AntigravityCLIQuota.standaloneExecutable(homeDirectory: home, environment: [:]), installed)
        XCTAssertEqual(AntigravityCLIQuota.standaloneExecutable(homeDirectory: home, environment: environment), installed)
    }

    /// 显式启用时直接读取已登录的 agy，验证独立 CLI 路径和两档配额。
    func testLiveAntigravityCLIStatusLineWhenOptedIn() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CODEX_USAGE_RUN_AGY_INTEGRATION"] == "1" else {
            throw XCTSkip("未开启 Antigravity CLI 集成测试")
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let standalone = AntigravityCLIQuota.standaloneExecutable(homeDirectory: home, environment: environment)
        let result = try await AntigravityCLIQuota.fetchIfInstalled(homeDirectory: home, environment: environment)
        let snapshot = try XCTUnwrap(result)
        XCTAssertEqual(snapshot.source, standalone == nil ? .geminiMacCLI : .antigravityCLI)
        let group = try XCTUnwrap(snapshot.groups.first { $0.id == "gemini-models" })
        XCTAssertEqual(group.windows.map(\.bucketId), ["gemini-5h", "gemini-weekly"])
        XCTAssertTrue(group.windows.allSatisfy { $0.remainingFraction != nil && $0.resetsAt != nil })
    }
}

final class DirectCodexUsageClientTests: XCTestCase {
    /// 仅在显式开启时探测当前机器的 Antigravity，验证真实本地服务链路而不让普通测试依赖用户环境。
    func testLiveAntigravityGeminiQuotaWhenOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_USAGE_RUN_GEMINI_INTEGRATION"] == "1" else {
            throw XCTSkip("未开启 Gemini 本机集成测试")
        }

        let snapshot = try await AntigravityGeminiModelsClient().fetchGeminiModels()

        XCTAssertTrue(snapshot.hasUsableQuota)
        XCTAssertFalse(snapshot.groups.isEmpty)
    }

    func testFetchesWhamUsageWithCodexAuthToken() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBody: """
        {
          "plan_type": "prolite",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": {
              "used_percent": 13,
              "limit_window_seconds": 18000,
              "reset_after_seconds": 15000,
              "reset_at": 1779967655
            },
            "secondary_window": {
              "used_percent": 15,
              "limit_window_seconds": 604800,
              "reset_at": 1780392047
            }
          },
          "credits": {
            "has_credits": false,
            "unlimited": false,
            "balance": "0"
          },
          "rate_limit_reached_type": null
        }
        """)
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            transport: recorder.transport
        )

        let snapshot = try await client.fetchRateLimits()

        XCTAssertEqual(snapshot.limitId, "codex")
        XCTAssertEqual(snapshot.planType, "prolite")
        XCTAssertEqual(snapshot.primary?.remainingPercent, 87)
        XCTAssertEqual(snapshot.primary?.windowDurationMins, 300)
        XCTAssertEqual(snapshot.primary?.resetsAt, 1_779_967_655)
        XCTAssertEqual(snapshot.primary?.resetAfterSeconds, 15_000)
        XCTAssertEqual(snapshot.secondary?.remainingPercent, 85)
        XCTAssertEqual(snapshot.secondary?.windowDurationMins, 10_080)
        XCTAssertEqual(snapshot.secondary?.resetsAt, 1_780_392_047)
        XCTAssertEqual(snapshot.credits?.hasCredits, false)
        XCTAssertEqual(snapshot.credits?.unlimited, false)
        XCTAssertEqual(snapshot.credits?.balance, "0")
        XCTAssertEqual(recorder.authorizationHeader, "Bearer test-access-token")
        XCTAssertEqual(recorder.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(recorder.cacheControlHeader, "no-store")
        XCTAssertEqual(recorder.pragmaHeader, "no-cache")
        XCTAssertEqual(recorder.requestURL?.absoluteString, "https://example.test/backend-api/wham/usage")
    }

    func testFetchesUsageSnapshotWithCodexProfileStats() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let idToken = Self.idToken(payload: [
            "email": "User@Example.COM",
            "https://api.openai.com/auth": [
                "chatgpt_plan_type": "prolite"
            ]
        ])
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"account-123","id_token":"\(idToken)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 43,
                  "limit_window_seconds": 18000,
                  "reset_after_seconds": 8280,
                  "reset_at": 1779967655
                },
                "secondary_window": {
                  "used_percent": 11,
                  "limit_window_seconds": 604800,
                  "reset_after_seconds": 604800,
                  "reset_at": 1780392047
                }
              }
            }
            """,
            "/backend-api/wham/profiles/me": """
            {
              "stats": {
                "lifetime_tokens": 2018581714,
                "peak_daily_tokens": 226093858,
                "longest_running_turn_sec": 42520,
                "current_streak_days": 1,
                "longest_streak_days": 18,
                "fast_mode_usage_percentage": 0.57142857142857,
                "most_used_reasoning_effort": "xhigh",
                "most_used_reasoning_effort_percentage": 76.34682817978961,
                "total_threads": 249,
                "total_skills_used": 329,
                "unique_skills_used": 27,
                "daily_usage_buckets": [
                  {"start_date": "2026-06-14", "tokens": 1000},
                  {"start_date": "2026-06-15", "tokens": 2000}
                ],
                "weekly_usage_buckets": [
                  {"start_date": "2026-06-15", "tokens": 3000}
                ],
                "cumulative_daily_usage_buckets": [
                  {"start_date": "2026-06-15", "tokens": 4000}
                ],
                "top_invocations": [
                  {"type": "plugin", "plugin_id": null, "plugin_name": "superpowers", "skill_id": null, "skill_name": null, "usage_count": 221}
                ]
              }
            }
            """,
            "/backend-api/wham/usage/daily-token-usage-breakdown": """
            {
              "units": "percent",
              "data": [
                {"date": "2026-06-18", "models": [{"model": "gpt-5.6-sol", "credits": 12.5}]},
                {"date": "2026-06-19", "models": [{"model": "gpt-5.6-terra", "credits": 7}]}
              ]
            }
            """,
            "/backend-api/wham/analytics/daily-workspace-usage-counts": """
            {
              "data": [
                {"date": "2026-06-19", "models": [{"model": "gpt-5.6-sol", "turns": 9}]},
                {"date": "2026-06-20", "totals": {"turns": 5}, "models": null}
              ]
            }
            """,
            "/backend-api/wham/analytics/daily-plugin-usage-metrics": """
            {
              "data_freshness_ts": "2026-06-19T00:00:00Z",
              "data": [
                {"date": "2026-06-19", "plugin_usage_overviews": [{"display_name": "GitHub", "invocation_counts": 4}]}
              ]
            }
            """,
            "/backend-api/wham/rate-limit-reset-credits": """
            {
              "available_count": 2,
              "credits": [
                {
                  "granted_at": "2026-06-20T10:00:00Z",
                  "expires_at": "2026-06-27T10:00:00Z",
                  "status": "available"
                },
                {
                  "granted_at": 1782381600,
                  "expires_at": 1782986400,
                  "status": "available"
                }
              ]
            }
            """
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            currentDate: { Date(timeIntervalSince1970: 1_781_841_600) },
            showsResetCreditsProvider: { true }
        )

        let snapshot = try await client.fetchUsageSnapshot()

        XCTAssertEqual(snapshot.rateLimits.primary?.remainingPercent, 57)
        XCTAssertEqual(snapshot.account?.email, "user@example.com")
        XCTAssertEqual(snapshot.account?.planType, "prolite")
        XCTAssertEqual(snapshot.accountPlanDisplayText, "Pro 5x")
        XCTAssertEqual(snapshot.rateLimits.primary?.paceDeltaPercent(now: Date(timeIntervalSince1970: 1_779_960_000)), -11)
        XCTAssertEqual(snapshot.profileStats?.lifetimeTokens, 2_018_581_714)
        XCTAssertEqual(snapshot.profileStats?.peakDailyTokens, 226_093_858)
        XCTAssertEqual(snapshot.profileStats?.longestRunningTurnSeconds, 42_520)
        XCTAssertEqual(snapshot.profileStats?.latestDailyTokens, 2_000)
        XCTAssertEqual(snapshot.profileStats?.recentDailyTokens, 3_000)
        XCTAssertEqual(snapshot.profileStats?.topInvocations.first?.displayName, "superpowers")
        XCTAssertEqual(snapshot.profileStats?.analytics?.packageUsage.last?.values["gpt-5.6-terra"], 7)
        XCTAssertEqual(snapshot.profileStats?.analytics?.productActivity.first?.values["gpt-5.6-sol"], 9)
        XCTAssertEqual(snapshot.profileStats?.analytics?.productActivity.last?.values["其他"], 5)
        XCTAssertEqual(snapshot.profileStats?.analytics?.toolActivity.first?.values["GitHub"], 4)
        XCTAssertEqual(snapshot.resetCredits?.availableCount, 2)
        XCTAssertEqual(snapshot.resetCredits?.credits.count, 2)
        XCTAssertEqual(snapshot.resetCredits?.credits.first?.localizedStatus, "可用")
        XCTAssertEqual(snapshot.resetCredits?.credits.first?.expiresAt, Date(timeIntervalSince1970: 1_782_554_400))
        XCTAssertEqual(Set(recorder.requestURLs.map(\.path)), [
            "/backend-api/wham/usage",
            "/backend-api/wham/profiles/me",
            "/backend-api/wham/usage/daily-token-usage-breakdown",
            "/backend-api/wham/analytics/daily-workspace-usage-counts",
            "/backend-api/wham/analytics/daily-plugin-usage-metrics",
            "/backend-api/wham/rate-limit-reset-credits"
        ])
        XCTAssertEqual(
            recorder.headerValue("ChatGPT-Account-ID", forPath: "/backend-api/wham/usage/daily-token-usage-breakdown"),
            "account-123"
        )
        XCTAssertEqual(recorder.headerValue("OpenAI-Beta", forPath: "/backend-api/wham/rate-limit-reset-credits"), "codex-1")
        XCTAssertEqual(recorder.headerValue("originator", forPath: "/backend-api/wham/rate-limit-reset-credits"), "Codex Desktop")
        XCTAssertEqual(recorder.headerValue("ChatGPT-Account-ID", forPath: "/backend-api/wham/rate-limit-reset-credits"), "account-123")
    }

    /// 验证额度耗尽响应里的对象型限制原因不会打断解析，并优先使用用量响应自带的重置卡数量。
    func testFetchUsageSnapshotAcceptsReachedLimitObjectAndInlineResetCreditCount() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"account-123"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "limit_reached": true,
                "primary_window": {
                  "used_percent": 21,
                  "limit_window_seconds": 18000,
                  "reset_after_seconds": 11056,
                  "reset_at": 1783341412
                },
                "secondary_window": {
                  "used_percent": 100,
                  "limit_window_seconds": 604800,
                  "reset_after_seconds": 143093,
                  "reset_at": 1783473450
                }
              },
              "credits": {
                "has_credits": false,
                "unlimited": false,
                "balance": "0"
              },
              "rate_limit_reached_type": {
                "type": "rate_limit_reached",
                "details": "default"
              },
              "rate_limit_reset_credits": {
                "available_count": 2
              }
            }
            """,
            "/backend-api/wham/profiles/me": "{}",
            "/backend-api/wham/rate-limit-reset-credits": """
            {"available_count": 99, "credits": []}
            """
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            showsResetCreditsProvider: { true }
        )

        let snapshot = try await client.fetchUsageSnapshot()

        XCTAssertEqual(snapshot.rateLimits.primary?.remainingPercent, 79)
        XCTAssertEqual(snapshot.rateLimits.secondary?.remainingPercent, 0)
        XCTAssertEqual(snapshot.rateLimits.rateLimitReachedType, "rate_limit_reached")
        XCTAssertEqual(snapshot.resetCredits?.availableCount, 2)
        XCTAssertTrue(snapshot.resetCredits?.credits.isEmpty == true)
        XCTAssertFalse(recorder.requestURLs.contains { $0.path == "/backend-api/wham/rate-limit-reset-credits" })
    }

    /// 验证当天已有重置卡明细缓存时，普通刷新优先复用缓存，避免内联数量覆盖到期时间。
    func testFetchUsageSnapshotUsesCachedResetCreditDetailsBeforeInlineCount() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let accountID = "account-123"
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"\(accountID)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 43,
                  "limit_window_seconds": 18000
                }
              },
              "rate_limit_reset_credits": {
                "available_count": 1
              }
            }
            """,
            "/backend-api/wham/profiles/me": "{}",
            "/backend-api/wham/rate-limit-reset-credits": """
            {"available_count": 99, "credits": []}
            """
        ])
        let now = Date(timeIntervalSince1970: 1_781_841_600)
        let expiresAt = Date(timeIntervalSince1970: 1_782_554_400)
        let resetCreditsCache = InMemoryResetCreditsDailyCache()
        resetCreditsCache.saveAttempt(
            ResetCreditsDailyAttempt(snapshot: ResetCreditsSnapshot(
                availableCount: 1,
                credits: [ResetCreditSnapshot(grantedAt: nil, expiresAt: expiresAt, status: "available")]
            )),
            accountID: accountID,
            now: now
        )
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: resetCreditsCache,
            currentDate: { now },
            showsResetCreditsProvider: { true }
        )

        let snapshot = try await client.fetchUsageSnapshot()

        XCTAssertEqual(snapshot.resetCredits?.availableCount, 1)
        XCTAssertEqual(snapshot.resetCredits?.credits.first?.expiresAt, expiresAt)
        XCTAssertFalse(recorder.requestURLs.contains { $0.path == "/backend-api/wham/rate-limit-reset-credits" })
    }

    /// 验证重置卡接口当天只请求一次，后续刷新复用缓存，避免菜单栏轮询反复打到同一接口。
    func testFetchUsageSnapshotRequestsResetCreditsOnlyOncePerDay() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        let accountID = "account-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"\(accountID)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 43,
                  "limit_window_seconds": 18000,
                  "reset_after_seconds": 8280,
                  "reset_at": 1779967655
                }
              }
            }
            """,
            "/backend-api/wham/rate-limit-reset-credits": """
            {
              "available_count": 1,
              "credits": [
                {
                  "granted_at": "2026-06-20T10:00:00Z",
                  "expires_at": "2026-06-27T10:00:00Z",
                  "status": "available"
                }
              ]
            }
            """
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            currentDate: { Date(timeIntervalSince1970: 1_781_841_600) },
            showsResetCreditsProvider: { true }
        )

        let firstSnapshot = try await client.fetchUsageSnapshot()
        let secondSnapshot = try await client.fetchUsageSnapshot()

        XCTAssertEqual(firstSnapshot.resetCredits?.availableCount, 1)
        XCTAssertEqual(secondSnapshot.resetCredits?.availableCount, 1)
        XCTAssertEqual(
            recorder.requestURLs.filter { $0.path == "/backend-api/wham/rate-limit-reset-credits" }.count,
            1
        )
    }

    /// 验证关闭后重新打开重置卡模块时，可以绕过当天缓存立刻重新请求一次。
    func testFetchUsageSnapshotRefreshesResetCreditsWhenForcedAfterDailyCache() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        let accountID = "account-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"\(accountID)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodySequencesByPath: [
            "/backend-api/wham/usage": [
                """
                {"plan_type":"prolite","rate_limit":{"primary_window":{"used_percent":43}}}
                """
            ],
            "/backend-api/wham/rate-limit-reset-credits": [
                """
                {"available_count":1,"credits":[]}
                """,
                """
                {"available_count":2,"credits":[]}
                """
            ]
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            currentDate: { Date(timeIntervalSince1970: 1_781_841_600) },
            showsResetCreditsProvider: { true }
        )

        let firstSnapshot = try await client.fetchUsageSnapshot()
        let cachedSnapshot = try await client.fetchUsageSnapshot()
        let forcedSnapshot = try await client.fetchUsageSnapshot(forceRefreshResetCredits: true)

        XCTAssertEqual(firstSnapshot.resetCredits?.availableCount, 1)
        XCTAssertEqual(cachedSnapshot.resetCredits?.availableCount, 1)
        XCTAssertEqual(forcedSnapshot.resetCredits?.availableCount, 2)
        XCTAssertEqual(
            recorder.requestURLs.filter { $0.path == "/backend-api/wham/rate-limit-reset-credits" }.count,
            2
        )
    }

    /// 验证下拉面板关闭重置卡模块时，后台同步不会请求重置卡接口。
    func testFetchUsageSnapshotSkipsResetCreditsWhenModuleHidden() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        let accountID = "account-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"\(accountID)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 43,
                  "limit_window_seconds": 18000,
                  "reset_after_seconds": 8280,
                  "reset_at": 1779967655
                }
              }
            }
            """,
            "/backend-api/wham/rate-limit-reset-credits": """
            {
              "available_count": 1,
              "credits": []
            }
            """
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            currentDate: { Date(timeIntervalSince1970: 1_781_841_600) },
            showsResetCreditsProvider: { false }
        )

        let snapshot = try await client.fetchUsageSnapshot()

        XCTAssertNil(snapshot.resetCredits)
        XCTAssertFalse(recorder.requestURLs.contains { $0.path == "/backend-api/wham/rate-limit-reset-credits" })
    }

    /// 验证重置卡接口失败后当天也只尝试一次，避免认证错误或临时异常被后台刷新循环放大。
    func testFetchUsageSnapshotSkipsResetCreditsAfterDailyFailure() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        let accountID = "account-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token","account_id":"\(accountID)"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBodiesByPath: [
            "/backend-api/wham/usage": """
            {
              "plan_type": "prolite",
              "rate_limit": {
                "primary_window": {
                  "used_percent": 43,
                  "limit_window_seconds": 18000,
                  "reset_after_seconds": 8280,
                  "reset_at": 1779967655
                }
              }
            }
            """,
            "/backend-api/wham/rate-limit-reset-credits": """
            {"available_count":
            """
        ])
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            profileEndpointURL: URL(string: "https://example.test/backend-api/wham/profiles/me")!,
            resetCreditsEndpointURL: URL(string: "https://example.test/backend-api/wham/rate-limit-reset-credits")!,
            transport: recorder.transport,
            resetCreditsCache: InMemoryResetCreditsDailyCache(),
            currentDate: { Date(timeIntervalSince1970: 1_781_841_600) },
            showsResetCreditsProvider: { true }
        )

        let firstSnapshot = try await client.fetchUsageSnapshot()
        let secondSnapshot = try await client.fetchUsageSnapshot()

        XCTAssertNil(firstSnapshot.resetCredits)
        XCTAssertNil(secondSnapshot.resetCredits)
        XCTAssertEqual(
            recorder.requestURLs.filter { $0.path == "/backend-api/wham/rate-limit-reset-credits" }.count,
            1
        )
    }

    func testFetchRateLimitsTreatsZeroWindowUsageAsValidResponse() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBody: """
        {
          "plan_type": "prolite",
          "rate_limit": {
            "primary_window": 0,
            "secondary_window": {
              "used_percent": "77",
              "limit_window_seconds": 604800,
              "reset_after_seconds": 120960,
              "reset_at": 1780392047
            }
          },
          "credits": {
            "has_credits": false,
            "unlimited": false,
            "balance": 0
          }
        }
        """)
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            transport: recorder.transport
        )

        let snapshot = try await client.fetchRateLimits()

        XCTAssertEqual(snapshot.primary?.remainingPercent, 100)
        XCTAssertNil(snapshot.primary?.windowDurationMins)
        XCTAssertNil(snapshot.primary?.resetAfterSeconds)
        XCTAssertNil(snapshot.primary?.resetsAt)
        XCTAssertEqual(snapshot.secondary?.remainingPercent, 23)
        XCTAssertEqual(snapshot.credits?.balance, "0")
    }

    func testFetchRateLimitsTreatsEntireRateLimitAsZero() async throws {
        let authFile = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("auth.json")
        try FileManager.default.createDirectory(
            at: authFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        {"tokens":{"access_token":"test-access-token"}}
        """.write(to: authFile, atomically: true, encoding: .utf8)
        let recorder = RequestRecorder(responseBody: """
        {
          "plan_type": "prolite",
          "rate_limit": 0,
          "credits": 0
        }
        """)
        let client = DirectCodexUsageClient(
            authFileURL: authFile,
            endpointURL: URL(string: "https://example.test/backend-api/wham/usage")!,
            transport: recorder.transport
        )

        let snapshot = try await client.fetchRateLimits()

        XCTAssertNil(snapshot.primary)
        XCTAssertNil(snapshot.secondary)
        XCTAssertEqual(snapshot.credits?.balance, "0")
        XCTAssertEqual(snapshot.credits?.hasCredits, false)
    }

    /// 构造测试用 unsigned JWT；生产代码只读取 payload 展示字段，不依赖签名。
    private static func idToken(payload: [String: Any]) -> String {
        let header = ["alg": "none", "typ": "JWT"]
        return [
            base64URL(try! JSONSerialization.data(withJSONObject: header)),
            base64URL(try! JSONSerialization.data(withJSONObject: payload)),
            ""
        ].joined(separator: ".")
    }

    /// 将 JSON data 编码为 JWT 使用的 base64url，不带 padding。
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    func testMissingAuthFileProducesDisplayableError() async {
        let client = DirectCodexUsageClient(
            authFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathComponent("auth.json")
        )

        do {
            _ = try await client.fetchRateLimits()
            XCTFail("Expected missing auth file to throw")
        } catch {
            XCTAssertEqual((error as? LocalizedError)?.errorDescription, "找不到 Codex 登录信息。请先在 Codex 登录 ChatGPT。")
        }
    }

    func testDefaultTimeoutLeavesRoomForProxiedUsageEndpoint() throws {
        let timeout = try XCTUnwrap(Mirror(reflecting: DirectCodexUsageClient()).children.first { child in
            child.label == "timeoutSeconds"
        }?.value as? TimeInterval)

        XCTAssertGreaterThanOrEqual(timeout, 45)
    }

    func testIntegrationFetchesWhamUsageWhenEnabled() async throws {
        let integrationFlag = ProcessInfo.processInfo.environment["CODEX_USAGE_RUN_INTEGRATION"]
            ?? Bundle(for: Self.self).object(forInfoDictionaryKey: "CODEX_USAGE_RUN_INTEGRATION") as? String
        guard integrationFlag == "1" else {
            throw XCTSkip("Set CODEX_USAGE_RUN_INTEGRATION=1 to exercise the direct Codex usage endpoint. Current value: \(integrationFlag ?? "<nil>")")
        }

        let snapshot = try await DirectCodexUsageClient().fetchRateLimits()

        XCTAssertEqual(snapshot.limitId, "codex")
        XCTAssertNotNil(snapshot.primary)
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let responseBodiesByPath: [String: [String]]
    private let queue = DispatchQueue(label: "CodexMeterTests.RequestRecorder")
    private var recordedAuthorizationHeader: String?
    private var recordedCachePolicy: URLRequest.CachePolicy?
    private var recordedCacheControlHeader: String?
    private var recordedPragmaHeader: String?
    private var recordedRequestURL: URL?
    private var recordedRequestURLs: [URL] = []
    private var recordedHeadersByPath: [String: [String: String]] = [:]
    private var responseIndexByPath: [String: Int] = [:]

    init(responseBody: String) {
        self.responseBodiesByPath = ["*": [responseBody]]
    }

    init(responseBodiesByPath: [String: String]) {
        self.responseBodiesByPath = responseBodiesByPath.mapValues { [$0] }
    }

    init(responseBodySequencesByPath: [String: [String]]) {
        self.responseBodiesByPath = responseBodySequencesByPath
    }

    var authorizationHeader: String? {
        queue.sync { recordedAuthorizationHeader }
    }

    var cachePolicy: URLRequest.CachePolicy? {
        queue.sync { recordedCachePolicy }
    }

    var cacheControlHeader: String? {
        queue.sync { recordedCacheControlHeader }
    }

    var pragmaHeader: String? {
        queue.sync { recordedPragmaHeader }
    }

    var requestURL: URL? {
        queue.sync { recordedRequestURL }
    }

    var requestURLs: [URL] {
        queue.sync { recordedRequestURLs }
    }

    /// 读取指定路径的请求头，供并发请求测试验证特定接口的认证上下文。
    func headerValue(_ field: String, forPath path: String) -> String? {
        queue.sync { recordedHeadersByPath[path]?[field] }
    }

    func transport(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        queue.sync {
            recordedAuthorizationHeader = request.value(forHTTPHeaderField: "Authorization")
            recordedCachePolicy = request.cachePolicy
            recordedCacheControlHeader = request.value(forHTTPHeaderField: "Cache-Control")
            recordedPragmaHeader = request.value(forHTTPHeaderField: "Pragma")
            recordedRequestURL = request.url
            if let url = request.url {
                recordedRequestURLs.append(url)
                var headers: [String: String] = [:]
                for field in ["Authorization", "Cache-Control", "Pragma", "OpenAI-Beta", "originator", "ChatGPT-Account-ID"] {
                    headers[field] = request.value(forHTTPHeaderField: field)
                }
                recordedHeadersByPath[url.path] = headers
            }
        }
        let responseBody = queue.sync {
            let key = responseBodiesByPath[path] == nil ? "*" : path
            let bodies = responseBodiesByPath[key] ?? ["{}"]
            let index = min(responseIndexByPath[key, default: 0], bodies.count - 1)
            responseIndexByPath[key, default: 0] = index + 1
            return bodies[index]
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(responseBody.utf8), response)
    }
}

private final class InMemoryResetCreditsDailyCache: ResetCreditsDailyCaching, @unchecked Sendable {
    private let queue = DispatchQueue(label: "CodexMeterTests.InMemoryResetCreditsDailyCache")
    private var attemptsByKey: [String: ResetCreditsDailyAttempt] = [:]

    /// 按账户和自然日读取测试缓存，避免不同测试用例的登录态互相污染。
    func loadAttempt(accountID: String?, now: Date) -> ResetCreditsDailyAttempt? {
        queue.sync {
            attemptsByKey[cacheKey(accountID: accountID, now: now)]
        }
    }

    /// 保存当天请求尝试；空 snapshot 也会记录，用来覆盖失败后当天不重试的语义。
    func saveAttempt(_ attempt: ResetCreditsDailyAttempt, accountID: String?, now: Date) {
        queue.sync {
            attemptsByKey[cacheKey(accountID: accountID, now: now)] = attempt
        }
    }

    /// 生成和生产逻辑同语义的账户日维度 key；测试只需要稳定区分，不依赖具体字符串格式。
    private func cacheKey(accountID: String?, now: Date) -> String {
        let accountKey = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? accountID!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "<anonymous>"
        let components = Calendar.current.dateComponents([.year, .month, .day], from: now)
        return "\(accountKey):\(components.year ?? 0)-\(components.month ?? 0)-\(components.day ?? 0)"
    }
}
