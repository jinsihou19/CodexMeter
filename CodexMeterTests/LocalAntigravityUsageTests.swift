// 验证 Antigravity 本地会话库解析、公开 API 美元折算、CLI 邮箱与未知重置时间处理及 ViewModel 联动。
import CodexMeterShared
import Foundation
import SQLite3
import XCTest

final class LocalAntigravityUsageTests: XCTestCase {
    /// 验证模型名归一化与公开 API 美元估算，包括缓存读取价和 200K 以上长上下文阶梯价。
    func testPricingNormalizationAndCostEstimation() throws {
        XCTAssertEqual(LocalAntigravityPricing.normalizedModel("gemini-4-neon-high"), "gemini-4-neon")
        XCTAssertEqual(LocalAntigravityPricing.normalizedModel("gemini-4-hydrogen-tiered-high"), "gemini-4-hydrogen")
        XCTAssertEqual(LocalAntigravityPricing.normalizedModel("google/gemini-3.7-flash-tiered"), "gemini-3.7-flash")
        XCTAssertEqual(LocalAntigravityPricing.normalizedModel("claude-sonnet-5-5-high"), "claude-sonnet-5-5")

        let neon = try XCTUnwrap(LocalAntigravityPricing.builtinPrice(for: "gemini-4-neon-high"))
        // 1M 新输入 ($3) + 10M 缓存输入 ($1.5) + 0.2M 输出 ($3) = $7.50
        let neonCost = LocalAntigravityPricing.estimateCost(
            inputTokens: 1_000_000,
            cachedInputTokens: 10_000_000,
            outputTokens: 200_000,
            price: neon
        )
        XCTAssertEqual(neonCost, 7.50, accuracy: 0.0001)
        XCTAssertEqual(neon.currency, "USD")

        // gemini-3.1-pro-preview 总提示超过 200K 时切到高阶单价（4 / 0.4 / 18）。
        let pro31 = try XCTUnwrap(LocalAntigravityPricing.builtinPrice(for: "gemini-3.1-pro-preview"))
        let longCost = LocalAntigravityPricing.estimateCost(
            inputTokens: 250_000,
            cachedInputTokens: 0,
            outputTokens: 100_000,
            price: pro31
        )
        XCTAssertEqual(longCost, 2.80, accuracy: 0.0001)
    }

    /// 验证 models.dev 目录合并支持 google 与 anthropic，且过滤负数或布尔值脏行。
    func testPricingCatalogMergesGoogleAndAnthropicAndRejectsInvalidRows() throws {
        let json = """
        {
          "google": {
            "models": {
              "gemini-4-neon": { "cost": { "input": 3.2, "cache_read": 0.16, "output": 16.0 } },
              "gemini-broken": { "cost": { "input": true, "output": 5.0 } }
            }
          },
          "anthropic": {
            "models": {
              "claude-sonnet-5-5": { "cost": { "input": 2.1, "cache_read": 0.11, "output": 10.5 } }
            }
          }
        }
        """
        var catalog = LocalAntigravityPricingCatalog()
        let now = Date(timeIntervalSince1970: 1_796_256_000)
        try catalog.merge(Data(json.utf8), now: now)

        XCTAssertEqual(catalog.fetchedAt, now)
        XCTAssertEqual(catalog.price(for: "gemini-4-neon-high")?.inputPerMillion, 3.2)
        XCTAssertEqual(catalog.price(for: "claude-sonnet-5-5-high")?.outputPerMillion, 10.5)
        XCTAssertNil(catalog.price(for: "gemini-broken"))
    }

