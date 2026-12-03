// 本文件负责只读本机 Codex SQLite 与 automation 配置，并生成菜单和 Widget 所需的统计。

import CodexMeterShared
import Foundation
import libzstd

/// 把应用运行诊断写入统一文本文件，供设置页直接打开排查；日志不记录会话正文。
final class AppDiagnosticLog: @unchecked Sendable {
    static let shared = AppDiagnosticLog()

    let fileURL: URL
    private let lock = NSLock()
    private let maximumFileSize: UInt64 = 1_048_576

    var directoryURL: URL {
        fileURL.deletingLastPathComponent()
    }

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
    }

    /// 记录正常运行阶段；分类用于区分本机统计等不同模块。
    func info(_ message: String, category: String = "应用") {
        append(level: "INFO", category: category, message: message)
    }

    /// 记录允许降级的异常，不中断应用其他功能。
    func warning(_ message: String, category: String = "应用") {
        append(level: "WARN", category: category, message: message)
    }

    /// 记录导致功能无法完成的错误。
    func error(_ message: String, category: String = "应用") {
        append(level: "ERROR", category: category, message: message)
    }

    /// 确保日志文件存在，供设置页在尚无记录时也能正常打开。
    func prepareFile() {
        lock.lock()
        defer { lock.unlock() }
        try? prepareFileLocked()
    }

    /// 串行追加单行日志；超过 1 MB 时直接从新文件开始，避免长期轮询无限占用磁盘。
    private func append(level: String, category: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        do {
            try prepareFileLocked()
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            if (attributes[.size] as? NSNumber)?.uint64Value ?? 0 >= maximumFileSize {
                try Data().write(to: fileURL, options: .atomic)
            }
            let cleanMessage = message.replacingOccurrences(of: "\n", with: " ")
            let cleanCategory = category.replacingOccurrences(of: "\n", with: " ")
            let line = "[\(Self.timestamp())] [\(level)] [\(cleanCategory)] \(cleanMessage)\n"
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
        } catch {
            // 日志自身失败不能影响额度刷新或本机统计读取。
        }
    }

    /// 创建日志目录和空文件，不覆盖已有诊断记录。
    private func prepareFileLocked() throws {
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            try Data().write(to: fileURL, options: .atomic)
        }
    }

    /// 返回用户级 Application Support 下的稳定日志位置。
    private static func defaultFileURL() -> URL {
        if Bundle.main.bundleURL.pathExtension == "xctest"
            || Bundle.main.bundleIdentifier?.localizedCaseInsensitiveContains("xctest") == true
        {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("CodexMeterTests", isDirectory: true)
                .appendingPathComponent("CodexMeter.log")
        }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return root
            .appendingPathComponent("CodexMeter", isDirectory: true)
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("CodexMeter.log")
    }

    /// 生成带时区的稳定时间戳，方便跨电脑比对刷新时点。
    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}

/// 描述应用内存中的完整本机统计；任务标题不会写入共享快照。
struct LocalCodexUsageSnapshot: Sendable {
    let summary: LocalCodexUsageSummary
    let taskBoard: LocalCodexTaskBoard
}

/// 定义今日任务的展示分类。
enum LocalCodexTaskKind: String, Sendable {
    case active
    case pending
    case scheduled
    case done
}

/// 描述一条仅在应用内存展示的本机任务。
struct LocalCodexTaskItem: Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String?
    let kind: LocalCodexTaskKind
    let updatedAt: Date
    let tokens: Int64
}

/// 保存今日任务条目并提供四类计数。
struct LocalCodexTaskBoard: Sendable {
    let items: [LocalCodexTaskItem]
    private let fallbackCounts: LocalCodexTaskCounts?

    var activeCount: Int { fallbackCounts?.active ?? count(.active) }
    var pendingCount: Int { fallbackCounts?.pending ?? count(.pending) }
    var scheduledCount: Int { fallbackCounts?.scheduled ?? count(.scheduled) }
    var doneCount: Int { fallbackCounts?.done ?? count(.done) }

    /// 使用实时任务条目计数；仅恢复共享缓存时才传入不含标题的汇总计数。
    init(items: [LocalCodexTaskItem], fallbackCounts: LocalCodexTaskCounts? = nil) {
        self.items = items
        self.fallbackCounts = fallbackCounts
    }

    /// 返回指定分类的任务数量。
    private func count(_ kind: LocalCodexTaskKind) -> Int {
        items.lazy.filter { $0.kind == kind }.count
    }
}

/// 使用系统 sqlite3 只读汇总 Codex 状态库；任一读取失败都返回 nil，不影响网络额度刷新。
struct LocalCodexUsageReader: Sendable {
    typealias Query = @Sendable (URL, String) -> Data?
    private static let diagnosticCategory = "本机统计"

    private let now: @Sendable () -> Date
    private let databaseURL: URL?
    private let sessionIndexURL: URL?
    private let automationFiles: [URL]
    private let diagnostics: AppDiagnosticLog
    private let usageCacheURL: URL
    private let pricingStore: LocalCodexPricingStore?
    private let query: Query

    /// 注入只读数据源；显式数据库默认不联网，调用方可传入价格仓库启用刷新。
    init(
        now: @escaping @Sendable () -> Date = Date.init,
        databaseURL: URL? = nil,
        sessionIndexURL: URL? = nil,
        automationFiles: [URL]? = nil,
        diagnostics: AppDiagnosticLog = .shared,
        usageCacheURL: URL? = nil,
        pricingStore: LocalCodexPricingStore? = nil,
        query: @escaping Query = LocalCodexUsageReader.runQuery
    ) {
        self.now = now
        self.databaseURL = databaseURL ?? Self.defaultDatabaseURL()
        self.sessionIndexURL = sessionIndexURL
            ?? (databaseURL?.deletingLastPathComponent().appendingPathComponent("session_index.jsonl"))
            ?? Self.defaultSessionIndexURL()
        self.automationFiles = automationFiles ?? Self.defaultAutomationFiles()
        self.diagnostics = diagnostics
        self.usageCacheURL = usageCacheURL
            ?? diagnostics.directoryURL.appendingPathComponent("LocalUsageCache.json")
        self.pricingStore = pricingStore ?? (databaseURL == nil ? .shared : nil)
        self.query = query
    }

    /// 在后台读取统计；数据库缺失、schema 不兼容或 sqlite3 执行失败时返回 nil。
    func load() async -> LocalCodexUsageSnapshot? {
        diagnostics.info(
            "开始读取本机统计；应用版本=\(Self.applicationVersionDescription())",
            category: Self.diagnosticCategory
        )
        let pricing = await pricingStore?.snapshot(now: now()) ?? LocalCodexPricingCatalog()
        var snapshot = await Task.detached(priority: .utility) {
            loadSynchronously(pricing: pricing)
        }.value
        if let pricingStore, snapshot?.summary.pricingStatus?.unpricedModels.isEmpty == false {
            let refreshed = await pricingStore.snapshot(now: now(), retryUnknown: true)
            if refreshed != pricing {
                snapshot = await Task.detached(priority: .utility) {
                    loadSynchronously(pricing: refreshed)
                }.value
            }
        }
        if snapshot == nil {
            diagnostics.error("本机统计读取结束：未生成可用快照", category: Self.diagnosticCategory)
        }
        return snapshot
    }

