// 本文件只读扫描 Antigravity 桌面端与 CLI 的本地会话库及日志，汇总各区间 Token 消耗、按模型明细与逐日热力图数据。
import CodexMeterShared
import Foundation
import SQLite3

/// 区分 Antigravity 本地消耗数据的来源客户端，供界面标注合并口径。
enum LocalAntigravityDataSource: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case desktop
    case cli
    case ide

    /// 返回来源的简短展示名称。
    var displayTitle: String {
        switch self {
        case .desktop: return "桌面"
        case .cli: return "CLI"
        case .ide: return "IDE"
        }
    }
}

/// 菜单栏弹窗中可切换的本地统计时间区间。
enum LocalAntigravityUsagePeriod: String, CaseIterable, Identifiable, Sendable {
    case today
    case sevenDays
    case thisMonth
    case allCached

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "今日"
        case .sevenDays: return "近 7 天"
        case .thisMonth: return "本月"
        case .allCached: return "全部缓存"
        }
    }
}

/// 单个规范化模型在选定区间内的 Token 与等效 API 费用汇总。
struct LocalAntigravityModelUsage: Codable, Equatable, Identifiable, Sendable {
    var id: String { model }

    let model: String
    let inputTokens: Int64
    let cachedInputTokens: Int64
    let outputTokens: Int64
    let thinkingTokens: Int64
    let requestCount: Int
    let estimatedCost: Double?
    let currency: String

    /// 新输入 + 缓存输入 + 总输出。
    var totalTokens: Int64 {
        inputTokens + cachedInputTokens + outputTokens
    }
}

/// 单个项目（工作区目录）在选定区间内的会话数、Token 与等效费用汇总。
struct LocalAntigravityProjectUsage: Codable, Equatable, Identifiable, Sendable {
    var id: String { path }

    let name: String
    let path: String
    let conversationCount: Int
    let requestCount: Int
    let totalTokens: Int64
    let estimatedCost: Double?
    let currency: String
}

/// 单日（本地日历自然日）的消耗汇总，用于绘制近 7 天每日趋势条。
struct LocalAntigravityDailyUsage: Codable, Equatable, Identifiable, Sendable {
    var id: String { day }

    let day: String
    let displayDate: String
    let inputTokens: Int64
    let cachedInputTokens: Int64
    let outputTokens: Int64
    let thinkingTokens: Int64
    let requestCount: Int
    let estimatedCost: Double?
    let currency: String

    var totalTokens: Int64 {
        inputTokens + cachedInputTokens + outputTokens
    }
}

/// 某个时间区间内的总体 Token、命中率、费用及按模型拆解明细。
struct LocalAntigravityUsageSummary: Codable, Equatable, Sendable {
    let inputTokens: Int64
    let cachedInputTokens: Int64
    let outputTokens: Int64
    let thinkingTokens: Int64
    let requestCount: Int
    let estimatedCost: Double?
    let currency: String
    let pricedRequestCount: Int
    let unpricedModels: [String]
    let models: [LocalAntigravityModelUsage]
    let projects: [LocalAntigravityProjectUsage]

    static let empty = LocalAntigravityUsageSummary(
        inputTokens: 0,
        cachedInputTokens: 0,
        outputTokens: 0,
        thinkingTokens: 0,
        requestCount: 0,
        estimatedCost: nil,
        currency: "USD",
        pricedRequestCount: 0,
        unpricedModels: [],
        models: [],
        projects: []
    )

    var totalTokens: Int64 {
        inputTokens + cachedInputTokens + outputTokens
    }

    /// 缓存命中率：缓存输入占总提示词输入（新输入 + 缓存输入）的比例。
    var cacheHitRate: Double? {
        let totalPrompt = inputTokens + cachedInputTokens
        guard totalPrompt > 0 else { return nil }
        return Double(cachedInputTokens) / Double(totalPrompt)
    }
}

/// 一次完整的 Antigravity 本机消耗快照，直接驱动弹窗与设置页只读渲染。
struct LocalAntigravityUsageSnapshot: Codable, Equatable, Sendable {
    let fetchedAt: Date
    let sources: [LocalAntigravityDataSource]
    let today: LocalAntigravityUsageSummary
    let sevenDays: LocalAntigravityUsageSummary
    let thisMonth: LocalAntigravityUsageSummary
    let allCached: LocalAntigravityUsageSummary
    let dailyTrend: [LocalAntigravityDailyUsage]
    /// 连续 365 天（截至 fetchedAt）的逐日汇总桶，可直接交给与 Codex 共用的热力图组件渲染。
    let dailyBuckets: [LocalCodexDailyUsageBucket]
    let pricingSourceLabel: String

    /// 按用户当前选择的区间返回对应汇总。
    func summary(for period: LocalAntigravityUsagePeriod) -> LocalAntigravityUsageSummary {
        switch period {
        case .today: return today
        case .sevenDays: return sevenDays
        case .thisMonth: return thisMonth
        case .allCached: return allCached
        }
    }

    /// 生成右上角来源标签文案，例如“桌面 + CLI”或“仅 CLI”。
    var sourcesDisplayText: String {
        let ordered = LocalAntigravityDataSource.allCases.filter { sources.contains($0) }
        guard !ordered.isEmpty else { return "本机缓存" }
        return ordered.map(\.displayTitle).joined(separator: " + ")
    }

    /// 是否有任何已记录的本地调用数据。
    var hasAnyUsage: Bool {
        allCached.requestCount > 0
    }
}

/// 零依赖 Protobuf wire-format 读取器，用于从 Antigravity 会话库 BLOB 中安全提取字段。
struct AntigravityProtobufReader {
    enum FieldValue {
        case varint(UInt64)
        case fixed64(UInt64)
        case bytes(Data)
        case fixed32(UInt32)
    }

    struct Field {
        let number: Int
        let value: FieldValue
    }

