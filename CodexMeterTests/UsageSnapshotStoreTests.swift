// 验证主应用与小组件共用的快照在多份缓存和新旧格式下都能读取。
import XCTest
@testable import CodexMeterShared

extension UsageSnapshotStoreTests {
    /// 用旧版认识的两个来源值读取新版落盘数据，同时验证新版能还原完整 CLI 来源。
    func testCLIQuotaCacheSupportsLegacyReader() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = UsageSnapshotStore(appGroupIdentifier: "", fallbackDirectory: directory)
        let time = Date(timeIntervalSince1970: 1_779_940_000)
        let codex = RateLimitSnapshot(
            limitId: "codex", limitName: nil,
            primary: RateLimitWindow(usedPercent: 34, windowDurationMins: 300, resetsAt: nil),
            secondary: nil, credits: nil, planType: nil, rateLimitReachedType: nil
        )
        let group = GeminiQuotaGroup(id: "gemini-models", title: "Gemini Models", windows: [
            GeminiQuotaWindow(bucketId: "gemini-5h", title: "5 小时", remainingFraction: 0.25)
        ])

        for source in [GeminiModelsUsageSource.antigravityCLI, .geminiMacCLI, .googleOAuth] {
            let snapshot = UsageSnapshot(
                fetchedAt: time, rateLimits: codex,
                geminiModels: GeminiModelsSnapshot(fetchedAt: time, source: source, groups: [group])
            )
            try store.save(snapshot)

            let data = try Data(contentsOf: store.snapshotURL())
            let legacy = try JSONDecoder().decode(LegacyUsageSnapshot.self, from: data)
            XCTAssertEqual(legacy.rateLimits.primary?.remainingPercent, 66)
            XCTAssertEqual(legacy.geminiModels?.source, source == .googleOAuth ? .googleOAuth : .antigravityLocal)
            XCTAssertEqual(legacy.geminiModels?.groups.first?.windows.first?.remainingPercent, 25)
            XCTAssertEqual(try store.load(), snapshot)
        }
    }

    /// 假设以后新增来源值和统计块形状，可选扩展失效时核心窗口仍可读取。
    func testUnknownSourceValuesAndOptionalSectionsAreIsolated() throws {
        let decoder = JSONDecoder()
        let future = Data(#"""
        {
          "fetchedAt": 0, "rateLimits": {"primary": {"usedPercent": 34}},
          "account": [], "profileStats": "future-stats", "futureField": {"new": true},
          "geminiModels": {
            "fetchedAt": 0, "source": "antigravity-local", "sourceDetail": "future-cli",
            "accountEmail": 123,
            "groups": [{"id": "gemini-models", "title": "Gemini Models", "windows": [
              {"bucketId": "gemini-5h", "title": "5 小时", "remainingFraction": 0.25, "disabled": false}
            ]}]
          }
        }
        """#.utf8)
        let snapshot = try decoder.decode(UsageSnapshot.self, from: future)
        XCTAssertEqual(snapshot.rateLimits.primary?.remainingPercent, 66)
        XCTAssertNil(snapshot.account)
        XCTAssertNil(snapshot.profileStats)
        XCTAssertEqual(snapshot.geminiModels?.source, .antigravityLocal)
        XCTAssertNil(snapshot.geminiModels?.accountEmail)
        XCTAssertEqual(snapshot.geminiModels?.groups.first?.windows.first?.remainingPercent, 25)

        let unknown = Data(String(decoding: future, as: UTF8.self)
            .replacingOccurrences(of: "antigravity-local", with: "future-provider").utf8)
        let restored = try decoder.decode(UsageSnapshot.self, from: unknown)
        XCTAssertEqual(restored.geminiModels?.source, .unknown)
        XCTAssertEqual(restored.geminiModels?.groups, snapshot.geminiModels?.groups)
        XCTAssertEqual(try decoder.decode(UsageSnapshot.self, from: JSONEncoder().encode(restored)), restored)

        let previousCLI = Data(String(decoding: future, as: UTF8.self)
            .replacingOccurrences(of: "antigravity-local", with: "antigravity-cli").utf8)
        XCTAssertEqual(try decoder.decode(UsageSnapshot.self, from: previousCLI).geminiModels?.source, .antigravityCLI)

        let incompatible = Data(#"{"fetchedAt":0,"rateLimits":{"primary":{"usedPercent":34}},"geminiModels":{}}"#.utf8)
        let codexOnly = try decoder.decode(UsageSnapshot.self, from: incompatible)
        XCTAssertEqual(codexOnly.rateLimits.primary?.remainingPercent, 66)
        XCTAssertNil(codexOnly.geminiModels)
        XCTAssertThrowsError(try decoder.decode(UsageSnapshot.self, from: Data(#"{"fetchedAt":0,"rateLimits":[]}"#.utf8)))
    }

    /// 较旧的主目录即使可读，也不能让重启时丢掉兼容目录中的最新 Antigravity 额度。
    func testLoadRestoresNewestSnapshotAcrossCacheDirectories() throws {
        let oldTime = Date(timeIntervalSince1970: 1_779_940_000)
        let newTime = oldTime.addingTimeInterval(60)
        let old = makeSnapshot(fetchedAt: oldTime)
        let new = makeSnapshot(fetchedAt: newTime, geminiFetchedAt: newTime)

        try withCacheFiles(old, new, firstModifiedAt: newTime, secondModifiedAt: oldTime) { urls in
            XCTAssertEqual(try UsageSnapshotStore.loadNewest(from: urls), new)
        }
    }

    /// Codex 的采集时间相同时，以最后写入的快照为准，包括关闭 Antigravity 后的快照。
    func testLoadRestoresLatestWriteAfterIndependentProviderUpdate() throws {
        let fetchedAt = Date(timeIntervalSince1970: 1_779_940_000)
        let updatedAt = fetchedAt.addingTimeInterval(60)
        let older = makeSnapshot(fetchedAt: fetchedAt, geminiFetchedAt: fetchedAt)
        let newer = makeSnapshot(fetchedAt: fetchedAt)

        try withCacheFiles(older, newer, firstModifiedAt: fetchedAt, secondModifiedAt: updatedAt) { urls in
            XCTAssertEqual(try UsageSnapshotStore.loadNewest(from: urls), newer)
            try Data("invalid".utf8).write(to: urls[0])
            XCTAssertEqual(try UsageSnapshotStore.loadNewest(from: urls), newer)
        }
    }

    /// 构造小型快照，显式表达 Codex 同步时间和 Antigravity 的启停或独立同步。
    private func makeSnapshot(fetchedAt: Date, geminiFetchedAt: Date? = nil) -> UsageSnapshot {
        UsageSnapshot(
            fetchedAt: fetchedAt,
            rateLimits: RateLimitSnapshot(limitId: "codex", limitName: nil, primary: nil, secondary: nil,
                                          credits: nil, planType: nil, rateLimitReachedType: nil),
            geminiModels: geminiFetchedAt.map { time in
                GeminiModelsSnapshot(fetchedAt: time, source: .geminiMacCLI, groups: [
                    GeminiQuotaGroup(id: "gemini-models", title: "Gemini Models", windows: [
                        GeminiQuotaWindow(bucketId: "gemini-5h", title: "Five Hour Limit Remaining", remainingFraction: 0.34)
                    ])
                ])
            }
        )
    }

    /// 使用隔离的主目录与兼容目录复刻部分写入，固定文件时间以消除测试执行顺序的影响。
    private func withCacheFiles(_ first: UsageSnapshot, _ second: UsageSnapshot,
                                firstModifiedAt: Date, secondModifiedAt: Date, test: ([URL]) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CodexMeterTests-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = [directory.appendingPathComponent("primary.json"), directory.appendingPathComponent("fallback.json")]
        for (path, value) in zip(paths, [(first, firstModifiedAt), (second, secondModifiedAt)]) {
            try JSONEncoder().encode(value.0).write(to: path)
            try FileManager.default.setAttributes([.modificationDate: value.1], ofItemAtPath: path.path)
        }
        try test(paths)
    }
}

/// 固定 1.3.8 的来源枚举和字段约定，避免测试随新版模型一起放宽。
private struct LegacyUsageSnapshot: Decodable {
    /// 旧版要求每份 Antigravity 快照的来源属于两个固定值之一。
    struct Gemini: Decodable {
        enum Source: String, Decodable {
            case antigravityLocal = "antigravity-local"
            case googleOAuth = "google-oauth"
        }

        let source: Source
        let groups: [GeminiQuotaGroup]
    }

    let rateLimits: RateLimitSnapshot
    let geminiModels: Gemini?
}

final class UsageSnapshotStoreTests: XCTestCase {
    func testSnapshotRoundTripsThroughFallbackDirectory() throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("CodexMeterTests-\(UUID().uuidString)", isDirectory: true)
        let store = UsageSnapshotStore(appGroupIdentifier: "", fallbackDirectory: directory)
        let snapshot = UsageSnapshot(
            fetchedAt: Date(timeIntervalSince1970: 1_779_940_000),
            rateLimits: RateLimitSnapshot(
                limitId: "codex",
                limitName: nil,
                primary: RateLimitWindow(usedPercent: 17, windowDurationMins: 300, resetsAt: 1_779_949_290),
                secondary: RateLimitWindow(usedPercent: 11, windowDurationMins: 10_080, resetsAt: 1_780_392_047),
                credits: CreditsSnapshot(hasCredits: false, unlimited: false, balance: "0"),
                planType: "prolite",
                rateLimitReachedType: nil
            ),
            account: CodexAccountSnapshot(email: "user@example.com", planType: "prolite")
        )

        try store.save(snapshot)

        XCTAssertEqual(try store.load(), snapshot)
    }

    func testDefaultCacheFileAvoidsLegacySnapshotName() {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("CodexMeterTests-\(UUID().uuidString)", isDirectory: true)
        let store = UsageSnapshotStore(appGroupIdentifier: "", fallbackDirectory: directory)

        XCTAssertEqual(store.snapshotURL().lastPathComponent, "latest-snapshot-v3.json")
    }

    /// 验证 App Group 在测试或异常签名环境不可用时，仍会落回显式缓存目录完成保存。
    func testUnavailableAppGroupFallsBackToProvidedDirectory() throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("CodexMeterTests-\(UUID().uuidString)", isDirectory: true)
        let store = UsageSnapshotStore(
            appGroupIdentifier: "group.invalid.CodexMeterTests",
            fallbackDirectory: directory
        )
        let snapshot = UsageSnapshot(
            fetchedAt: Date(timeIntervalSince1970: 1_779_940_000),
            rateLimits: RateLimitSnapshot(
                limitId: "codex",
                limitName: nil,
                primary: RateLimitWindow(usedPercent: 17, windowDurationMins: 300, resetsAt: 1_779_949_290),
                secondary: RateLimitWindow(usedPercent: 11, windowDurationMins: 10_080, resetsAt: 1_780_392_047),
                credits: nil,
                planType: nil,
                rateLimitReachedType: nil
            )
        )

        try store.save(snapshot)

        XCTAssertTrue(FileManager.default.fileExists(atPath: store.snapshotURL().path))
        XCTAssertEqual(try store.load(), snapshot)
    }

    func testDeleteSnapshotRemovesCachedSnapshotAndIgnoresMissingFile() throws {
        let directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("CodexMeterTests-\(UUID().uuidString)", isDirectory: true)
        let store = UsageSnapshotStore(appGroupIdentifier: "", fallbackDirectory: directory)
        let snapshot = UsageSnapshot(
            fetchedAt: Date(timeIntervalSince1970: 1_779_940_000),
            rateLimits: RateLimitSnapshot(
                limitId: "codex",
                limitName: nil,
                primary: RateLimitWindow(usedPercent: 17, windowDurationMins: 300, resetsAt: 1_779_949_290),
                secondary: RateLimitWindow(usedPercent: 11, windowDurationMins: 10_080, resetsAt: 1_780_392_047),
                credits: nil,
                planType: nil,
                rateLimitReachedType: nil
            )
        )
        try store.save(snapshot)

        try store.deleteSnapshot()
        try store.deleteSnapshot()

        XCTAssertNil(try store.load())
    }
}