    /// 验证桌面 SQLite（gen_metadata + steps Protobuf）与 CLI transcript.jsonl 合并读取、去重及多区间聚合。
    func testReaderParsesSQLiteAndTranscriptAcrossDesktopAndCLI() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("codexmeter-agy-usage-\(UUID())", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let desktopRoot = root.appendingPathComponent("antigravity", isDirectory: true)
        let cliRoot = root.appendingPathComponent("antigravity-cli", isDirectory: true)
        let desktopConvDir = desktopRoot.appendingPathComponent("conversations", isDirectory: true)
        let cliBrainLogs = cliRoot.appendingPathComponent("brain/cli-session-1/.system_generated/logs", isDirectory: true)
        try fm.createDirectory(at: desktopConvDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: cliBrainLogs, withIntermediateDirectories: true)

        let timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        // 基准时间：2026-12-03 14:00:00 CST
        let now = Date(timeIntervalSince1970: 1_796_277_600)
        let todayTs = Int64(now.timeIntervalSince1970 - 1_800)        // 今日 13:30
        let threeDaysAgoTs = Int64(now.timeIntervalSince1970 - 3 * 86_400) // 2026-11-30（属于近 7 天但不属于本月）
        let olderTs = Int64(now.timeIntervalSince1970 - 15 * 86_400)  // 2026-11-18（仅属于全部缓存）

        // 在桌面 SQLite 写入 3 条不同日期的调用记录（含重复 response_id 测试去重）。
        let dbURL = desktopConvDir.appendingPathComponent("desk-session-1.db")
        try createTestConversationDatabase(
            at: dbURL,
            records: [
                (stepIdx: 1, genIdx: 0, ts: todayTs, responseID: "resp-today-1", model: "gemini-4-neon", input: 1_000_000, cached: 4_000_000, output: 100_000, thinking: 40_000),
                (stepIdx: 3, genIdx: 1, ts: threeDaysAgoTs, responseID: "resp-7d-1", model: "gemini-4-carbon", input: 500_000, cached: 1_500_000, output: 50_000, thinking: 10_000),
                (stepIdx: 5, genIdx: 2, ts: olderTs, responseID: "resp-old-1", model: "gemini-4-hydrogen", input: 200_000, cached: 800_000, output: 20_000, thinking: 5_000)
            ]
        )

        // 在桌面目录写入 conversation_summaries.db，关联 desk-session-1 到项目 alpha。
        let summaryDBURL = desktopRoot.appendingPathComponent("conversation_summaries.db")
        try createTestSummaryDatabase(
            at: summaryDBURL,
            rows: [
                ("desk-session-1", #"["file:///Users/tester/Projects/alpha"]"#),
                ("temp-session", #"["file:///private/tmp/ephemeral-run"]"#)
            ]
        )

        // 在 CLI 目录写入 cache/conversation_metadata.json，关联 cli-session-1 到中文项目目录。
        let cliCacheDir = cliRoot.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: cliCacheDir, withIntermediateDirectories: true)
        let metadataJSON = """
        {
          "conversations": {
            "cli-session-1": {
              "summary": {
                "WorkspaceURIs": ["file:///Users/tester/Projects/codex%E7%94%A8%E9%87%8F%E7%BB%84%E4%BB%B6"]
              }
            }
          }
        }
        """
        try metadataJSON.write(
            to: cliCacheDir.appendingPathComponent("conversation_metadata.json"),
            atomically: true,
            encoding: .utf8
        )

        // 在 CLI 目录写入一条今日 transcript.jsonl 兜底记录（无对应 .db）。
        let iso = ISO8601DateFormatter()
        let cliTimestamp = iso.string(from: Date(timeIntervalSince1970: TimeInterval(todayTs + 60)))
        let transcriptLine = """
        {"step_index":1,"type":"PLANNER_RESPONSE","created_at":"\(cliTimestamp)","model":"gemini-4-neon-high","input_tokens":500000,"cache_read_tokens":1000000,"output_tokens":50000}
        """
        try transcriptLine.write(
            to: cliBrainLogs.appendingPathComponent("transcript.jsonl"),
            atomically: true,
            encoding: .utf8
        )

        let reader = LocalAntigravityUsageReader(
            directories: [
                .init(source: .desktop, rootURL: desktopRoot),
                .init(source: .cli, rootURL: cliRoot)
            ],
            pricingStore: nil,
            timeZone: timeZone,
            nowProvider: { now }
        )

        let loaded = await reader.load()
        let snapshot = try XCTUnwrap(loaded)
        XCTAssertEqual(snapshot.sources, [.desktop, .cli])
        XCTAssertEqual(snapshot.sourcesDisplayText, "桌面 + CLI")

        // 今日汇总：桌面 neon (1M in, 4M cache, 0.1M out) + CLI neon (0.5M in, 1M cache, 0.05M out)
        XCTAssertEqual(snapshot.today.requestCount, 2)
        XCTAssertEqual(snapshot.today.inputTokens, 1_500_000)
        XCTAssertEqual(snapshot.today.cachedInputTokens, 5_000_000)
        XCTAssertEqual(snapshot.today.outputTokens, 150_000)
        XCTAssertEqual(snapshot.today.thinkingTokens, 40_000)
        XCTAssertEqual(snapshot.today.totalTokens, 6_650_000)
        XCTAssertEqual(snapshot.today.cacheHitRate ?? 0, 5_000_000.0 / 6_500_000.0, accuracy: 0.0001)
        // 费用：1.5M * $3 + 5M * $0.15 + 0.15M * $15 = 4.5 + 0.75 + 2.25 = $7.50
        XCTAssertEqual(snapshot.today.estimatedCost ?? 0, 7.50, accuracy: 0.0001)
        XCTAssertEqual(snapshot.today.models.map(\.model), ["gemini-4-neon"])
        XCTAssertEqual(snapshot.today.projects.map(\.name), ["alpha", "codex用量组件"])
        XCTAssertEqual(snapshot.today.projects.first?.conversationCount, 1)
        XCTAssertEqual(snapshot.today.projects.first?.totalTokens, 5_100_000)
        XCTAssertEqual(snapshot.today.projects.last?.totalTokens, 1_550_000)
        // 临时目录（/private/tmp）不应进入项目排行。
        XCTAssertNil(LocalAntigravityUsageReader.projectDescriptor(fromWorkspaceURI: "file:///private/tmp/run-abc"))

        // 近 7 天应包含今日 2 条 + 3 天前 carbon 1 条。
        XCTAssertEqual(snapshot.sevenDays.requestCount, 3)
        XCTAssertEqual(snapshot.sevenDays.models.map(\.model), ["gemini-4-neon", "gemini-4-carbon"])

        // 本月（2026-12）仅包含今日 2 条（3 天前是 11 月 30 日）。
        XCTAssertEqual(snapshot.thisMonth.requestCount, 2)

        // 全部缓存包含全部 4 条。
        XCTAssertEqual(snapshot.allCached.requestCount, 4)
        XCTAssertEqual(snapshot.allCached.models.count, 3)

        // 近 7 天趋势固定 7 行，最后一天为 2026-12-03。
        XCTAssertEqual(snapshot.dailyTrend.count, 7)
        XCTAssertEqual(snapshot.dailyTrend.last?.day, "2026-12-03")
        XCTAssertEqual(snapshot.dailyTrend.last?.totalTokens, 6_650_000)

        // 热力图连续 365 天桶与 Codex 口径一致，最后一天为今日且带美元成本估算。
        XCTAssertEqual(snapshot.dailyBuckets.count, 365)
        XCTAssertEqual(snapshot.dailyBuckets.last?.id, "2026-12-03")
        XCTAssertEqual(snapshot.dailyBuckets.last?.label, "12/03")
        XCTAssertEqual(snapshot.dailyBuckets.last?.tokens, 6_650_000)
        XCTAssertEqual(snapshot.dailyBuckets.last?.estimatedCostUSD ?? 0, 7.50, accuracy: 0.0001)
    }

    /// 显式启用时直接读取本机真实的桌面端与 CLI Antigravity 会话库，验证 WAL 只读链路在真实数据上可用。
    func testLiveLocalAntigravityReaderScansUserMachineWhenOptedIn() async throws {
        guard ProcessInfo.processInfo.environment["CODEX_USAGE_RUN_AGY_LOCAL_INTEGRATION"] == "1" else {
            throw XCTSkip("未开启 Antigravity 本机数据库集成测试")
        }
        let reader = LocalAntigravityUsageReader(pricingStore: nil)
        let loaded = await reader.load()
        let snapshot = try XCTUnwrap(loaded)
        XCTAssertTrue(snapshot.sources.contains(.desktop))
        XCTAssertTrue(snapshot.sources.contains(.cli))
        XCTAssertGreaterThan(snapshot.allCached.requestCount, 100)
        XCTAssertGreaterThan(snapshot.allCached.totalTokens, 1_000_000)
        XCTAssertNotNil(snapshot.allCached.estimatedCost)
        XCTAssertEqual(snapshot.dailyBuckets.count, 365)
        print("LIVE ANTIGRAVITY: sources=\(snapshot.sourcesDisplayText) today=\(snapshot.today.requestCount)calls/\(snapshot.today.totalTokens)tok/$\(String(format: "%.2f", snapshot.today.estimatedCost ?? 0)) month=\(snapshot.thisMonth.requestCount)calls/\(snapshot.thisMonth.totalTokens)tok/$\(String(format: "%.2f", snapshot.thisMonth.estimatedCost ?? 0)) all=\(snapshot.allCached.requestCount)calls/\(snapshot.allCached.totalTokens)tok/$\(String(format: "%.2f", snapshot.allCached.estimatedCost ?? 0)) topProjects7d=\(snapshot.sevenDays.projects.prefix(5).map { "\($0.name):\($0.totalTokens)" }.joined(separator: ","))")
        XCTAssertFalse(snapshot.allCached.projects.isEmpty)
    }

    /// 验证 CLI 额度解析保留账号邮箱，并把 1970-01-01 / 0 秒占位重置时间识别为未知（nil）。
    func testAntigravityCLIQuotaParsesEmailAndIgnoresEpochZeroReset() throws {
        let measuredAt = Date(timeIntervalSince1970: 1_796_277_600)
        let data = Data("""
        {
          "gemini-5h": {"remaining_fraction": 0.94, "reset_time": "2026-12-03T06:34:38Z", "reset_in_seconds": 300},
          "3p-5h": {"remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z", "reset_in_seconds": 0}
        }
        """.utf8)
        let snapshot = try XCTUnwrap(
            AntigravityCLIQuota.parse(
                data,
                fetchedAt: measuredAt,
                source: .antigravityCLI,
                accountEmail: "tester@example.com"
            )
        )
        XCTAssertEqual(snapshot.accountEmail, "tester@example.com")
        let geminiWindow = try XCTUnwrap(snapshot.groups.first(where: { $0.id == "gemini-models" })?.windows.first)
        XCTAssertNotNil(geminiWindow.resetsAt)
        let thirdPartyWindow = try XCTUnwrap(snapshot.groups.first(where: { $0.id == "claude-gpt-models" })?.windows.first)
        XCTAssertNil(thirdPartyWindow.resetsAt)
    }

    /// 验证 `agy usage --json` 兜底通道解析：保持 5h 在 weekly 之前、过滤 1970-01-01 占位并拒绝布尔脏值。
    func testAntigravityCLIUsageCommandJSONFallbackParsing() throws {
        let measuredAt = Date(timeIntervalSince1970: 1_796_277_600)
        let payload = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "remaining_fraction": 0.985,
                      "reset_time": "2026-12-10T01:34:38Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "remaining_fraction": 0.942,
                      "reset_time": "2026-12-03T06:34:38Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "remaining_fraction": 1,
                      "reset_time": "1970-01-01T00:00:00Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "remaining_fraction": true,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        let snapshot = try XCTUnwrap(
            AntigravityCLIQuota.parseUsageCommandJSON(payload, fetchedAt: measuredAt, source: .antigravityCLI)
        )
        XCTAssertEqual(snapshot.source, .antigravityCLI)
        XCTAssertEqual(snapshot.groups.map(\.id), ["gemini-models", "claude-gpt-models"])

        let geminiWindows = try XCTUnwrap(snapshot.groups.first?.windows)
        XCTAssertEqual(geminiWindows.map(\.bucketId), ["gemini-5h", "gemini-weekly"])
        XCTAssertEqual(geminiWindows.first?.remainingPercent, 94)
        XCTAssertNotNil(geminiWindows.first?.resetsAt)

        let thirdPartyWindows = try XCTUnwrap(snapshot.groups.last?.windows)
        XCTAssertEqual(thirdPartyWindows.map(\.bucketId), ["3p-weekly"])
        XCTAssertNil(thirdPartyWindows.first?.resetsAt)
    }