    /// 解析单层 Protobuf 消息字段；遇到损坏或越界数据时立即停止并返回已安全解析的部分。
    static func parseFields(_ data: Data) -> [Field] {
        var fields: [Field] = []
        let bytes = [UInt8](data)
        var offset = 0

        while offset < bytes.count {
            guard let (tag, nextAfterTag) = readVarint(bytes, from: offset) else { break }
            offset = nextAfterTag
            let fieldNumber = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard fieldNumber > 0 else { break }

            switch wireType {
            case 0:
                guard let (value, next) = readVarint(bytes, from: offset) else { return fields }
                offset = next
                fields.append(Field(number: fieldNumber, value: .varint(value)))
            case 1:
                guard offset + 8 <= bytes.count else { return fields }
                var value: UInt64 = 0
                for i in 0..<8 {
                    value |= UInt64(bytes[offset + i]) << (UInt64(i) * 8)
                }
                offset += 8
                fields.append(Field(number: fieldNumber, value: .fixed64(value)))
            case 2:
                guard let (lengthRaw, nextAfterLen) = readVarint(bytes, from: offset),
                      lengthRaw <= UInt64(bytes.count - nextAfterLen) else { return fields }
                let length = Int(lengthRaw)
                offset = nextAfterLen
                let slice = Data(bytes[offset..<(offset + length)])
                offset += length
                fields.append(Field(number: fieldNumber, value: .bytes(slice)))
            case 5:
                guard offset + 4 <= bytes.count else { return fields }
                var value: UInt32 = 0
                for i in 0..<4 {
                    value |= UInt32(bytes[offset + i]) << (UInt32(i) * 8)
                }
                offset += 4
                fields.append(Field(number: fieldNumber, value: .fixed32(value)))
            default:
                return fields
            }
        }
        return fields
    }

    /// 读取标准 base-128 varint，最多 10 字节以防畸形数据死循环。
    private static func readVarint(_ bytes: [UInt8], from start: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var index = start
        while index < bytes.count && shift < 64 {
            let byte = bytes[index]
            index += 1
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 {
                return (result, index)
            }
            shift += 7
        }
        return nil
    }
}

/// 表示单次模型调用的规范化记录，供内存文件缓存与跨区间汇总复用。
struct AntigravityUsageEvent: Equatable, Sendable {
    let dedupeKey: String
    let conversationID: String
    let source: LocalAntigravityDataSource
    let timestamp: Date
    let model: String
    let inputTokens: Int64
    let cachedInputTokens: Int64
    let outputTokens: Int64
    let thinkingTokens: Int64
}

/// 按文件路径、修改时间和大小缓存已解析事件，避免每次定时刷新重复扫描未变化的历史库。
private actor AntigravityParsedFileCache {
    struct Entry {
        let modifiedAt: Date
        let fileSize: Int64
        let events: [AntigravityUsageEvent]
    }

    private var entries: [String: Entry] = [:]

    /// 命中未修改文件时直接返回缓存事件。
    func events(for path: String, modifiedAt: Date, fileSize: Int64) -> [AntigravityUsageEvent]? {
        guard let entry = entries[path],
              entry.modifiedAt == modifiedAt,
              entry.fileSize == fileSize else {
            return nil
        }
        return entry.events
    }

    /// 写入最新解析结果，并在本轮结束后清理已删除文件的旧缓存。
    func store(_ events: [AntigravityUsageEvent], for path: String, modifiedAt: Date, fileSize: Int64) {
        entries[path] = Entry(modifiedAt: modifiedAt, fileSize: fileSize, events: events)
    }

    /// 移除磁盘上已不存在的会话缓存，防止长时间运行内存增长。
    func prune(keeping validPaths: Set<String>) {
        entries = entries.filter { validPaths.contains($0.key) }
    }
}

/// 只读汇总 Antigravity 桌面端与 CLI 的本地 Token 消耗；单库损坏时自动跳过，不中断主界面刷新。
struct LocalAntigravityUsageReader: Sendable {
    struct SourceDirectory: Sendable {
        let source: LocalAntigravityDataSource
        let rootURL: URL
    }

    private static let sharedCache = AntigravityParsedFileCache()

    private let directories: [SourceDirectory]
    private let pricingStore: LocalAntigravityPricingStore?
    private let timeZone: TimeZone
    private let nowProvider: @Sendable () -> Date
    private let useSharedCache: Bool