    /// 执行聚合查询并组装内存快照；价格使用本次冻结的目录，避免一次聚合混入不同版本。
    private func loadSynchronously(pricing: LocalCodexPricingCatalog) -> LocalCodexUsageSnapshot? {
        guard let databaseURL else {
            let candidates = Self.databaseCandidates().map(\.path).joined(separator: "；")
            diagnostics.error("未找到 Codex 状态库；已检查=\(candidates)", category: Self.diagnosticCategory)
            return nil
        }
        guard FileManager.default.fileExists(atPath: databaseURL.path) else {
            diagnostics.error("Codex 状态库不存在；路径=\(databaseURL.path)", category: Self.diagnosticCategory)
            return nil
        }
        guard FileManager.default.isReadableFile(atPath: databaseURL.path) else {
            diagnostics.error("Codex 状态库不可读；请检查文件权限；路径=\(databaseURL.path)", category: Self.diagnosticCategory)
            return nil
        }
        diagnostics.info("使用 Codex 状态库；路径=\(databaseURL.path)", category: Self.diagnosticCategory)
        let fetchedAt = now()
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: fetchedAt)
        let sevenDayStart = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
        let historyStart = calendar.date(byAdding: .day, value: -364, to: todayStart) ?? sevenDayStart
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: fetchedAt)) ?? todayStart
        let activeStart = fetchedAt.addingTimeInterval(-2 * 60 * 60)
        let sessionTitles = sessionTitlesByThreadID()

        guard let totals: [TotalsRow] = rows(
            for: totalsSQL(),
            databaseURL: databaseURL,
            context: "总览"
        ) else { return nil }
        guard let total = totals.first else {
            diagnostics.error("总览查询未返回聚合行；数据库 schema 可能不兼容", category: Self.diagnosticCategory)
            return nil
        }
        guard let usageSources: [UsageSourceRow] = rows(
            for: usageSourcesSQL(),
            databaseURL: databaseURL,
            context: "用量事件索引"
        ) else { return nil }
        let usage = aggregateUsage(
            sources: usageSources,
            historyStart: historyStart,
            sevenDayStart: sevenDayStart,
            todayStart: todayStart,
            monthStart: monthStart,
            pricing: pricing,
            calendar: calendar
        )
        guard let openRows: [TaskRow] = rows(
            for: openTasksSQL(todayStart: todayStart),
            databaseURL: databaseURL,
            context: "未归档任务"
        ) else { return nil }
        guard let doneRows: [TaskRow] = rows(
            for: doneTasksSQL(todayStart: todayStart),
            databaseURL: databaseURL,
            context: "已归档任务"
        ) else { return nil }

        let mappedProjects = usage.projects.map { Self.projectUsage(from: $0) }
        let sortedProjects = mappedProjects.sorted { left, right in
            if left.tokens == right.tokens { return left.name < right.name }
            return left.tokens > right.tokens
        }
        let projects = Array(sortedProjects.prefix(5))
        let openTasks = openRows.map { row in
            task(
                from: row,
                kind: Date(timeIntervalSince1970: row.updatedAt) >= activeStart ? .active : .pending,
                sessionTitles: sessionTitles
            )
        }
        let completedTasks = doneRows.map { task(from: $0, kind: .done, sessionTitles: sessionTitles) }
        let threadTasks = openTasks + completedTasks
        let taskBoard = LocalCodexTaskBoard(items: Self.sortedTasks(threadTasks + automationTasks()))
        let summary = LocalCodexUsageSummary(
            fetchedAt: fetchedAt,
            todayTokens: usage.todayTokens,
            sevenDayTokens: usage.sevenDayTokens,
            lifetimeTokens: usage.lifetimeTokens,
            threadCount: total.threadCount,
            projects: projects,
            taskCounts: LocalCodexTaskCounts(
                active: taskBoard.activeCount,
                pending: taskBoard.pendingCount,
                scheduled: taskBoard.scheduledCount,
                done: taskBoard.doneCount
            ),
            dailyBuckets: Self.dailyBuckets(
                from: usage.dailyRows,
                endingAt: todayStart,
                calendar: calendar
            ),
            monthCost: usage.monthCost,
            hasIncompleteUsage: usage.hasIncompleteUsage ? true : nil,
            pricingStatus: usage.pricingStatus
        )
        diagnostics.info(
            "本机统计读取成功；线程=\(total.threadCount)；项目=\(projects.count)；日聚合=\(usage.dailyRows.count)；事件会话=\(usageSources.count)",
            category: Self.diagnosticCategory
        )
        return LocalCodexUsageSnapshot(summary: summary, taskBoard: taskBoard)
    }

    /// 将稀疏事件日聚合补成连续一年，供 52 周活动图使用；费用只展示已完整识别模型价格的日期。
    private static func dailyBuckets(
        from rows: [DailyUsageRow],
        endingAt endDate: Date,
        calendar: Calendar
    ) -> [LocalCodexDailyUsageBucket] {
        let rowsByDay = Dictionary(uniqueKeysWithValues: rows.map { ($0.day, $0) })
        let identifierFormatter = DateFormatter()
        identifierFormatter.calendar = calendar
        identifierFormatter.locale = Locale(identifier: "en_US_POSIX")
        identifierFormatter.timeZone = calendar.timeZone
        identifierFormatter.dateFormat = "yyyy-MM-dd"
        let labelFormatter = DateFormatter()
        labelFormatter.calendar = calendar
        labelFormatter.locale = Locale(identifier: "en_US_POSIX")
        labelFormatter.timeZone = calendar.timeZone
        labelFormatter.dateFormat = "MM/dd"

        return (0..<365).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: offset - 364, to: endDate) else { return nil }
            let identifier = identifierFormatter.string(from: date)
            let row = rowsByDay[identifier]
            return LocalCodexDailyUsageBucket(
                id: identifier,
                label: labelFormatter.string(from: date),
                tokens: row?.tokens ?? 0,
                estimatedCostUSD: row?.estimatedCostUSD
            )
        }
    }

    /// 从 rollout 增量事件统一生成时间段、项目和费用统计；无法解析的日志跳过后继续输出可用数据。
    private func aggregateUsage(
        sources: [UsageSourceRow],
        historyStart: Date,
        sevenDayStart: Date,
        todayStart: Date,
        monthStart: Date,
        pricing: LocalCodexPricingCatalog,
        calendar: Calendar
    ) -> LocalUsageAggregation {
        let dayFormatter = Self.dayFormatter(calendar: calendar)
        let fractionalTimestampFormatter = ISO8601DateFormatter()
        fractionalTimestampFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestampFormatter = ISO8601DateFormatter()
        let historyDay = dayFormatter.string(from: historyStart)
        let sevenDay = dayFormatter.string(from: sevenDayStart)
        let today = dayFormatter.string(from: todayStart)
        let monthDay = dayFormatter.string(from: monthStart)
        var cache = loadUsageCache(timeZoneIdentifier: calendar.timeZone.identifier)
        let sources = allUsageSources(indexed: sources, cache: cache)
        let multipleRolloutThreads = Set(Dictionary(grouping: sources, by: \.threadID).filter { $0.value.count > 1 }.keys)
        var sourcesByThreadID: [String: UsageSourceRow] = [:]
        var forkParentIDByPath: [String: String] = [:]
        for source in sources {
            if sourcesByThreadID[source.threadID] == nil { sourcesByThreadID[source.threadID] = source }
            if let parentID = cache.sessions[source.rolloutPath]?.parentID
                ?? autoreleasepool(invoking: { Self.forkParentID(at: URL(fileURLWithPath: source.rolloutPath)) }) {
                forkParentIDByPath[source.rolloutPath] = parentID
            }
        }
        let missingForkParents = forkParentIDByPath.values.filter { sourcesByThreadID[$0] == nil }
        if !missingForkParents.isEmpty {
            diagnostics.warning(
                "fork 父会话缺失，按子会话原始事件继续统计；缺失父会话=\(Set(missingForkParents).count)",
                category: Self.diagnosticCategory
            )
        }
        let availableForkParentIDByPath = forkParentIDByPath.filter { sourcesByThreadID[$0.value] != nil }
        let forkEventPaths = Set(
            availableForkParentIDByPath.flatMap { childPath, parentID in
                [childPath, sourcesByThreadID[parentID]!.rolloutPath]
            }
        )
        var incompletePaths: [String] = []
        var sqliteLifetimeFallbackPaths = Set<String>()

        for source in sources {
            let url = URL(fileURLWithPath: source.rolloutPath)
            guard let entry = autoreleasepool(invoking: { Self.updatedUsageCacheEntry(
                at: url,
                previous: cache.sessions[source.rolloutPath],
                collectEvents: forkEventPaths.contains(source.rolloutPath) || multipleRolloutThreads.contains(source.threadID),
                historyDay: historyDay,
                dayFormatter: dayFormatter,
                fractional: fractionalTimestampFormatter,
                timestamp: timestampFormatter
            ) }) else {
                incompletePaths.append(source.rolloutPath)
                if source.tokensUsed > 0, cache.sessions[source.rolloutPath]?.lifetimeUsage.total ?? 0 == 0 {
                    sqliteLifetimeFallbackPaths.insert(source.rolloutPath)
                }
                continue
            }
            cache.sessions[source.rolloutPath] = entry
            cache.sessions[source.rolloutPath]?.source = source
            cache.sessions[source.rolloutPath]?.parentID = forkParentIDByPath[source.rolloutPath]
            if source.tokensUsed > 0, entry.lifetimeUsage.isZero {
                incompletePaths.append(source.rolloutPath)
                sqliteLifetimeFallbackPaths.insert(source.rolloutPath)
            }
        }
        saveUsageCache(cache)
        if !incompletePaths.isEmpty {
            diagnostics.warning(
                "rollout 用量事件不完整，按可解析事件继续统计；缺失会话=\(incompletePaths.count)",
                category: Self.diagnosticCategory
            )
        }
        let incompleteForkPaths = sqliteLifetimeFallbackPaths.intersection(forkParentIDByPath.keys)
        if !incompleteForkPaths.isEmpty {
            diagnostics.warning(
                "fork rollout 不完整，累计仅采用已解析事件；会话=\(incompleteForkPaths.count)",
                category: Self.diagnosticCategory
            )
        }
        let forkExclusions = Self.forkExclusions(
            parentIDByChildPath: availableForkParentIDByPath,
            sourcesByThreadID: sourcesByThreadID,
            cache: cache
        )

        var daily: [String: SessionTokenUsage] = [:]
        var dailyCosts: [String: Double] = [:]
        var unpricedDays = Set<String>()
        var unpricedModels = Set<String>()
        var priceSources = Set<String>()
        var projects: [String: ProjectAccumulator] = [:]
        var pricedMonthUsage = SessionTokenUsage.zero
        var monthCost = 0.0
        var monthSessionCount = 0
        var pricedMonthSessionCount = 0
        var lifetimeTokens: Int64 = 0
        var seenResponses = Set<String>()
        var seenLegacy: [String: Set<LegacyUsageIdentity>] = [:]
        var fallbackThreads = Set<String>()

        for source in sources {
            let entry = cache.sessions[source.rolloutPath]
            let exclusion = forkExclusions[source.rolloutPath] ?? .zero
            var duplicates = SessionTokenUsage.zero
            var duplicateResponses = Set<String>()
            var duplicateSequences = Set<Int>()
            if let entry {
                let inheritedIDs = Set(entry.events.prefix(exclusion.prefixLength).compactMap(\.responseID))
                for (id, usage) in entry.responseUsage ?? [:] where !inheritedIDs.contains(id) {
                    if !seenResponses.insert(id).inserted { duplicateResponses.insert(id); duplicates.add(usage) }
                }
                if multipleRolloutThreads.contains(source.threadID) {
                    for event in entry.events where event.sequence >= exclusion.prefixLength && event.responseID == nil {
                        guard let timestamp = event.timestamp else { continue }
                        let key = LegacyUsageIdentity(timestamp: timestamp, identity: event.identity)
                        if !seenLegacy[source.threadID, default: []].insert(key).inserted {
                            duplicateSequences.insert(event.sequence)
                            duplicates.add(event.usage)
                        }
                    }
                }
            }
            // SQLite 只有会话总量，没有逐日拆分；rollout 不完整时只兜底累计值，时间趋势仍使用可解析事件。
            if sqliteLifetimeFallbackPaths.contains(source.rolloutPath) {
                if incompleteForkPaths.contains(source.rolloutPath) {
                    lifetimeTokens += entry?.lifetimeUsage.subtracting(exclusion.lifetimeUsage).subtracting(duplicates).total ?? 0
                } else if fallbackThreads.insert(source.threadID).inserted {
                    lifetimeTokens += source.tokensUsed
                }
            } else if let entry {
                lifetimeTokens += entry.lifetimeUsage.subtracting(exclusion.lifetimeUsage).subtracting(duplicates).total
            }
            guard let entry else { continue }
            var sourceSevenDayUsage = SessionTokenUsage.zero
            var sourceMonthUsage = SessionTokenUsage.zero
            var sourceMonthPricedUsage = SessionTokenUsage.zero
            var sourceMonthCost = 0.0
            var sourceMonthFullyPriced = true
            for event in entry.recentEvents where event.sequence >= exclusion.prefixLength {
                guard !duplicateSequences.contains(event.sequence),
                      event.responseID.map({ !duplicateResponses.contains($0) }) ?? true else { continue }
                guard let day = event.day, day >= historyDay, day <= today else { continue }
                daily[day, default: .zero].add(event.usage)
                let model = event.model ?? source.model
                let price = pricing.price(for: model, on: day)
                if let price, let cost = Self.estimatedCost(for: event.usage, price: price, serviceTier: event.serviceTier, model: model, on: day) {
                    priceSources.insert(price.source)
                    dailyCosts[day, default: 0] += cost
                    if day >= monthDay {
                        sourceMonthCost += cost
                        sourceMonthPricedUsage.add(event.usage)
                    }
                } else if event.usage.total > 0 {
                    unpricedDays.insert(day)
                    unpricedModels.insert(model)
                    if day >= monthDay { sourceMonthFullyPriced = false }
                }
                if day >= sevenDay { sourceSevenDayUsage.add(event.usage) }
                if day >= monthDay { sourceMonthUsage.add(event.usage) }
            }
            if sourceSevenDayUsage.total > 0 {
                projects[source.cwd, default: .init()].add(
                    tokens: sourceSevenDayUsage.total,
                    threadID: source.threadID
                )
            }
            if sourceMonthUsage.total > 0 {
                monthSessionCount += 1
                if sourceMonthFullyPriced {
                    pricedMonthSessionCount += 1
                }
                if sourceMonthPricedUsage.total > 0 {
                    pricedMonthUsage.add(sourceMonthPricedUsage)
                    monthCost += sourceMonthCost
                }
            }
        }

        let dailyRows = daily.map { day, usage in
            DailyUsageRow(
                day: day,
                tokens: usage.total,
                estimatedCostUSD: unpricedDays.contains(day) ? nil : dailyCosts[day]
            )
        }.sorted { $0.day < $1.day }
        let projectRows = projects.map { cwd, value in
            ProjectRow(cwd: cwd, tokens: value.tokens, threadCount: value.threadIDs.count)
        }
        let trustedMonthCost = monthSessionCount > 0 && pricedMonthUsage.total > 0
            ? LocalCodexCostSummary(
                inputTokens: pricedMonthUsage.input,
                cachedInputTokens: pricedMonthUsage.cachedInput,
                outputTokens: pricedMonthUsage.output,
                estimatedCostUSD: monthCost,
                pricedSessionCount: pricedMonthSessionCount,
                sessionCount: monthSessionCount
            )
            : nil
        return LocalUsageAggregation(
            todayTokens: daily[today]?.total ?? 0,
            sevenDayTokens: daily
                .filter { $0.key >= sevenDay && $0.key <= today }
                .reduce(Int64(0)) { $0 + $1.value.total },
            lifetimeTokens: lifetimeTokens,
            projects: projectRows,
            dailyRows: dailyRows,
            monthCost: trustedMonthCost,
            hasIncompleteUsage: !incompletePaths.isEmpty
                || (monthSessionCount > 0 && pricedMonthSessionCount < monthSessionCount),
            pricingStatus: LocalCodexPricingStatus(
                sources: priceSources.sorted(),
                updatedAt: pricing.fetchedAt,
                isStale: pricing.fetchedAt.map { now().timeIntervalSince($0) > 86_400 } ?? true,
                unpricedModels: unpricedModels.sorted()
            )
        )
    }

    /// 合并 SQLite、历史缓存和会话目录；同线程旧路径也保留，由请求身份负责去重。
    private func allUsageSources(indexed: [UsageSourceRow], cache: LocalUsageCache) -> [UsageSourceRow] {
        var result: [UsageSourceRow] = []
        var paths = Set<String>()
        for var source in indexed {
            source.rolloutPath = Self.canonicalRolloutPath(source.rolloutPath)
            if paths.insert(source.rolloutPath).inserted { result.append(source) }
        }
        var candidates = Set(cache.sessions.keys)
        if let root = databaseURL?.deletingLastPathComponent() {
            var visitedRoots = Set<String>()
            for directory in ["sessions", "archived_sessions"] {
                let rawDirectoryURL = root.appendingPathComponent(directory)
                // FileManager.enumerator 不会自动穿透顶层目录软链接，先解析真实目录并按规范路径去重。
                let resolvedDirectoryURL = rawDirectoryURL.resolvingSymlinksInPath()
                guard visitedRoots.insert(resolvedDirectoryURL.standardizedFileURL.path).inserted else { continue }
                if let files = FileManager.default.enumerator(at: resolvedDirectoryURL,
                    includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for case let url as URL in files where url.path.hasSuffix(".jsonl") || url.path.hasSuffix(".jsonl.zst") {
                        candidates.insert(Self.canonicalRolloutPath(url.path))
                    }
                }
            }
        }
        let uuid = try? NSRegularExpression(pattern: "[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}")
        for path in candidates.sorted() where paths.insert(path).inserted {
            if var source = cache.sessions[path]?.source {
                source.rolloutPath = path
                result.append(source)
                continue
            }
            let url = URL(fileURLWithPath: path)
            let name = url.lastPathComponent
            let match = uuid?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name))
            let filenameID = match.flatMap { Range($0.range, in: name).map { String(name[$0]) } }
            let metadata = Self.rolloutMetadata(at: url)
            let id = filenameID ?? metadata?["id"] as? String ?? path
            let current = indexed.first { $0.threadID == id }
            result.append(UsageSourceRow(threadID: id, rolloutPath: path,
                cwd: metadata?["cwd"] as? String ?? current?.cwd ?? "",
                model: current?.model ?? "", tokensUsed: 0))
        }
        return result
    }

    /// 升级或切换时区时逐文件重建；失败项保留旧统计，绝不先清空历史。
    private func loadUsageCache(timeZoneIdentifier: String) -> LocalUsageCache {
        guard let data = try? Data(contentsOf: usageCacheURL),
              var cache = try? JSONDecoder().decode(LocalUsageCache.self, from: data)
        else { return LocalUsageCache(timeZoneIdentifier: timeZoneIdentifier) }
        var sessions: [String: SessionUsageCache] = [:]
        for (path, entry) in cache.sessions {
            let canonical = Self.canonicalRolloutPath(path)
            if let previous = sessions[canonical], previous.readOffset >= entry.readOffset { continue }
            sessions[canonical] = entry
        }
        cache.sessions = sessions
        if cache.version != LocalUsageCache.currentVersion || cache.timeZoneIdentifier != timeZoneIdentifier {
            let backup = usageCacheURL.appendingPathExtension("v\(cache.version)-before-migration")
            if !FileManager.default.fileExists(atPath: backup.path) { try? data.write(to: backup, options: .atomic) }
            for key in cache.sessions.keys { cache.sessions[key]?.parserVersion = nil }
            cache.version = LocalUsageCache.currentVersion
            cache.timeZoneIdentifier = timeZoneIdentifier
        }
        return cache
    }

    /// 原子保存已验证到文件末尾的缓存；保存失败只影响下次扫描性能，不改变本次统计结果。
    private func saveUsageCache(_ cache: LocalUsageCache) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        do {
            try FileManager.default.createDirectory(
                at: usageCacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: usageCacheURL, options: .atomic)
        } catch {
            diagnostics.warning("本机用量缓存保存失败；错误=\(error.localizedDescription)", category: Self.diagnosticCategory)
        }
    }

    /// 增量读取普通日志或原生解压 zstd；读取失败时不交付半份重建结果。
    private static func updatedUsageCacheEntry(
        at url: URL,
        previous: SessionUsageCache?,
        collectEvents: Bool,
        historyDay: String,
        dayFormatter: DateFormatter,
        fractional: ISO8601DateFormatter,
        timestamp: ISO8601DateFormatter
    ) -> SessionUsageCache? {
        let actual = rolloutURL(url)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: actual.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        let compressed = actual.pathExtension == "zst"
        let fingerprint = compressed ? "\(size)-\(attributes[.modificationDate] ?? "")" : nil
        var entry = previous ?? SessionUsageCache(collectsEvents: collectEvents)
        if entry.parserVersion != LocalUsageCache.currentVersion
            || (collectEvents && !entry.collectsEvents)
            || entry.compressedFingerprint != fingerprint
            || (!compressed && entry.readOffset > size.uint64Value) {
            entry = SessionUsageCache(collectsEvents: collectEvents)
        } else if compressed || entry.readOffset == size.uint64Value { return entry }
        var pending = Data()
        var committedOffset = entry.readOffset
        let newlineByte = Data([10])
        let usageKey = Data("\"usage\"".utf8)
        do {
            try readRollout(actual, offset: entry.readOffset) { chunk in
                pending.append(chunk)
                var start = pending.startIndex
                // Foundation 的字节搜索避免在多 GB 压缩历史上逐字节调用 Swift 下标。
                while let newline = pending.range(of: newlineByte, in: start..<pending.endIndex)?.lowerBound {
                    let line = pending[start..<newline]
                    let prefix = String(decoding: line.prefix(512), as: UTF8.self)
                    if prefix.contains("token_count") || prefix.contains("turn_context")
                        || prefix.contains("thread_settings_applied") || prefix.contains("token_usage_record")
                        || line.range(of: usageKey) != nil {
                        autoreleasepool {
                            parseUsageLine(Data(line), entry: &entry, historyDay: historyDay,
                                dayFormatter: dayFormatter, fractionalTimestampFormatter: fractional, timestampFormatter: timestamp)
                        }
                    }
                    committedOffset += UInt64(pending.distance(from: start, to: newline) + 1)
                    start = pending.index(after: newline)
                }
                if start > pending.startIndex { pending.removeSubrange(..<start) }
                return true
            }
        } catch { return nil }
        if !pending.isEmpty, (try? JSONSerialization.jsonObject(with: pending)) != nil {
            parseUsageLine(pending, entry: &entry, historyDay: historyDay,
                dayFormatter: dayFormatter, fractionalTimestampFormatter: fractional, timestampFormatter: timestamp)
            committedOffset += UInt64(pending.count)
        }
        entry.readOffset = committedOffset
        entry.parserVersion = LocalUsageCache.currentVersion
        entry.compressedFingerprint = fingerprint
        entry.recentEvents.removeAll { $0.day.map { $0 < historyDay } ?? true }
        return entry
    }

    /// 统一压缩后缀及符号链接别名，避免 /var 与 /private/var 等路径被当成两份日志。
    private static func canonicalRolloutPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let logical = url.pathExtension == "zst" ? url.deletingPathExtension() : url
        let resolved = logical.resolvingSymlinksInPath()
        // 压缩后 .jsonl 已不存在，必须单独解析仍然存在的父目录。
        return resolved.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(resolved.lastPathComponent).standardizedFileURL.path
    }

    /// SQLite 可能仍指向压缩前路径；同一路径的原文件与压缩副本只选一个。
    private static func rolloutURL(_ url: URL) -> URL {
        FileManager.default.fileExists(atPath: url.path) ? url : url.appendingPathExtension("zst")
    }

    /// 按块读取日志，回调返回 false 可提前结束元信息读取；坏帧或截断抛错。
    private static func readRollout(_ url: URL, offset: UInt64 = 0, consume: (Data) throws -> Bool) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if url.pathExtension != "zst" {
            try handle.seek(toOffset: offset)
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                if try !autoreleasepool(invoking: { try consume(chunk) }) { return }
            }
            return
        }
        guard let stream = ZSTD_createDStream() else { throw CocoaError(.fileReadUnknown) }
        defer { ZSTD_freeDStream(stream) }
        guard ZSTD_isError(ZSTD_initDStream(stream)) == 0 else { throw CocoaError(.fileReadCorruptFile) }
        var output = [UInt8](repeating: 0, count: Int(ZSTD_DStreamOutSize()))
        var remaining = 1
        while let chunk = try handle.read(upToCount: Int(ZSTD_DStreamInSize())), !chunk.isEmpty {
            let keepReading = try chunk.withUnsafeBytes { bytes -> Bool in
                var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                while input.pos < input.size {
                    let decoded = try output.withUnsafeMutableBytes { buffer -> Data in
                        var out = ZSTD_outBuffer(dst: buffer.baseAddress, size: buffer.count, pos: 0)
                        remaining = ZSTD_decompressStream(stream, &out, &input)
                        guard ZSTD_isError(remaining) == 0 else { throw CocoaError(.fileReadCorruptFile) }
                        return Data(buffer.prefix(out.pos))
                    }
                    // 每块释放 Foundation 临时对象，避免全历史扫描将数 GB 临时数据留到任务结束。
                    if !decoded.isEmpty, try !autoreleasepool(invoking: { try consume(decoded) }) { return false }
                }
                return true
            }
            if !keepReading { return }
        }
        guard remaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
    }

    /// 优先采用请求账本，token_count 仅兼容旧日志；同一请求的两种记录只计一次。
    private static func parseUsageLine(
        _ data: Data,
        entry: inout SessionUsageCache,
        historyDay: String,
        dayFormatter: DateFormatter,
        fractionalTimestampFormatter: ISO8601DateFormatter,
        timestampFormatter: ISO8601DateFormatter
    ) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let payload = object["payload"] as? [String: Any]
        let type = object["type"] as? String
        if type == "event_msg", payload?["type"] as? String == "thread_settings_applied",
           let settings = payload?["thread_settings"] as? [String: Any] {
            entry.settingsServiceTier = settings["service_tier"] as? String
            entry.activeServiceTier = entry.settingsServiceTier
            return
        }
        if type == "turn_context" {
            entry.activeModel = (payload?["model"] as? String).flatMap(normalizedModelName)
            entry.activeServiceTier = payload?["service_tier"] as? String ?? entry.settingsServiceTier
            entry.activeTurnID = payload?["turn_id"] as? String
            entry.pendingLedgerUsage = nil
            entry.pendingLedgerSequence = nil
            return
        }
        let timestamp = object["timestamp"] as? String
        var responseID: String?
        var cumulative: SessionTokenSample?
        let lastUsage: SessionTokenSample?
        var eventModel = entry.activeModel
        var responseTier: String?
        let ledger = type == "token_usage_record"
        if ledger, let usage = payload?["usage"] as? [String: Any],
           let id = payload?["response_id"] as? String, !id.isEmpty {
            responseID = id
            lastUsage = SessionTokenSample(json: usage)
            eventModel = (payload?["model"] as? String).flatMap(normalizedModelName) ?? eventModel
        } else if type == "event_msg", payload?["type"] as? String == "token_count",
                  let info = payload?["info"] as? [String: Any] {
            cumulative = (info["total_token_usage"] as? [String: Any]).map(SessionTokenSample.init(json:))
            lastUsage = (info["last_token_usage"] as? [String: Any]).map(SessionTokenSample.init(json:))
        } else if type == nil, let bare = bareUsage(in: object) {
            lastUsage = bare.sample
            eventModel = bare.model ?? eventModel
            responseTier = bare.serviceTier
        } else { return }
        let identity = SessionTokenEventIdentity(cumulative: cumulative, lastUsage: lastUsage)
        let delta: SessionTokenUsage?
        if ledger {
            guard let lastUsage, !lastUsage.hasNegativeValue else { return }
            delta = lastUsage.snapshot().nonzero
        } else {
            delta = normalizedDelta(cumulative: cumulative, lastUsage: lastUsage, latestTotal: &entry.latestTotal)
            // 即使累计没有变化，也更新镜像的身份供 fork 前缀匹配，避免账本和兼容事件双计。
            if let lastUsage, lastUsage.snapshot() == entry.pendingLedgerUsage {
                if let sequence = entry.pendingLedgerSequence {
                    if let index = entry.recentEvents.lastIndex(where: { $0.sequence == sequence }) { entry.recentEvents[index].identity = identity }
                    if let index = entry.events.lastIndex(where: { $0.sequence == sequence }) { entry.events[index].identity = identity }
                }
                entry.pendingLedgerUsage = nil
                entry.pendingLedgerSequence = nil
                return
            }
        }
        guard let delta else { return }
        if let responseID {
            entry.pendingLedgerUsage = delta
            entry.pendingLedgerSequence = nil
            guard entry.responseUsage?[responseID] == nil else { return }
            if entry.responseUsage == nil { entry.responseUsage = [:] }
            entry.responseUsage?[responseID] = delta
            // 兼容先写 token_count 后写账本的旧顺序；只升级紧邻且属于同一轮的事件。
            if let previous = entry.recentEvents.last, previous.responseID == nil,
               previous.sequence == entry.nextEventSequence - 1,
               previous.turnID == entry.activeTurnID, previous.usage == delta,
               previous.timestamp == timestamp {
                entry.recentEvents[entry.recentEvents.count - 1].responseID = responseID
                if entry.collectsEvents, !entry.events.isEmpty { entry.events[entry.events.count - 1].responseID = responseID }
                return
            }
            entry.pendingLedgerSequence = entry.nextEventSequence
        }
        entry.lifetimeUsage.add(delta)
        // 原生日历策略避免旧 ISO8601DateFormatter 为每个历史文件重复加载 ICU 符号。
        let date = timestamp.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
                ?? fractionalTimestampFormatter.date(from: $0) ?? timestampFormatter.date(from: $0)
        }
        let day = date.map(dayFormatter.string(from:)) ?? entry.recentEvents.last?.day
        let event = SessionUsageEvent(identity: identity, day: day, model: eventModel, usage: delta,
            sequence: entry.nextEventSequence,
            serviceTier: responseTier ?? (payload?["service_tier"] as? String)
                ?? (object["service_tier"] as? String) ?? entry.activeServiceTier,
            responseID: responseID, timestamp: timestamp, turnID: entry.activeTurnID)
        entry.nextEventSequence += 1
        if entry.collectsEvents { entry.events.append(event) }
        if day.map({ $0 >= historyDay }) == true { entry.recentEvents.append(event) }
    }

    /// 从命令行一次性输出的四种规范容器中提取 usage，避免把 prompt 中的任意字段误认为用量。
    private static func bareUsage(in object: [String: Any]) -> (sample: SessionTokenSample, model: String?, serviceTier: String?)? {
        let envelopes = [
            object,
            object["data"] as? [String: Any],
            object["result"] as? [String: Any],
            object["response"] as? [String: Any]
        ].compactMap { $0 }
        guard let envelope = envelopes.first(where: { $0["usage"] is [String: Any] }),
              let usage = envelope["usage"] as? [String: Any],
              let sample = SessionTokenSample(bareJSON: usage)
        else { return nil }
        let model = envelopes.lazy.compactMap {
            ($0["model"] as? String).flatMap(normalizedModelName)
                ?? ($0["model_name"] as? String).flatMap(normalizedModelName)
        }.first
        return (sample, model, envelope["service_tier"] as? String)
    }

    /// 清理日志模型名中的空白；空值保留为 nil，后续才能明确回退到 SQLite 线程模型。
    private static func normalizedModelName(_ raw: String) -> String? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    /// 按累计高水位生成可信增量；计数器重置时保留新周期首个事件，累计未增长时拒绝 last_token_usage。
    private static func normalizedDelta(
        cumulative: SessionTokenSample?,
        lastUsage: SessionTokenSample?,
        latestTotal: inout SessionTokenUsage?
    ) -> SessionTokenUsage? {
        let lastDelta = lastUsage.flatMap { sample in
            sample.hasNegativeValue ? nil : sample.snapshot().nonzero
        }
        guard let cumulative, !cumulative.hasNegativeValue else { return lastDelta }

        guard let previous = latestTotal else {
            let current = cumulative.snapshot()
            latestTotal = current
            return lastDelta ?? current.nonzero
        }
        if cumulative.looksLikeStaleRegression(comparedWith: previous, lastUsage: lastUsage) {
            return nil
        }
        if cumulative.isConfirmedReset(comparedWith: previous) {
            let current = cumulative.snapshot()
            latestTotal = current
            return lastDelta ?? current.nonzero
        }

        let observed = cumulative.snapshot(missingFrom: previous)
        let highWater = previous.componentwiseMaximum(with: observed)
        let fallback = highWater.increment(after: previous)
        latestTotal = highWater
        guard !fallback.isZero else { return nil }
        return lastDelta ?? fallback
    }

    /// 从 rollout 首个 session_meta 读取父会话；兼容直接 fork 字段和旧版子任务 source 结构。
    private static func forkParentID(at url: URL) -> String? {
        guard let payload = rolloutMetadata(at: url) else { return nil }
        if let parent = payload["forked_from_id"] as? String, !parent.isEmpty { return parent }
        let source = payload["source"] as? [String: Any]
        let subagent = source?["subagent"] as? [String: Any]
        let spawn = subagent?["thread_spawn"] as? [String: Any]
        return spawn?["parent_thread_id"] as? String
    }

    /// 只读取日志首行的会话元信息，不读取提示词；支持压缩文件。
    private static func rolloutMetadata(at url: URL) -> [String: Any]? {
        var data = Data()
        try? readRollout(rolloutURL(url)) { chunk in
            data.append(chunk)
            if let newline = data.firstIndex(of: 10) { data = Data(data[..<newline]); return false }
            return data.count < 8 * 1_024 * 1_024
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "session_meta" else { return nil }
        return object["payload"] as? [String: Any]
    }

    /// 在归一化事件序列上匹配子会话继承前缀，并返回需要排除的分日与累计用量。
    private static func forkExclusions(
        parentIDByChildPath: [String: String],
        sourcesByThreadID: [String: UsageSourceRow],
        cache: LocalUsageCache
    ) -> [String: SessionUsageExclusion] {
        var result: [String: SessionUsageExclusion] = [:]
        for (childPath, parentID) in parentIDByChildPath {
            guard let parentPath = sourcesByThreadID[parentID]?.rolloutPath,
                  let child = cache.sessions[childPath], child.collectsEvents,
                  let parent = cache.sessions[parentPath], parent.collectsEvents
            else { continue }
            let prefixLength = inheritedPrefixLength(child: child.events, parent: parent.events)
            guard prefixLength > 0 else { continue }
            var exclusion = SessionUsageExclusion(prefixLength: prefixLength)
            for event in child.events.prefix(prefixLength) {
                exclusion.lifetimeUsage.add(event.usage)
            }
            result[childPath] = exclusion
        }
        return result
    }

    /// 返回子会话开头与父会话任一连续片段的最长匹配长度，兼容旧版只复制父会话尾段的子任务日志。
    private static func inheritedPrefixLength(
        child: [SessionUsageEvent],
        parent: [SessionUsageEvent]
    ) -> Int {
        guard let firstChildEvent = child.first else { return 0 }
        // 有请求 ID 时不能仅凭相同 token 数量认定继承，否则独立请求会被误扣。
        func matches(_ lhs: SessionUsageEvent, _ rhs: SessionUsageEvent) -> Bool {
            if let left = lhs.responseID, let right = rhs.responseID { return left == right }
            return lhs.identity == rhs.identity
        }
        var longest = 0
        for parentStart in parent.indices where matches(parent[parentStart], firstChildEvent) {
            var length = 0
            while length < child.count,
                  parentStart + length < parent.count,
                  matches(child[length], parent[parentStart + length])
            {
                length += 1
            }
            longest = max(longest, length)
        }
        return longest
    }

    /// 创建跟随当前日历时区的稳定日期键格式器。
    private static func dayFormatter(calendar: Calendar) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    /// 按单次请求 token 与服务层级估算美元费用（供单测直接校验阶梯价与 Ultrafast 促销日期倍率）。
    static func estimatedCost(
        input: Int64,
        cachedInput: Int64 = 0,
        cacheWriteInput: Int64 = 0,
        output: Int64 = 0,
        price: LocalCodexPricing.Price,
        serviceTier: String?,
        model: String,
        on day: String? = nil
    ) -> Double? {
        estimatedCost(
            for: SessionTokenUsage(
                input: input,
                cachedInput: cachedInput,
                cacheWriteInput: cacheWriteInput,
                output: output,
                reasoningOutput: 0
            ),
            price: price,
            serviceTier: serviceTier,
            model: model,
            on: day
        )
    }

    /// 按请求输入阈值和明确的服务层级计价；缺少实际使用桶的单价或未知层级时返回 nil。
    /// 支持 GPT-6.2/6.1 家族的 Fast、Flex 及日期感知 Ultrafast 倍率（2027-03-01 前促销 3x，之后 6x）。
    private static func estimatedCost(
        for tokens: SessionTokenUsage,
        price: LocalCodexPricing.Price,
        serviceTier: String?,
        model: String,
        on day: String? = nil
    ) -> Double? {
        let cached = min(tokens.cachedInput, tokens.input)
        let writes = min(tokens.cacheWriteInput, tokens.input - cached)
        let uncached = tokens.input - cached - writes
        let long = price.thresholdTokens.map { tokens.input > $0 } == true
        let inputRate = long ? price.inputAboveThreshold ?? price.inputPerMillion : price.inputPerMillion
        let cachedRate = long ? price.cachedInputAboveThreshold : price.cachedInputPerMillion
        let writeRate = long ? price.cacheWriteAboveThreshold : price.cacheWritePerMillion
        let outputRate = long ? price.outputAboveThreshold ?? price.outputPerMillion : price.outputPerMillion
        guard cached == 0 || cachedRate != nil, writes == 0 || writeRate != nil else { return nil }
        let normalized = LocalCodexPricingCatalog.key(model)
        let modern = [
            "gpt-6-astra", "gpt-6-sol", "gpt-6-luna",
            "gpt-6.1-sol", "gpt-6.1-terra",
            "gpt-6.2-astra", "gpt-6.2-sol"
        ].contains(normalized)
        let multiplier: Double
        switch serviceTier?.lowercased() {
        case nil, "", "default", "standard", "auto": multiplier = 1
        case "priority", "fast":
            guard modern || (["gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna"].contains(normalized) && !long) else { return nil }
            multiplier = 2
        case "flex", "batch":
            guard modern else { return nil }
            multiplier = 0.5
        case "ultrafast":
            if ["gpt-6.1-sol", "gpt-6-astra"].contains(normalized) {
                multiplier = 6
            } else if ["gpt-6.2-sol", "gpt-6.2-astra"].contains(normalized) {
                // GPT-6.2 官方 Ultrafast 促销倍率在 2027-03-01 前为 3x，之后恢复 6x。
                multiplier = (day ?? "9999-12-31") < "2027-03-01" ? 3 : 6
            } else {
                return nil
            }
        default: return nil
        }
        let cost = (Double(uncached) * inputRate + Double(cached) * (cachedRate ?? 0)
            + Double(writes) * (writeRate ?? 0) + Double(tokens.output) * outputRate) / 1_000_000 * multiplier
        return cost.isFinite ? cost : nil
    }

    /// 将 JSON 数字安全转换为非负 Int64。
    fileprivate static func int64(_ value: Any?) -> Int64 {
        max(0, (value as? NSNumber)?.int64Value ?? 0)
    }

    /// 解码 sqlite3 的 JSON 行；上下文只用于日志标识，不写入查询结果或会话正文。
    private func rows<Row: Decodable>(for sql: String, databaseURL: URL, context: String) -> [Row]? {
        guard let data = query(databaseURL, sql) else {
            diagnostics.error("\(context)查询失败；数据库=\(databaseURL.path)", category: Self.diagnosticCategory)
            return nil
        }
        // sqlite3 -json 在查询零行时输出空字节；这是合法空集合，不应让整份统计失败。
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D }) {
            return []
        }
        do {
            return try JSONDecoder().decode([Row].self, from: data)
        } catch {
            diagnostics.error("\(context)结果解析失败；错误=\(error.localizedDescription)", category: Self.diagnosticCategory)
            return nil
        }
    }

    /// 将 SQLite 项目行收敛为不包含完整路径的共享摘要。
    private static func projectUsage(from row: ProjectRow) -> LocalCodexProjectUsage {
        let path = row.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = path.isEmpty ? "未归类" : URL(fileURLWithPath: path).lastPathComponent
        let displayName = name.isEmpty ? "未归类" : name
        return LocalCodexProjectUsage(
            id: "\(displayName):\(row.tokens):\(row.threadCount)",
            name: displayName,
            tokens: row.tokens,
            threadCount: row.threadCount
        )
    }

    /// 将线程行转换为菜单任务，优先使用侧边栏标题索引，再回退 SQLite 标题和 preview。
    private func task(
        from row: TaskRow,
        kind: LocalCodexTaskKind,
        sessionTitles: [String: String]
    ) -> LocalCodexTaskItem {
        let indexedTitle = sessionTitles[row.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = row.preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = row.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalCodexTaskItem(
            id: row.id,
            title: indexedTitle.isEmpty ? (title.isEmpty ? preview : title) : indexedTitle,
            detail: cwd.isEmpty ? nil : URL(fileURLWithPath: cwd).lastPathComponent,
            kind: kind,
            updatedAt: Date(timeIntervalSince1970: row.updatedAt),
            tokens: max(0, row.tokens)
        )
    }

    /// 逐行解析会话索引；重复 id 以后写入的标题为准，与 Codex 侧边栏保持一致。
    private func sessionTitlesByThreadID() -> [String: String] {
        guard let sessionIndexURL else { return [:] }
        let data: Data
        do {
            data = try Data(contentsOf: sessionIndexURL)
        } catch {
            diagnostics.warning("会话名称索引读取失败；路径=\(sessionIndexURL.path)；错误=\(error.localizedDescription)", category: Self.diagnosticCategory)
            return [:]
        }
        let decoder = JSONDecoder()
        var titles: [String: String] = [:]
        for line in data.split(separator: 0x0A) {
            guard let row = try? decoder.decode(SessionIndexRow.self, from: Data(line)),
                  !row.threadName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            titles[row.id] = row.threadName
        }
        return titles
    }

    /// 解析 ACTIVE automation 的简单键值，复杂 TOML 语法留给 Codex 自身处理。
    private func automationTasks() -> [LocalCodexTaskItem] {
        automationFiles.compactMap { url in
            let contents: String
            do {
                contents = try String(contentsOf: url, encoding: .utf8)
            } catch {
                diagnostics.warning("自动化配置读取失败；路径=\(url.path)；错误=\(error.localizedDescription)", category: Self.diagnosticCategory)
                return nil
            }
            let values = Self.simpleKeyValues(contents)
            guard values["status"]?.uppercased() == "ACTIVE" else {
                return nil
            }
            let title = values["name"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now()
            return LocalCodexTaskItem(
                id: "automation:\(url.deletingLastPathComponent().lastPathComponent)",
                title: title?.isEmpty == false ? title! : url.deletingLastPathComponent().lastPathComponent,
                detail: values["rrule"] ?? values["schedule"],
                kind: .scheduled,
                updatedAt: modifiedAt,
                tokens: 0
            )
        }
    }

    /// 仅解析 automation.toml 需要的顶层 key=value，忽略注释和未知字段。
    private static func simpleKeyValues(_ contents: String) -> [String: String] {
        contents.split(whereSeparator: \.isNewline).reduce(into: [:]) { result, line in
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1]
                .split(separator: "#", maxSplits: 1).first.map(String.init)?
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'")) ?? ""
            if !key.isEmpty { result[key] = value }
        }
    }

    /// 按进行中、待处理、定时、完成排序，同类任务按更新时间倒序。
    private static func sortedTasks(_ tasks: [LocalCodexTaskItem]) -> [LocalCodexTaskItem] {
        let order: [LocalCodexTaskKind: Int] = [.active: 0, .pending: 1, .scheduled: 2, .done: 3]
        return tasks.sorted {
            let left = order[$0.kind, default: 4]
            let right = order[$1.kind, default: 4]
            return left == right ? $0.updatedAt > $1.updatedAt : left < right
        }
    }

    /// 定位 CODEX_HOME 或默认 ~/.codex 下当前使用的状态库。
    private static func defaultDatabaseURL() -> URL? {
        databaseCandidates().first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 返回当前支持的状态库候选路径，日志沿用同一列表避免诊断与实际读取不一致。
    private static func databaseCandidates() -> [URL] {
        let home = codexHomeURL()
        return [
            home.appendingPathComponent("state_5.sqlite"),
            home.appendingPathComponent("sqlite/state_5.sqlite")
        ]
    }

    /// 定位 Codex 侧边栏使用的会话名称索引。
    private static func defaultSessionIndexURL() -> URL {
        codexHomeURL().appendingPathComponent("session_index.jsonl")
    }

    /// 枚举 automations 的直接子目录配置文件，避免递归扫描无关内容。
    private static func defaultAutomationFiles() -> [URL] {
        let directory = codexHomeURL().appendingPathComponent("automations", isDirectory: true)
        let children = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return children.map { $0.appendingPathComponent("automation.toml") }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// 返回环境变量指定的 Codex 根目录，未设置时使用用户主目录。
    private static func codexHomeURL() -> URL {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }

    /// 使用系统 sqlite3 的只读 JSON 输出执行查询，失败时不抛出到刷新链路。
    private static func runQuery(databaseURL: URL, sql: String) -> Data? {
        let executable = ["/usr/bin/sqlite3", "/opt/homebrew/bin/sqlite3", "/usr/local/bin/sqlite3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let executable else {
            AppDiagnosticLog.shared.error("未找到可执行的 sqlite3", category: Self.diagnosticCategory)
            return nil
        }

        for attempt in 0...1 {
            do {
                let result = try runQueryAttempt(executable: executable, databaseURL: databaseURL, sql: sql)
                guard result.terminationStatus != 0 else { return result.data }
                if attempt == 0,
                   shouldRetrySQLite(
                       terminationStatus: result.terminationStatus,
                       errorText: result.errorText
                   ) {
                    AppDiagnosticLog.shared.warning(
                        "sqlite3 暂时无法打开状态库；200毫秒后重试",
                        category: Self.diagnosticCategory
                    )
                    Thread.sleep(forTimeInterval: 0.2)
                    continue
                }
                AppDiagnosticLog.shared.error(
                    "sqlite3 执行失败；状态=\(result.terminationStatus)；错误=\(result.errorText.isEmpty ? "无详细信息" : result.errorText)",
                    category: Self.diagnosticCategory
                )
                return nil
            } catch {
                AppDiagnosticLog.shared.error(
                    "sqlite3 启动失败；错误=\(error.localizedDescription)",
                    category: Self.diagnosticCategory
                )
                return nil
            }
        }
        return nil
    }

    /// 执行单次 sqlite3 子进程，把退出状态和错误文本交给上层判断是否重试。
    private static func runQueryAttempt(
        executable: String,
        databaseURL: URL,
        sql: String
    ) throws -> (data: Data, terminationStatus: Int32, errorText: String) {
        let process = Process()
        let output = Pipe()
        let errorOutput = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-readonly", "-json", databaseURL.path, sql]
        process.standardOutput = output
        process.standardError = errorOutput
        try process.run()
        // 必须在 wait 前读取 stdout：会话路径查询可能超过 Pipe 缓冲区，否则 sqlite3 与父进程会互相等待。
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let errorText = String(decoding: errorOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (data, process.terminationStatus, errorText)
    }

    /// 两代 sqlite3 CLI 分别使用状态 1 和 14 报告 CANTOPEN，统一按错误码或文本识别。
    static func shouldRetrySQLite(terminationStatus: Int32, errorText: String) -> Bool {
        terminationStatus == 14
            || errorText.localizedCaseInsensitiveContains("unable to open database file")
    }

    /// 返回日志所需的应用展示版本和构建号，字段缺失时使用问号占位。
    private static func applicationVersionDescription() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// 生成不带时间归属的累计 token 与线程总览查询。
    private func totalsSQL() -> String {
        return """
        SELECT COUNT(*) AS threadCount,
               COALESCE(MAX(CASE WHEN COALESCE(recency_at, 0) > updated_at THEN recency_at ELSE updated_at END), 0) AS lastUpdatedAt
        FROM threads;
        """
    }

    /// 枚举全部 rollout；缓存保留全量有效累计，同时只持久化近半年的日聚合。
    private func usageSourcesSQL() -> String {
        return """
        SELECT id AS threadID, rollout_path AS rolloutPath, COALESCE(cwd, '') AS cwd, COALESCE(model, '') AS model,
               COALESCE(tokens_used, 0) AS tokensUsed
        FROM threads
        WHERE rollout_path IS NOT NULL AND rollout_path <> '';
        """
    }

    /// 生成今日未归档任务查询，分类阈值在 Swift 层统一处理。
    private func openTasksSQL(todayStart: Date) -> String {
        let start = Int64(todayStart.timeIntervalSince1970)
        return """
        SELECT id, COALESCE(title, '') AS title, COALESCE(preview, '') AS preview, COALESCE(cwd, '') AS cwd,
               COALESCE(tokens_used, 0) AS tokens,
               CASE WHEN COALESCE(recency_at, 0) > updated_at THEN recency_at ELSE updated_at END AS updatedAt
        FROM threads
        WHERE archived = 0 AND (updated_at >= \(start) OR recency_at >= \(start) OR created_at >= \(start))
          AND (COALESCE(title, '') <> '' OR COALESCE(preview, '') <> '')
        ORDER BY updatedAt DESC LIMIT 20;
        """
    }

    /// 生成今日已归档任务查询。
    private func doneTasksSQL(todayStart: Date) -> String {
        let start = Int64(todayStart.timeIntervalSince1970)
        return """
        SELECT id, COALESCE(title, '') AS title, COALESCE(preview, '') AS preview, COALESCE(cwd, '') AS cwd,
               COALESCE(tokens_used, 0) AS tokens, COALESCE(archived_at, updated_at) AS updatedAt
        FROM threads
        WHERE archived = 1 AND COALESCE(archived_at, updated_at) >= \(start)
          AND (COALESCE(title, '') <> '' OR COALESCE(preview, '') <> '')
        ORDER BY updatedAt DESC LIMIT 20;
        """
    }
}

/// sqlite3 汇总行。
private struct TotalsRow: Decodable {
    let threadCount: Int
    let lastUpdatedAt: TimeInterval
}

/// sqlite3 项目聚合行。
private struct ProjectRow: Decodable {
    let cwd: String
    let tokens: Int64
    let threadCount: Int
}

/// SQLite 中供 rollout 增量聚合使用的线程索引。
private struct UsageSourceRow: Codable, Sendable {
    let threadID: String
    var rolloutPath: String
    let cwd: String
    let model: String
    let tokensUsed: Int64
}

/// sqlite3 今日任务行。
private struct TaskRow: Decodable {
    let id: String
    let title: String
    let preview: String
    let cwd: String
    let tokens: Int64
    let updatedAt: TimeInterval
}

/// session_index.jsonl 中的会话名称行。
private struct SessionIndexRow: Decodable {
    let id: String
    let threadName: String

    enum CodingKeys: String, CodingKey {
        case id
        case threadName = "thread_name"
    }
}

/// rollout 事件生成的每日 token 与可信费用聚合。
private struct DailyUsageRow {
    let day: String
    let tokens: Int64
    let estimatedCostUSD: Double?
}

/// 保留 token_count 原始可选计数，用于识别负值、累计重置和 fork 事件身份。
private struct SessionTokenSample: Codable, Hashable, Sendable {
    let input: Int64?
    let cachedInput: Int64?
    let cacheWriteInput: Int64?
    let output: Int64?
    let reasoningOutput: Int64?
    let totalTokens: Int64?

    var hasNegativeValue: Bool {
        [input, cachedInput, cacheWriteInput, output, reasoningOutput, totalTokens]
            .compactMap { $0 }
            .contains { $0 < 0 }
    }

    /// 从 JSON 保留字段缺失与负值语义，归一化层再决定是否接受该样本。
    init(json: [String: Any]) {
        input = (json["input_tokens"] as? NSNumber)?.int64Value
        cachedInput = [json["cached_input_tokens"], json["cache_read_input_tokens"]]
            .compactMap { ($0 as? NSNumber)?.int64Value }
            .max()
        cacheWriteInput = (json["cache_creation_input_tokens"] as? NSNumber)?.int64Value
            ?? (json["cache_write_input_tokens"] as? NSNumber)?.int64Value
        output = (json["output_tokens"] as? NSNumber)?.int64Value
        reasoningOutput = (json["reasoning_output_tokens"] as? NSNumber)?.int64Value
        totalTokens = (json["total_tokens"] as? NSNumber)?.int64Value
    }

    /// 解析一次性输出的 usage 别名；输入和输出任一缺失时拒绝计数。
    init?(bareJSON json: [String: Any]) {
        guard let input = (json["input_tokens"] as? NSNumber)
            ?? (json["prompt_tokens"] as? NSNumber)
            ?? (json["input"] as? NSNumber),
            let output = (json["output_tokens"] as? NSNumber)
                ?? (json["completion_tokens"] as? NSNumber)
                ?? (json["output"] as? NSNumber)
        else { return nil }
        self.input = input.int64Value
        cachedInput = [json["cached_input_tokens"], json["cache_read_input_tokens"], json["cached_tokens"]]
            .compactMap { ($0 as? NSNumber)?.int64Value }
            .max()
        cacheWriteInput = (json["cache_creation_input_tokens"] as? NSNumber)?.int64Value
            ?? (json["cache_write_input_tokens"] as? NSNumber)?.int64Value
        self.output = output.int64Value
        reasoningOutput = (json["reasoning_output_tokens"] as? NSNumber)?.int64Value
        totalTokens = (json["total_tokens"] as? NSNumber)?.int64Value
    }

    /// 将缺失字段沿用上一高水位，并把已验证样本转换成聚合所需的三类 Token。
    func snapshot(missingFrom previous: SessionTokenUsage = .zero) -> SessionTokenUsage {
        SessionTokenUsage(
            input: input ?? previous.input,
            cachedInput: cachedInput ?? previous.cachedInput,
            cacheWriteInput: cacheWriteInput ?? previous.cacheWriteInput,
            output: output ?? previous.output,
            reasoningOutput: reasoningOutput ?? previous.reasoningOutput,
            reportedTotal: totalTokens ?? previous.reportedTotal
        )
    }

    /// 只有规范总量和主输入计数同时下降时才确认重置，避免缓存分类调整误触发新周期。
    func isConfirmedReset(comparedWith previous: SessionTokenUsage) -> Bool {
        guard let totalTokens, let input else { return false }
        return totalTokens >= 0
            && input >= 0
            && totalTokens < previous.reportedTotal
            && input < previous.input
    }

    /// 判定累计值回退是否只是乱序旧事件；近似上一高水位时跳过，不触发计数器重置。
    func looksLikeStaleRegression(
        comparedWith previous: SessionTokenUsage,
        lastUsage: SessionTokenSample?
    ) -> Bool {
        let regressed = input.map { $0 < previous.input } == true
            || cachedInput.map { $0 < previous.cachedInput } == true
            || output.map { $0 < previous.output } == true
            || reasoningOutput.map { $0 < previous.reasoningOutput } == true
        guard regressed,
              let lastUsage,
              !lastUsage.hasNegativeValue
        else { return false }
        let current = snapshot(missingFrom: previous)
        let last = lastUsage.snapshot()
        guard previous.total > 0, current.total > 0, last.total > 0 else { return false }
        return Double(current.total) >= Double(previous.total) * 0.98
            || Double(current.total) + Double(last.total) * 2 >= Double(previous.total)
    }
}

/// 使用原始累计与单次计数组成 fork 前缀事件身份；时间戳不参与继承判断。
private struct SessionTokenEventIdentity: Codable, Hashable, Sendable {
    let cumulative: SessionTokenSample?
    let lastUsage: SessionTokenSample?
}

/// 旧日志没有请求 ID 时，仅在同线程不同路径中按原始时间和计数去重。
private struct LegacyUsageIdentity: Hashable {
    let timestamp: String
    let identity: SessionTokenEventIdentity
}

/// 保留请求身份、当时模型和档位；fork 及多路径线程额外保存全量事件。
private struct SessionUsageEvent: Codable, Sendable {
    var identity: SessionTokenEventIdentity
    let day: String?
    let model: String?
    let usage: SessionTokenUsage
    let sequence: Int
    let serviceTier: String?
    var responseID: String? = nil
    var timestamp: String? = nil
    var turnID: String? = nil
}

/// 描述单个事件或时间段的 token 拆分；总量优先采用事件规范字段，旧日志缺失时回退为输入加输出。
private struct SessionTokenUsage: Codable, Equatable, Sendable {
    let input: Int64
    let cachedInput: Int64
    let cacheWriteInput: Int64
    let output: Int64
    let reasoningOutput: Int64
    let reportedTotal: Int64

    static let zero = SessionTokenUsage(
        input: 0,
        cachedInput: 0,
        output: 0,
        reasoningOutput: 0,
        reportedTotal: 0
    )

    var total: Int64 { reportedTotal > 0 ? reportedTotal : input + output }
    var isZero: Bool {
        input == 0
            && cachedInput == 0
            && cacheWriteInput == 0
            && output == 0
            && reasoningOutput == 0
            && reportedTotal == 0
    }
    var nonzero: SessionTokenUsage? { isZero ? nil : self }

    init(
        input: Int64,
        cachedInput: Int64,
        cacheWriteInput: Int64 = 0,
        output: Int64,
        reasoningOutput: Int64 = 0,
        reportedTotal: Int64? = nil
    ) {
        self.input = max(0, input)
        self.cachedInput = max(0, cachedInput)
        self.cacheWriteInput = max(0, cacheWriteInput)
        self.output = max(0, output)
        self.reasoningOutput = max(0, reasoningOutput)
        self.reportedTotal = max(0, reportedTotal ?? input + output)
    }

    /// 累加另一个事件增量。
    mutating func add(_ other: SessionTokenUsage) {
        self = SessionTokenUsage(
            input: input + other.input,
            cachedInput: cachedInput + other.cachedInput,
            cacheWriteInput: cacheWriteInput + other.cacheWriteInput,
            output: output + other.output,
            reasoningOutput: reasoningOutput + other.reasoningOutput,
            reportedTotal: reportedTotal + other.reportedTotal
        )
    }

    /// 逐字段保留累计最大值，防止临时回退后的恢复量再次被统计。
    func componentwiseMaximum(with other: SessionTokenUsage) -> SessionTokenUsage {
        SessionTokenUsage(
            input: max(input, other.input),
            cachedInput: max(cachedInput, other.cachedInput),
            cacheWriteInput: max(cacheWriteInput, other.cacheWriteInput),
            output: max(output, other.output),
            reasoningOutput: max(reasoningOutput, other.reasoningOutput),
            reportedTotal: max(reportedTotal, other.reportedTotal)
        )
    }

    /// 扣除已验证的 fork 继承用量；异常越界时按零收敛，避免生成负统计。
    func subtracting(_ other: SessionTokenUsage) -> SessionTokenUsage {
        SessionTokenUsage(
            input: max(0, input - other.input),
            cachedInput: max(0, cachedInput - other.cachedInput),
            cacheWriteInput: max(0, cacheWriteInput - other.cacheWriteInput),
            output: max(0, output - other.output),
            reasoningOutput: max(0, reasoningOutput - other.reasoningOutput),
            reportedTotal: max(0, reportedTotal - other.reportedTotal)
        )
    }

    /// 旧日志缺少 last_token_usage 时，以相邻累计值差作为兼容增量。
    func increment(after previous: SessionTokenUsage?) -> SessionTokenUsage {
        guard let previous, total >= previous.total else { return self }
        return SessionTokenUsage(
            input: max(0, input - previous.input),
            cachedInput: max(0, cachedInput - previous.cachedInput),
            cacheWriteInput: max(0, cacheWriteInput - previous.cacheWriteInput),
            output: max(0, output - previous.output),
            reasoningOutput: max(0, reasoningOutput - previous.reasoningOutput),
            reportedTotal: max(0, reportedTotal - previous.reportedTotal)
        )
    }
}

/// 单个 rollout 的增量扫描进度和近一年事件，避免每次刷新重读大型历史日志。
private struct SessionUsageCache: Codable, Sendable {
    var readOffset: UInt64 = 0
    var latestTotal: SessionTokenUsage?
    var lifetimeUsage = SessionTokenUsage.zero
    var activeModel: String?
    var activeServiceTier: String?
    var settingsServiceTier: String?
    var activeTurnID: String?
    var pendingLedgerUsage: SessionTokenUsage?
    var pendingLedgerSequence: Int?
    var responseUsage: [String: SessionTokenUsage]?
    var parserVersion: Int?
    var compressedFingerprint: String?
    var source: UsageSourceRow?
    var parentID: String?
    var nextEventSequence = 0
    var recentEvents: [SessionUsageEvent] = []
    var collectsEvents: Bool
    var events: [SessionUsageEvent] = []

    /// 新缓存只为 fork 关系保存全量事件；普通会话仅保留近一年计价事件。
    init(collectsEvents: Bool = false) {
        self.collectsEvents = collectsEvents
    }
}

/// 保存所有历史 rollout；日期边界变化逐项迁移，未能重读的记录继续保留。
private struct LocalUsageCache: Codable, Sendable {
    // 扩展为全年活动图后补读旧日志，避免半年缓存遗漏更早的日期；迁移保留原缓存备份。
    static let currentVersion = 10

    var version = currentVersion
    var timeZoneIdentifier: String
    var sessions: [String: SessionUsageCache] = [:]
}

/// 汇总一个 fork 子会话应排除的继承用量，供累计、分日、项目和费用共用同一口径。
private struct SessionUsageExclusion {
    static let zero = SessionUsageExclusion(prefixLength: 0)

    let prefixLength: Int
    var lifetimeUsage = SessionTokenUsage.zero
}

/// 项目近七天用量的内部累加器，线程集合避免重复路径被多算。
private struct ProjectAccumulator {
    var tokens: Int64 = 0
    var threadIDs = Set<String>()

    /// 累加单个线程在时间窗内的用量。
    mutating func add(tokens: Int64, threadID: String) {
        self.tokens += tokens
        threadIDs.insert(threadID)
    }
}

/// rollout 事件完成完整性校验后交给摘要层的统一结果。
private struct LocalUsageAggregation {
    let todayTokens: Int64
    let sevenDayTokens: Int64
    let lifetimeTokens: Int64
    let projects: [ProjectRow]
    let dailyRows: [DailyUsageRow]
    let monthCost: LocalCodexCostSummary?
    let hasIncompleteUsage: Bool
    let pricingStatus: LocalCodexPricingStatus
}