    /// 验证带版本号的独立 Gemini 配额组（如 Gemini 4 Argon）保留各自名称与 ID，不被折叠到通用 Gemini Models。
    func testAntigravityCLIUsagePreservesVersionedGeminiGroupNames() throws {
        let measuredAt = Date(timeIntervalSince1970: 1_796_277_600)
        let payload = Data("""
        {
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "id": "gemini-5h", "name": "Five Hour Limit Remaining", "remaining_fraction": 0.9 }
                  ]
                },
                {
                  "name": "Gemini 4 Argon",
                  "buckets": [
                    { "id": "gemini-argon-5h", "name": "Five Hour Limit Remaining", "remaining_fraction": 0.8 }
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        let snapshot = try XCTUnwrap(
            AntigravityCLIQuota.parseUsageCommandJSON(payload, fetchedAt: measuredAt, source: .antigravityCLI)
        )
        XCTAssertEqual(snapshot.groups.map(\.id), ["gemini-models", "gemini-4-argon"])
        XCTAssertEqual(snapshot.groups.map(\.title), ["Gemini Models", "Gemini 4 Argon"])
    }

    /// 验证 SQLite URI 编码正确转义 `%?#` 等保留字符，避免特殊目录名导致打开失败。
    func testIdleDatabaseStateEscapesReservedURICharacters() {
        let url = URL(fileURLWithPath: "/tmp/work#1/query?test%20dir/session.db")
        let uri = LocalAntigravityUsageReader.IdleDatabaseState.uri(for: url, query: "immutable=1")
        XCTAssertTrue(uri.hasPrefix("file:"))
        XCTAssertTrue(uri.hasSuffix("?immutable=1"))
        let pathPart = uri.dropFirst("file:".count).dropLast("?immutable=1".count)
        XCTAssertFalse(pathPart.contains("#"))
        XCTAssertFalse(pathPart.contains("?"))
        XCTAssertTrue(pathPart.contains("%23"))
        XCTAssertTrue(pathPart.contains("%3F"))
        XCTAssertTrue(pathPart.contains("%25"))
    }

    /// 验证 GPT-6.1 Terra 与 GPT-6.2 Sol/Astra 内置价格、Fast/Flex 及 Ultrafast 促销日期倍率。
    func testCodexModernModelsAndDateAwareUltrafastPricing() throws {
        let terra = try XCTUnwrap(LocalCodexPricing.price(for: "gpt-6.1-terra"))
        let sol62 = try XCTUnwrap(LocalCodexPricing.price(for: "gpt-6.2-sol"))
        let astra62 = try XCTUnwrap(LocalCodexPricing.price(for: "gpt-6.2-astra"))
        XCTAssertEqual(terra.inputPerMillion, 1.0)
        XCTAssertEqual(sol62.inputPerMillion, 2.0)
        XCTAssertEqual(astra62.inputPerMillion, 8.0)

        // 标准上下文（100K <= 272K）：GPT-6.1 Terra ($1/M) 支持 Fast (2x = $0.20) 与 Flex (0.5x = $0.05)。
        let terraFast = try XCTUnwrap(LocalCodexUsageReader.estimatedCost(input: 100_000, price: terra, serviceTier: "fast", model: "gpt-6.1-terra", on: "2026-12-03"))
        let terraFlex = try XCTUnwrap(LocalCodexUsageReader.estimatedCost(input: 100_000, price: terra, serviceTier: "flex", model: "gpt-6.1-terra", on: "2026-12-03"))
        XCTAssertEqual(terraFast, 0.20, accuracy: 0.0001)
        XCTAssertEqual(terraFlex, 0.05, accuracy: 0.0001)

        // 长上下文（1M > 272K，输入 2x）：GPT-6.1 Terra Fast 叠加后为 $1 * 2 * 2 = $4.00。
        let terraLongFast = try XCTUnwrap(LocalCodexUsageReader.estimatedCost(input: 1_000_000, price: terra, serviceTier: "fast", model: "gpt-6.1-terra", on: "2026-12-03"))
        XCTAssertEqual(terraLongFast, 4.0, accuracy: 0.0001)

        // 标准上下文（100K）：GPT-6.2 Sol ($2/M) Ultrafast 在 2027-03-01 前为 3x ($0.60)，2027-03-01 起恢复 6x ($1.20)。
        let promoCost = try XCTUnwrap(LocalCodexUsageReader.estimatedCost(input: 100_000, price: sol62, serviceTier: "ultrafast", model: "gpt-6.2-sol", on: "2026-12-03"))
        let standardUltrafast = try XCTUnwrap(LocalCodexUsageReader.estimatedCost(input: 100_000, price: sol62, serviceTier: "ultrafast", model: "gpt-6.2-sol", on: "2027-03-01"))
        XCTAssertEqual(promoCost, 0.60, accuracy: 0.0001)
        XCTAssertEqual(standardUltrafast, 1.20, accuracy: 0.0001)
    }

    /// 验证 Widget 内容摘要忽略采集时间差异，而在真实配额变化时立即改变，支持跳过无意义重写与刷新。
    func testUsageSnapshotWidgetContentFingerprintIgnoresFetchedAtOnly() {
        let rateLimitsA = RateLimitSnapshot(
            limitId: "codex",
            limitName: nil,
            primary: RateLimitWindow(usedPercent: 10, windowDurationMins: 300, resetsAt: 1_800_000),
            secondary: RateLimitWindow(usedPercent: 20, windowDurationMins: 10_080, resetsAt: 1_900_000),
            credits: nil,
            planType: "pro",
            rateLimitReachedType: nil
        )
        let rateLimitsB = RateLimitSnapshot(
            limitId: "codex",
            limitName: nil,
            primary: RateLimitWindow(usedPercent: 12, windowDurationMins: 300, resetsAt: 1_800_000),
            secondary: RateLimitWindow(usedPercent: 20, windowDurationMins: 10_080, resetsAt: 1_900_000),
            credits: nil,
            planType: "pro",
            rateLimitReachedType: nil
        )
        let first = UsageSnapshot(fetchedAt: Date(timeIntervalSince1970: 1000), rateLimits: rateLimitsA)
        let sameContentLater = UsageSnapshot(fetchedAt: Date(timeIntervalSince1970: 2000), rateLimits: rateLimitsA)
        let changedQuota = UsageSnapshot(fetchedAt: Date(timeIntervalSince1970: 2000), rateLimits: rateLimitsB)

        XCTAssertNotNil(first.widgetContentFingerprint())
        XCTAssertEqual(first.widgetContentFingerprint(), sameContentLater.widgetContentFingerprint())
        XCTAssertNotEqual(first.widgetContentFingerprint(), changedQuota.widgetContentFingerprint())
    }

    /// 验证金额与 Token 文本格式器按币种原样输出，不强行换算人民币。
    func testFormatterPreservesOriginalCurrencyAndFormatsCompactTokens() {
        XCTAssertEqual(AntigravityUsageTextFormatter.compactTokens(32_090_000), "32.09M")
        XCTAssertEqual(AntigravityUsageTextFormatter.compactTokens(274_600), "274.6K")
        XCTAssertEqual(AntigravityUsageTextFormatter.compactTokens(850), "850")
        XCTAssertEqual(AntigravityUsageTextFormatter.currency(19.2, currency: "USD"), "$19.20")
        XCTAssertEqual(AntigravityUsageTextFormatter.currency(19.2, currency: "CNY"), "¥19.20")
        XCTAssertEqual(AntigravityUsageTextFormatter.currency(nil, currency: "USD"), "--")
    }

    // MARK: - 测试用 SQLite + Protobuf 构造辅助

    /// 构造 WAL 模式的 `conversation_summaries.db`，用于验证项目路径映射解析。
    private func createTestSummaryDatabase(at url: URL, rows: [(String, String)]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, workspace_uris TEXT NOT NULL);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO conversation_summaries (conversation_id, workspace_uris) VALUES (?, ?)", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        for (cid, uris) in rows {
            sqlite3_reset(stmt)
            sqlite3_bind_text(stmt, 1, cid, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, uris, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        }
    }

    /// 构造与 Antigravity 会话库完全一致的表结构与 Protobuf 二进制载荷。
    private func createTestConversationDatabase(
        at url: URL,
        records: [(stepIdx: Int, genIdx: Int, ts: Int64, responseID: String, model: String, input: Int64, cached: Int64, output: Int64, thinking: Int64)]
    ) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }

        let schema = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER NOT NULL DEFAULT 0, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)

        var stepInsert: OpaquePointer?
        var genInsert: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (?, 15, ?)", -1, &stepInsert, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data) VALUES (?, ?)", -1, &genInsert, nil), SQLITE_OK)
        defer {
            sqlite3_finalize(stepInsert)
            sqlite3_finalize(genInsert)
        }

        for rec in records {
            let usageBytes = encodeUsageMessage(
                input: rec.input,
                output: rec.output,
                cached: rec.cached,
                responseID: rec.responseID,
                thinking: rec.thinking
            )
            let tsBytes = encodeFieldVarint(1, UInt64(rec.ts))
            var stepMetadata = Data()
            stepMetadata.append(encodeFieldBytes(1, tsBytes))
            stepMetadata.append(encodeFieldBytes(9, usageBytes))

            var genInner = Data()
            genInner.append(encodeFieldBytes(4, usageBytes))
            genInner.append(encodeFieldBytes(19, Data(rec.model.utf8)))
            let genBlob = encodeFieldBytes(1, genInner)

            sqlite3_reset(stepInsert)
            sqlite3_bind_int(stepInsert, 1, Int32(rec.stepIdx))
            _ = stepMetadata.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stepInsert, 2, ptr.baseAddress, Int32(stepMetadata.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(stepInsert), SQLITE_DONE)

            sqlite3_reset(genInsert)
            sqlite3_bind_int(genInsert, 1, Int32(rec.genIdx))
            _ = genBlob.withUnsafeBytes { ptr in
                sqlite3_bind_blob(genInsert, 2, ptr.baseAddress, Int32(genBlob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            XCTAssertEqual(sqlite3_step(genInsert), SQLITE_DONE)
        }
    }

    private func encodeUsageMessage(
        input: Int64,
        output: Int64,
        cached: Int64,
        responseID: String,
        thinking: Int64
    ) -> Data {
        var data = Data()
        data.append(encodeFieldVarint(2, UInt64(input)))
        data.append(encodeFieldVarint(3, UInt64(output)))
        data.append(encodeFieldVarint(5, UInt64(cached)))
        data.append(encodeFieldBytes(7, Data(responseID.utf8)))
        data.append(encodeFieldVarint(9, UInt64(thinking)))
        return data
    }

    private func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private func encodeFieldVarint(_ field: Int, _ value: UInt64) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 0))
        out.append(encodeVarint(value))
        return out
    }

    private func encodeFieldBytes(_ field: Int, _ payload: Data) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 2))
        out.append(encodeVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }
}