    /// 默认读取用户主目录下的 `~/.gemini/antigravity`、`antigravity-cli` 与 `antigravity-ide`。
    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        pricingStore: LocalAntigravityPricingStore? = .shared,
        timeZone: TimeZone = .current,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let geminiRoot = homeDirectory.appendingPathComponent(".gemini", isDirectory: true)
        self.directories = [
            SourceDirectory(source: .desktop, rootURL: geminiRoot.appendingPathComponent("antigravity", isDirectory: true)),
            SourceDirectory(source: .cli, rootURL: geminiRoot.appendingPathComponent("antigravity-cli", isDirectory: true)),
            SourceDirectory(source: .ide, rootURL: geminiRoot.appendingPathComponent("antigravity-ide", isDirectory: true))
        ]
        self.pricingStore = pricingStore
        self.timeZone = timeZone
        self.nowProvider = nowProvider
        self.useSharedCache = true
    }

    /// 测试专用构造器：允许注入临时目录、静态价格目录和固定时钟，且关闭全局缓存以隔离用例。
    init(
        directories: [SourceDirectory],
        pricingStore: LocalAntigravityPricingStore? = nil,
        timeZone: TimeZone = .current,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directories = directories
        self.pricingStore = pricingStore
        self.timeZone = timeZone
        self.nowProvider = nowProvider
        self.useSharedCache = false
    }

    /// 异步扫描全部本地数据源并返回汇总快照；若没有任何本地目录或记录，返回 nil。
    func load() async -> LocalAntigravityUsageSnapshot? {
        let now = nowProvider()
        let catalog = if let pricingStore {
            await pricingStore.snapshot(now: now)
        } else {
            LocalAntigravityPricingCatalog()
        }

        let scanResult = await Task.detached(priority: .utility) {
            await self.scanAllEvents()
        }.value

        guard !scanResult.events.isEmpty || !scanResult.presentSources.isEmpty else {
            return nil
        }

        return Self.aggregate(
            events: scanResult.events,
            presentSources: scanResult.presentSources,
            projectsByConversation: scanResult.projectsByConversation,
            catalog: catalog,
            now: now,
            timeZone: timeZone
        )
    }

    /// 描述已规范化的项目标识，避免临时目录污染项目排行。
    struct ProjectDescriptor: Equatable, Sendable {
        let name: String
        let path: String
    }

    /// 扫描所有来源的会话库、项目映射和补充日志，按事件去重键合并，避免同一请求在多目录重复计入。
    private func scanAllEvents() async -> (
        events: [AntigravityUsageEvent],
        presentSources: [LocalAntigravityDataSource],
        projectsByConversation: [String: ProjectDescriptor]
    ) {
        let fm = FileManager.default
        var deduplicated: [String: AntigravityUsageEvent] = [:]
        var presentSources: Set<LocalAntigravityDataSource> = []
        var visitedPaths: Set<String> = []
        var projectsByConversation: [String: ProjectDescriptor] = [:]

        for entry in directories {
            guard fm.fileExists(atPath: entry.rootURL.path) else { continue }
            var coveredConversationIDs: Set<String> = []

            // 0. 读取会话与工作区路径映射（优先 conversation_summaries.db，再以 cache/conversation_metadata.json 补齐）。
            let summaryDBURL = entry.rootURL.appendingPathComponent("conversation_summaries.db")
            if fm.fileExists(atPath: summaryDBURL.path) {
                for (cid, project) in Self.loadConversationProjects(fromSummaryDatabase: summaryDBURL) {
                    projectsByConversation[cid] = project
                }
            }
            let metadataJSONURL = entry.rootURL.appendingPathComponent("cache/conversation_metadata.json")
            if fm.fileExists(atPath: metadataJSONURL.path) {
                for (cid, project) in Self.loadConversationProjects(fromMetadataJSON: metadataJSONURL) where projectsByConversation[cid] == nil {
                    projectsByConversation[cid] = project
                }
            }

            // 1. 优先读取 conversations/*.db（包含完整历史、规范模型名与思考 Token）。
            let conversationsDir = entry.rootURL.appendingPathComponent("conversations", isDirectory: true)
            if let dbURLs = try? fm.contentsOfDirectory(
                at: conversationsDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                for url in dbURLs where url.pathExtension == "db" {
                    let conversationID = url.deletingPathExtension().lastPathComponent
                    coveredConversationIDs.insert(conversationID)
                    visitedPaths.insert(url.path)

                    let fileEvents = await loadEvents(fromDatabase: url, conversationID: conversationID, source: entry.source)
                    if !fileEvents.isEmpty {
                        presentSources.insert(entry.source)
                    }
                    for event in fileEvents where deduplicated[event.dedupeKey] == nil {
                        deduplicated[event.dedupeKey] = event
                    }
                }
            }

            // 2. 对仅有 brain transcript.jsonl 而没有 .db 的会话做兜底读取。
            let brainDir = entry.rootURL.appendingPathComponent("brain", isDirectory: true)
            if let sessionDirs = try? fm.contentsOfDirectory(
                at: brainDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for sessionDir in sessionDirs {
                    let conversationID = sessionDir.lastPathComponent
                    guard !coveredConversationIDs.contains(conversationID) else { continue }
                    let transcriptURL = sessionDir
                        .appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    guard fm.fileExists(atPath: transcriptURL.path) else { continue }
                    visitedPaths.insert(transcriptURL.path)

                    let fileEvents = await loadEvents(fromTranscript: transcriptURL, conversationID: conversationID, source: entry.source)
                    if !fileEvents.isEmpty {
                        presentSources.insert(entry.source)
                    }
                    for event in fileEvents where deduplicated[event.dedupeKey] == nil {
                        deduplicated[event.dedupeKey] = event
                    }
                }
            }
        }

        if useSharedCache {
            await Self.sharedCache.prune(keeping: visitedPaths)
        }

        let orderedSources = LocalAntigravityDataSource.allCases.filter { presentSources.contains($0) }
        return (Array(deduplicated.values), orderedSources, projectsByConversation)
    }

    /// 从 `conversation_summaries.db` 提取每个会话绑定的工作区项目路径与显示名称。
    static func loadConversationProjects(fromSummaryDatabase url: URL) -> [String: ProjectDescriptor] {
        guard let opened = openReadableDatabase(at: url) else { return [:] }
        defer { sqlite3_close(opened.db) }

        var result: [String: ProjectDescriptor] = [:]
        var stmt: OpaquePointer?
        let sql = "SELECT conversation_id, workspace_uris FROM conversation_summaries WHERE workspace_uris IS NOT NULL AND workspace_uris != ''"
        guard sqlite3_prepare_v2(opened.db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let wsPtr = sqlite3_column_text(stmt, 1) else { continue }
            let conversationID = String(cString: idPtr)
            let rawURIs = String(cString: wsPtr)
            if let project = parseWorkspaceURIsJSON(rawURIs) {
                result[conversationID] = project
            }
        }
        if let beforeState = opened.immutableBeforeState,
           IdleDatabaseState.read(at: url) != beforeState
        {
            return [:]
        }
        return result
    }

    /// 从 `cache/conversation_metadata.json` 兜底提取尚未落入索引库的会话工作区映射。
    static func loadConversationProjects(fromMetadataJSON url: URL) -> [String: ProjectDescriptor] {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let conversations = root["conversations"] as? [String: [String: Any]] else {
            return [:]
        }
        var result: [String: ProjectDescriptor] = [:]
        for (conversationID, item) in conversations {
            guard let summary = item["summary"] as? [String: Any],
                  let uris = summary["WorkspaceURIs"] as? [String],
                  let firstURI = uris.first,
                  let project = projectDescriptor(fromWorkspaceURI: firstURI) else { continue }
            result[conversationID] = project
        }
        return result
    }

    /// 解析 `workspace_uris` JSON 数组中的首个有效本地项目目录。
    private static func parseWorkspaceURIsJSON(_ raw: String) -> ProjectDescriptor? {
        guard let data = raw.data(using: .utf8),
              let uris = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return nil
        }
        for uri in uris {
            if let project = projectDescriptor(fromWorkspaceURI: uri) {
                return project
            }
        }
        return nil
    }

    /// 将 `file://` 工作区 URI 转换为规范项目名与路径；过滤临时目录，避免一次性沙盒目录占榜。
    static func projectDescriptor(fromWorkspaceURI rawURI: String) -> ProjectDescriptor? {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let path: String
        if let url = URL(string: trimmed), url.isFileURL {
            path = url.path
        } else if trimmed.hasPrefix("/") {
            path = trimmed
        } else {
            return nil
        }
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard !standardized.isEmpty, standardized != "/" else { return nil }

        let ignoredPrefixes = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]
        for prefix in ignoredPrefixes where standardized == prefix || standardized.hasPrefix(prefix + "/") {
            return nil
        }

        let name = URL(fileURLWithPath: standardized).lastPathComponent
        guard !name.isEmpty else { return nil }
        return ProjectDescriptor(name: name, path: standardized)
    }

    /// 带文件版本缓存地读取单个会话 SQLite 库；WAL 更新时同步考虑 `-wal` 文件时间与大小。
    private func loadEvents(
        fromDatabase url: URL,
        conversationID: String,
        source: LocalAntigravityDataSource
    ) async -> [AntigravityUsageEvent] {
        let stamp = effectiveDatabaseStamp(url)
        if useSharedCache, let cached = await Self.sharedCache.events(
            for: url.path,
            modifiedAt: stamp.modifiedAt,
            fileSize: stamp.fileSize
        ) {
            return cached
        }
        let parsed = Self.parseConversationDatabase(
            at: url,
            conversationID: conversationID,
            source: source,
            fallbackDate: stamp.modifiedAt
        )
        if useSharedCache {
            await Self.sharedCache.store(parsed, for: url.path, modifiedAt: stamp.modifiedAt, fileSize: stamp.fileSize)
        }
        return parsed
    }

    /// 带文件版本缓存地读取单个 JSONL transcript 兜底文件。
    private func loadEvents(
        fromTranscript url: URL,
        conversationID: String,
        source: LocalAntigravityDataSource
    ) async -> [AntigravityUsageEvent] {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let modifiedAt = values?.contentModificationDate ?? Date.distantPast
        let fileSize = Int64(values?.fileSize ?? 0)
        if useSharedCache, let cached = await Self.sharedCache.events(
            for: url.path,
            modifiedAt: modifiedAt,
            fileSize: fileSize
        ) {
            return cached
        }
        let parsed = Self.parseTranscriptJSONL(
            at: url,
            conversationID: conversationID,
            source: source,
            fallbackDate: modifiedAt
        )
        if useSharedCache {
            await Self.sharedCache.store(parsed, for: url.path, modifiedAt: modifiedAt, fileSize: fileSize)
        }
        return parsed
    }

    /// 综合主库与 `-wal` 伴随文件的修改时间和体积，保证活跃会话写入 WAL 后能立刻失效缓存。
    private func effectiveDatabaseStamp(_ url: URL) -> (modifiedAt: Date, fileSize: Int64) {
        let mainValues = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let walURL = URL(fileURLWithPath: url.path + "-wal")
        let walValues = try? walURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mainDate = mainValues?.contentModificationDate ?? Date.distantPast
        let walDate = walValues?.contentModificationDate ?? Date.distantPast
        let totalSize = Int64(mainValues?.fileSize ?? 0) + Int64(walValues?.fileSize ?? 0)
        return (max(mainDate, walDate), totalSize)
    }

    /// 记录空闲 WAL 数据库在 `immutable=1` 读取前后的稳定指纹（无 `-wal`、大小、修改时间、inode 与前 100 字节头）。
    struct IdleDatabaseState: Equatable {
        let size: UInt64
        let modified: Date
        let fileNumber: UInt64
        let header: Data

        /// 采样数据库空闲快照；若存在 `-wal` 伴随文件或无法读取文件头则返回 nil。
        static func read(at url: URL) -> Self? {
            let resolved = url.resolvingSymlinksInPath()
            let fm = FileManager.default
            guard !fm.fileExists(atPath: resolved.path + "-wal"),
                  let attributes = try? fm.attributesOfItem(atPath: resolved.path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modified = attributes[.modificationDate] as? Date,
                  let fileNumber = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let handle = try? FileHandle(forReadingFrom: resolved)
            else {
                return nil
            }
            defer { try? handle.close() }
            guard let header = try? handle.read(upToCount: 100) else { return nil }
            return Self(size: size, modified: modified, fileNumber: fileNumber, header: header)
        }

        /// 生成安全的 SQLite URI 路径，显式转义 `%`、`?`、`#`，避免目录含特殊字符时 URI 解析失败。
        static func uri(for url: URL, query: String) -> String {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "%?#")
            let resolvedPath = url.resolvingSymlinksInPath().path
            let encoded = resolvedPath.addingPercentEncoding(withAllowedCharacters: allowed) ?? resolvedPath
            return "file:\(encoded)?\(query)"
        }
    }

    /// 兼容 WAL 模式的只读打开策略：
    /// 1) 先用标准只读 URI 打开（适合活跃会话或非 WAL 库）；
    /// 2) 对空闲 WAL 库（无 `-wal`），用 `immutable=1` 打开并附带读前指纹供读后校验稳定性；
    /// 3) 若存在未合并 `-wal` 且缺 `-shm`，以 `query_only = ON` 打开，仅允许恢复索引而不执行写语句。
    private static func openReadableDatabase(
        at url: URL,
        allowImmutable: Bool = true
    ) -> (db: OpaquePointer, immutableBeforeState: IdleDatabaseState?)? {
        let resolved = url.resolvingSymlinksInPath()
        let walPath = resolved.path + "-wal"
        let walSize = (try? FileManager.default.attributesOfItem(atPath: walPath)[.size] as? NSNumber)?.int64Value ?? 0
        let hasPendingWAL = walSize > 0

        var attempts: [(path: String, flags: Int32, enforceQueryOnly: Bool, immutableState: IdleDatabaseState?)] = [
            (IdleDatabaseState.uri(for: resolved, query: "mode=ro"), SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, false, nil)
        ]
        if allowImmutable, !hasPendingWAL, let idleState = IdleDatabaseState.read(at: resolved) {
            attempts.append((
                IdleDatabaseState.uri(for: resolved, query: "immutable=1"),
                SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX,
                false,
                idleState
            ))
        } else {
            attempts.append((resolved.path, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, true, nil))
        }

        for attempt in attempts {
            var db: OpaquePointer?
            guard sqlite3_open_v2(attempt.path, &db, attempt.flags, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                continue
            }
            sqlite3_busy_timeout(db, 150)
            if attempt.enforceQueryOnly {
                sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
            }
            // 用一次轻量 schema 探查确认能真正读取页数据（空闲 WAL 库只在首次 prepare 时触发 SQLITE_CANTOPEN）。
            var probeStmt: OpaquePointer?
            let probeResult = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &probeStmt, nil)
            if let probeStmt { sqlite3_finalize(probeStmt) }
            if probeResult == SQLITE_OK {
                return (db, attempt.immutableState)
            }
            sqlite3_close(db)
        }
        return nil
    }

    /// 只读打开单个会话 `.db`，从 `steps` 和 `gen_metadata` 提取每次调用的 Token、模型与时间戳。
    /// 若通过 `immutable=1` 读取期间检测到文件发生变化，自动回退到非 immutable 只读路径重读。
    static func parseConversationDatabase(
        at url: URL,
        conversationID: String,
        source: LocalAntigravityDataSource,
        fallbackDate: Date
    ) -> [AntigravityUsageEvent] {
        if let events = readConversationDatabase(
            at: url,
            conversationID: conversationID,
            source: source,
            fallbackDate: fallbackDate,
            allowImmutable: true
        ) {
            return events
        }
        return readConversationDatabase(
            at: url,
            conversationID: conversationID,
            source: source,
            fallbackDate: fallbackDate,
            allowImmutable: false
        ) ?? []
    }

    /// 执行单次会话数据库扫描；immutable 读后指纹变化时返回 nil，交由调用方重试。
    private static func readConversationDatabase(
        at url: URL,
        conversationID: String,
        source: LocalAntigravityDataSource,
        fallbackDate: Date,
        allowImmutable: Bool
    ) -> [AntigravityUsageEvent]? {
        guard let opened = openReadableDatabase(at: url, allowImmutable: allowImmutable) else {
            return []
        }
        let db = opened.db
        defer { sqlite3_close(db) }

        // 先从 steps (step_type = 15) 建立 response_id 与 stepUUID -> 时间戳双重映射，并记录兜底用量。
        var stepTimestampByResponseID: [String: Date] = [:]
        var stepTimestampByStepUUID: [String: Date] = [:]
        var fallbackStepEvents: [AntigravityUsageEvent] = []

        var stepStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps WHERE step_type = 15 AND metadata IS NOT NULL", -1, &stepStmt, nil) == SQLITE_OK,
           let stepStmt
        {
            defer { sqlite3_finalize(stepStmt) }
            while sqlite3_step(stepStmt) == SQLITE_ROW {
                let stepIdx = Int(sqlite3_column_int(stepStmt, 0))
                guard let blobPtr = sqlite3_column_blob(stepStmt, 1) else { continue }
                let blobLen = Int(sqlite3_column_bytes(stepStmt, 1))
                guard blobLen > 0 else { continue }
                let blob = Data(bytes: blobPtr, count: blobLen)

                let parsed = parseStepMetadata(blob)
                if let timestamp = parsed.timestamp {
                    if let responseID = parsed.responseID {
                        stepTimestampByResponseID[responseID] = timestamp
                    }
                    if let stepUUID = parsed.stepUUID {
                        stepTimestampByStepUUID[stepUUID] = timestamp
                    }
                }
                if let usage = parsed.usage, usage.hasTokens {
                    let dedupe = parsed.responseID ?? parsed.stepUUID ?? "\(conversationID)-step-\(stepIdx)"
                    fallbackStepEvents.append(
                        AntigravityUsageEvent(
                            dedupeKey: dedupe,
                            conversationID: conversationID,
                            source: source,
                            timestamp: parsed.timestamp ?? fallbackDate,
                            model: "unknown",
                            inputTokens: usage.inputTokens,
                            cachedInputTokens: usage.cachedInputTokens,
                            outputTokens: usage.outputTokens,
                            thinkingTokens: usage.thinkingTokens
                        )
                    )
                }
            }
        }

        // 再读取 gen_metadata，它带有明确的模型规范名（field 19）、stepUUID（顶层 field 4）和完整 Token 统计（field 4）。
        var events: [AntigravityUsageEvent] = []
        var genStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT idx, data FROM gen_metadata WHERE data IS NOT NULL ORDER BY idx", -1, &genStmt, nil) == SQLITE_OK,
           let genStmt
        {
            defer { sqlite3_finalize(genStmt) }
            while sqlite3_step(genStmt) == SQLITE_ROW {
                let genIdx = Int(sqlite3_column_int(genStmt, 0))
                guard let blobPtr = sqlite3_column_blob(genStmt, 1) else { continue }
                let blobLen = Int(sqlite3_column_bytes(genStmt, 1))
                guard blobLen > 0 else { continue }
                let blob = Data(bytes: blobPtr, count: blobLen)

                guard let parsed = parseGenMetadata(blob), parsed.usage.hasTokens else { continue }
                let timestamp = parsed.usage.responseID.flatMap { stepTimestampByResponseID[$0] }
                    ?? parsed.stepUUID.flatMap { stepTimestampByStepUUID[$0] }
                    ?? fallbackDate
                let dedupe = parsed.usage.responseID ?? parsed.stepUUID ?? "\(conversationID)-gen-\(genIdx)"
                let rawModel = parsed.model ?? parsed.displayModel ?? "unknown"
                events.append(
                    AntigravityUsageEvent(
                        dedupeKey: dedupe,
                        conversationID: conversationID,
                        source: source,
                        timestamp: timestamp,
                        model: LocalAntigravityPricing.normalizedModel(rawModel),
                        inputTokens: parsed.usage.inputTokens,
                        cachedInputTokens: parsed.usage.cachedInputTokens,
                        outputTokens: parsed.usage.outputTokens,
                        thinkingTokens: parsed.usage.thinkingTokens
                    )
                )
            }
        }

        if let beforeState = opened.immutableBeforeState,
           IdleDatabaseState.read(at: url) != beforeState
        {
            return nil
        }

        return events.isEmpty ? fallbackStepEvents : events
    }

    /// 解析 `transcript.jsonl` 兜底日志中的 `PLANNER_RESPONSE` 行。
    static func parseTranscriptJSONL(
        at url: URL,
        conversationID: String,
        source: LocalAntigravityDataSource,
        fallbackDate: Date
    ) -> [AntigravityUsageEvent] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let isoWithFractional = ISO8601DateFormatter()
        isoWithFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoStandard = ISO8601DateFormatter()
        isoStandard.formatOptions = [.withInternetDateTime]

        var events: [AntigravityUsageEvent] = []
        for (lineIndex, rawLine) in content.split(separator: "\n").enumerated() {
            guard rawLine.contains("\"input_tokens\"") || rawLine.contains("\"output_tokens\""),
                  let data = rawLine.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            let inputTokens = int64Value(object["input_tokens"])
            let cachedTokens = int64Value(object["cache_read_tokens"])
            let outputTokens = int64Value(object["output_tokens"])
            let thinkingTokens = int64Value(object["thinking_tokens"])
            guard inputTokens > 0 || cachedTokens > 0 || outputTokens > 0 else { continue }

            let createdAt = (object["created_at"] as? String).flatMap {
                isoWithFractional.date(from: $0) ?? isoStandard.date(from: $0)
            } ?? fallbackDate
            let stepIndex = (object["step_index"] as? NSNumber)?.intValue ?? lineIndex
            let model = LocalAntigravityPricing.normalizedModel((object["model"] as? String) ?? "unknown")
            events.append(
                AntigravityUsageEvent(
                    dedupeKey: "\(conversationID)-tr-\(stepIndex)",
                    conversationID: conversationID,
                    source: source,
                    timestamp: createdAt,
                    model: model,
                    inputTokens: inputTokens,
                    cachedInputTokens: cachedTokens,
                    outputTokens: outputTokens,
                    thinkingTokens: thinkingTokens
                )
            )
        }
        return events
    }

    /// 将规范化事件列表按今日、近 7 天、本月、全部缓存、项目排行及逐日热力图聚合。
    static func aggregate(
        events: [AntigravityUsageEvent],
        presentSources: [LocalAntigravityDataSource],
        projectsByConversation: [String: ProjectDescriptor] = [:],
        catalog: LocalAntigravityPricingCatalog,
        now: Date,
        timeZone: TimeZone = .current
    ) -> LocalAntigravityUsageSnapshot {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let startOfToday = calendar.startOfDay(for: now)
        let startOfSevenDays = calendar.date(byAdding: .day, value: -6, to: startOfToday) ?? startOfToday
        let monthComponents = calendar.dateComponents([.year, .month], from: startOfToday)
        let startOfMonth = calendar.date(from: monthComponents) ?? startOfToday

        let dayKeyFormatter = DateFormatter()
        dayKeyFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayKeyFormatter.timeZone = timeZone
        dayKeyFormatter.dateFormat = "yyyy-MM-dd"

        let displayDateFormatter = DateFormatter()
        displayDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        displayDateFormatter.timeZone = timeZone
        displayDateFormatter.dateFormat = "yyyy/M/d"

        let heatmapLabelFormatter = DateFormatter()
        heatmapLabelFormatter.locale = Locale(identifier: "en_US_POSIX")
        heatmapLabelFormatter.timeZone = timeZone
        heatmapLabelFormatter.dateFormat = "MM/dd"

        // 预先构建最近 7 天（从 6 天前到今天）的有序日期槽，确保无消耗日也能稳定展示。
        var trendDays: [(key: String, display: String)] = []
        for offset in (-6...0) {
            if let date = calendar.date(byAdding: .day, value: offset, to: startOfToday) {
                trendDays.append((dayKeyFormatter.string(from: date), displayDateFormatter.string(from: date)))
            }
        }

        // 预先构建连续 365 天（含今天）的逐日槽位，与 Codex 的 LocalMenuUsageHeatmap 对齐。
        let heatmapDayCount = 365
        var heatmapDays: [(key: String, label: String)] = []
        heatmapDays.reserveCapacity(heatmapDayCount)
        for offset in (-(heatmapDayCount - 1)...0) {
            if let date = calendar.date(byAdding: .day, value: offset, to: startOfToday) {
                heatmapDays.append((dayKeyFormatter.string(from: date), heatmapLabelFormatter.string(from: date)))
            }
        }
        let heatmapDaySet = Set(heatmapDays.map(\.key))

        var todayAcc = PeriodAccumulator()
        var sevenDayAcc = PeriodAccumulator()
        var monthAcc = PeriodAccumulator()
        var allAcc = PeriodAccumulator()
        var dailyAccumulators: [String: DayAccumulator] = [:]

        for event in events {
            let dayKey = dayKeyFormatter.string(from: event.timestamp)
            let price = catalog.price(for: event.model, on: dayKey)
            let cost = price.map {
                LocalAntigravityPricing.estimateCost(
                    inputTokens: event.inputTokens,
                    cachedInputTokens: event.cachedInputTokens,
                    outputTokens: event.outputTokens,
                    price: $0
                )
            }
            let currency = price?.currency ?? "USD"

            let project = projectsByConversation[event.conversationID]
            allAcc.add(event, cost: cost, currency: currency, project: project)
            if event.timestamp >= startOfToday {
                todayAcc.add(event, cost: cost, currency: currency, project: project)
            }
            if event.timestamp >= startOfSevenDays {
                sevenDayAcc.add(event, cost: cost, currency: currency, project: project)
            }
            if event.timestamp >= startOfMonth {
                monthAcc.add(event, cost: cost, currency: currency, project: project)
            }
            if heatmapDaySet.contains(dayKey) {
                var dayAcc = dailyAccumulators[dayKey] ?? DayAccumulator()
                dayAcc.add(event, cost: cost, currency: currency)
                dailyAccumulators[dayKey] = dayAcc
            }
        }

        let dailyTrend: [LocalAntigravityDailyUsage] = trendDays.map { slot in
            let acc = dailyAccumulators[slot.key] ?? DayAccumulator()
            return LocalAntigravityDailyUsage(
                day: slot.key,
                displayDate: slot.display,
                inputTokens: acc.inputTokens,
                cachedInputTokens: acc.cachedInputTokens,
                outputTokens: acc.outputTokens,
                thinkingTokens: acc.thinkingTokens,
                requestCount: acc.requestCount,
                estimatedCost: acc.hasPricedCost ? acc.estimatedCost : nil,
                currency: acc.currency
            )
        }

        let dailyBuckets: [LocalCodexDailyUsageBucket] = heatmapDays.map { slot in
            let acc = dailyAccumulators[slot.key] ?? DayAccumulator()
            let total = acc.inputTokens + acc.cachedInputTokens + acc.outputTokens
            return LocalCodexDailyUsageBucket(
                id: slot.key,
                label: slot.label,
                tokens: total,
                estimatedCostUSD: acc.hasPricedCost ? acc.estimatedCost : nil
            )
        }

        let pricingSourceLabel = catalog.fetchedAt != nil ? "models.dev 公开 API 列表价估算" : "公开 API 列表价估算"

        return LocalAntigravityUsageSnapshot(
            fetchedAt: now,
            sources: presentSources,
            today: todayAcc.build(),
            sevenDays: sevenDayAcc.build(),
            thisMonth: monthAcc.build(),
            allCached: allAcc.build(),
            dailyTrend: dailyTrend,
            dailyBuckets: dailyBuckets,
            pricingSourceLabel: pricingSourceLabel
        )
    }

    // MARK: - Protobuf 字段提取

    private struct ParsedUsage {
        var inputTokens: Int64 = 0
        var cachedInputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var responseID: String?

        var hasTokens: Bool {
            inputTokens > 0 || cachedInputTokens > 0 || outputTokens > 0
        }
    }

    private struct ParsedGenMetadata {
        let model: String?
        let displayModel: String?
        let stepUUID: String?
        let usage: ParsedUsage
    }

    private struct ParsedStepMetadata {
        let timestamp: Date?
        let responseID: String?
        let stepUUID: String?
        let usage: ParsedUsage?
    }

    /// 解析 `gen_metadata.data`：顶层 field 1 为生成载荷（field 4 为 usage、field 19 为模型名），顶层 field 4 为 stepUUID。
    private static func parseGenMetadata(_ data: Data) -> ParsedGenMetadata? {
        var model: String?
        var displayModel: String?
        var stepUUID: String?
        var usage: ParsedUsage?

        for field in AntigravityProtobufReader.parseFields(data) {
            switch (field.number, field.value) {
            case let (1, .bytes(inner)):
                for sub in AntigravityProtobufReader.parseFields(inner) {
                    switch (sub.number, sub.value) {
                    case let (4, .bytes(usageData)):
                        usage = parseUsageMessage(usageData)
                    case let (19, .bytes(strData)):
                        model = String(data: strData, encoding: .utf8)
                    case let (21, .bytes(strData)):
                        displayModel = String(data: strData, encoding: .utf8)
                    default:
                        break
                    }
                }
            case let (4, .bytes(uuidData)):
                if let value = String(data: uuidData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty
                {
                    stepUUID = value
                }
            default:
                break
            }
        }
        guard let usage else { return nil }
        return ParsedGenMetadata(model: model, displayModel: displayModel, stepUUID: stepUUID, usage: usage)
    }

    /// 解析 `steps.metadata`：field 1 为创建时间 Timestamp(seconds, nanos)，field 9 为 usage，field 12 为 stepUUID。
    private static func parseStepMetadata(_ data: Data) -> ParsedStepMetadata {
        var timestamp: Date?
        var stepUUID: String?
        var usage: ParsedUsage?

        for field in AntigravityProtobufReader.parseFields(data) {
            switch (field.number, field.value) {
            case let (1, .bytes(tsData)):
                timestamp = parseProtobufTimestamp(tsData)
            case let (9, .bytes(usageData)):
                usage = parseUsageMessage(usageData)
            case let (12, .bytes(uuidData)):
                if let value = String(data: uuidData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !value.isEmpty
                {
                    stepUUID = value
                }
            default:
                break
            }
        }
        return ParsedStepMetadata(timestamp: timestamp, responseID: usage?.responseID, stepUUID: stepUUID, usage: usage)
    }

    /// 解析 Antigravity usage 子消息：2=新输入、3=总输出、5=缓存读取、7=response_id、9=思考输出。
    private static func parseUsageMessage(_ data: Data) -> ParsedUsage {
        var usage = ParsedUsage()
        for field in AntigravityProtobufReader.parseFields(data) {
            switch (field.number, field.value) {
            case let (2, .varint(v)):
                usage.inputTokens = Int64(bitPattern: v)
            case let (3, .varint(v)):
                usage.outputTokens = Int64(bitPattern: v)
            case let (5, .varint(v)):
                usage.cachedInputTokens = Int64(bitPattern: v)
            case let (7, .bytes(idData)):
                if let id = String(data: idData, encoding: .utf8), !id.isEmpty {
                    usage.responseID = id
                }
            case let (9, .varint(v)):
                usage.thinkingTokens = Int64(bitPattern: v)
            default:
                break
            }
        }
        return usage
    }

    /// 解析 google.protobuf.Timestamp（field 1 = seconds，field 2 = nanos）。
    private static func parseProtobufTimestamp(_ data: Data) -> Date? {
        var seconds: Int64?
        var nanos: Int64 = 0
        for field in AntigravityProtobufReader.parseFields(data) {
            switch (field.number, field.value) {
            case let (1, .varint(v)):
                seconds = Int64(bitPattern: v)
            case let (2, .varint(v)):
                nanos = Int64(bitPattern: v)
            default:
                break
            }
        }
        guard let seconds, seconds > 1_577_836_800 else { return nil }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    /// 安全提取 JSON 中的整型数值，过滤负数和布尔值。
    private static func int64Value(_ raw: Any?) -> Int64 {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        return max(0, number.int64Value)
    }

    // MARK: - 聚合累加器

    private struct ModelAccumulator {
        var inputTokens: Int64 = 0
        var cachedInputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var requestCount: Int = 0
        var estimatedCost: Double = 0
        var hasPricedCost = false
        var currency = "USD"
    }

    private struct DayAccumulator {
        var inputTokens: Int64 = 0
        var cachedInputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var requestCount: Int = 0
        var estimatedCost: Double = 0
        var hasPricedCost = false
        var currency = "USD"

        mutating func add(_ event: AntigravityUsageEvent, cost: Double?, currency: String) {
            inputTokens += event.inputTokens
            cachedInputTokens += event.cachedInputTokens
            outputTokens += event.outputTokens
            thinkingTokens += event.thinkingTokens
            requestCount += 1
            if let cost {
                estimatedCost += cost
                hasPricedCost = true
                self.currency = currency
            }
        }
    }

    private struct ProjectAccumulator {
        let name: String
        let path: String
        var conversationIDs: Set<String> = []
        var requestCount: Int = 0
        var totalTokens: Int64 = 0
        var estimatedCost: Double = 0
        var hasPricedCost = false
        var currency = "USD"
    }

    private struct PeriodAccumulator {
        var inputTokens: Int64 = 0
        var cachedInputTokens: Int64 = 0
        var outputTokens: Int64 = 0
        var thinkingTokens: Int64 = 0
        var requestCount: Int = 0
        var estimatedCost: Double = 0
        var pricedRequestCount: Int = 0
        var currency = "USD"
        var unpricedModels: Set<String> = []
        var byModel: [String: ModelAccumulator] = [:]
        var byProject: [String: ProjectAccumulator] = [:]

        mutating func add(
            _ event: AntigravityUsageEvent,
            cost: Double?,
            currency: String,
            project: ProjectDescriptor?
        ) {
            inputTokens += event.inputTokens
            cachedInputTokens += event.cachedInputTokens
            outputTokens += event.outputTokens
            thinkingTokens += event.thinkingTokens
            requestCount += 1

            var modelAcc = byModel[event.model] ?? ModelAccumulator()
            modelAcc.inputTokens += event.inputTokens
            modelAcc.cachedInputTokens += event.cachedInputTokens
            modelAcc.outputTokens += event.outputTokens
            modelAcc.thinkingTokens += event.thinkingTokens
            modelAcc.requestCount += 1

            if let cost {
                estimatedCost += cost
                pricedRequestCount += 1
                self.currency = currency
                modelAcc.estimatedCost += cost
                modelAcc.hasPricedCost = true
                modelAcc.currency = currency
            } else if event.model != "unknown" {
                unpricedModels.insert(event.model)
            }
            byModel[event.model] = modelAcc

            if let project {
                var projectAcc = byProject[project.path] ?? ProjectAccumulator(name: project.name, path: project.path)
                projectAcc.conversationIDs.insert(event.conversationID)
                projectAcc.requestCount += 1
                projectAcc.totalTokens += event.inputTokens + event.cachedInputTokens + event.outputTokens
                if let cost {
                    projectAcc.estimatedCost += cost
                    projectAcc.hasPricedCost = true
                    projectAcc.currency = currency
                }
                byProject[project.path] = projectAcc
            }
        }

        func build() -> LocalAntigravityUsageSummary {
            let models = byModel.map { model, acc in
                LocalAntigravityModelUsage(
                    model: model,
                    inputTokens: acc.inputTokens,
                    cachedInputTokens: acc.cachedInputTokens,
                    outputTokens: acc.outputTokens,
                    thinkingTokens: acc.thinkingTokens,
                    requestCount: acc.requestCount,
                    estimatedCost: acc.hasPricedCost ? acc.estimatedCost : nil,
                    currency: acc.currency
                )
            }.sorted { lhs, rhs in
                let leftCost = lhs.estimatedCost ?? -1
                let rightCost = rhs.estimatedCost ?? -1
                if leftCost != rightCost { return leftCost > rightCost }
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                return lhs.model < rhs.model
            }

            let projects = byProject.values.map { acc in
                LocalAntigravityProjectUsage(
                    name: acc.name,
                    path: acc.path,
                    conversationCount: acc.conversationIDs.count,
                    requestCount: acc.requestCount,
                    totalTokens: acc.totalTokens,
                    estimatedCost: acc.hasPricedCost ? acc.estimatedCost : nil,
                    currency: acc.currency
                )
            }.sorted { lhs, rhs in
                if lhs.totalTokens != rhs.totalTokens { return lhs.totalTokens > rhs.totalTokens }
                let leftCost = lhs.estimatedCost ?? -1
                let rightCost = rhs.estimatedCost ?? -1
                if leftCost != rightCost { return leftCost > rightCost }
                return lhs.name < rhs.name
            }

            return LocalAntigravityUsageSummary(
                inputTokens: inputTokens,
                cachedInputTokens: cachedInputTokens,
                outputTokens: outputTokens,
                thinkingTokens: thinkingTokens,
                requestCount: requestCount,
                estimatedCost: pricedRequestCount > 0 ? estimatedCost : nil,
                currency: currency,
                pricedRequestCount: pricedRequestCount,
                unpricedModels: unpricedModels.sorted(),
                models: models,
                projects: projects
            )
        }
    }
}
