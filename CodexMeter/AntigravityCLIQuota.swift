// 读取独立安装或 Gemini Mac 随附的 agy 状态栏 JSON，供同一张 Antigravity 额度卡使用。
import AppKit
import CodexMeterShared
import Darwin
import Foundation

/// 启动短生命周期的 CLI 读取会话，只接收额度 JSON；会话用完即退出，不提交提示词。
enum AntigravityCLIQuota {
    // 用独立临时目录接收回调，状态栏命令仅提取 quota 与 email 字段，避免保存会话路径及正文元数据。
    private static let statusLineCommand = """
    umask 077
    directory=${CODEXMETER_AGY_QUOTA_DIRECTORY:?}
    raw=$(/usr/bin/mktemp "$directory/raw.XXXXXX") || exit 0
    file=$(/usr/bin/mktemp "$directory/quota.XXXXXX") || { /bin/rm -f "$raw"; exit 0; }
    /bin/cat > "$raw"
    if /usr/bin/plutil -extract quota json -o "$file" "$raw" 2>/dev/null; then
        email=$(/usr/bin/plutil -extract email raw -o - "$raw" 2>/dev/null || true)
        if [ -n "$email" ]; then
            printf '%s' "$email" > "$directory/email.txt"
        fi
        /bin/mv -f "$file" "$directory/quota.json"
    else
        /bin/rm -f "$file"
    fi
    /bin/rm -f "$raw"
    """

    /// 优先尝试独立 CLI，失败后再试 Gemini Mac 随附版本；没有可执行文件时交由调用方兜底。
    static func fetchIfInstalled(homeDirectory: URL, environment: [String: String]) async throws -> GeminiModelsSnapshot? {
        var lastError: Error?
        let candidates: [(URL?, GeminiModelsUsageSource)] = [
            (standaloneExecutable(homeDirectory: homeDirectory, environment: environment), .antigravityCLI),
            (bundledExecutable(), .geminiMacCLI)
        ]
        for (candidate, source) in candidates {
            guard let executable = candidate else { continue }
            do {
                return try await fetch(executable: executable, source: source)
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
        }
        if let lastError { throw lastError }
        return nil
    }

    /// GUI 启动时可能没有 Shell 的 PATH，先检查官方安装目录，再查环境中的绝对目录。
    static func standaloneExecutable(homeDirectory: URL, environment: [String: String]) -> URL? {
        let pathDirectories = (environment["PATH"] ?? "").split(separator: ":")
            .filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0), isDirectory: true) }
        let directories = [homeDirectory.appendingPathComponent(".local/bin", isDirectory: true)] + pathDirectories
        return directories.map { $0.appendingPathComponent("agy") }.first { isExecutableFile($0) }
    }

    /// 仅在受识别的 Gemini Mac 应用包中查找随附 CLI。
    private static func bundledExecutable() -> URL? {
        guard let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.GeminiMacOS"),
              Bundle(url: bundleURL)?.bundleIdentifier == "com.google.GeminiMacOS" else { return nil }
        let executable = bundleURL.appendingPathComponent("Contents/Helpers/agy")
        return isExecutableFile(executable) ? executable : nil
    }

    /// 跳过同名目录和不可执行的文件；允许安装器创建的符号链接。
    private static func isExecutableFile(_ url: URL) -> Bool {
        let files = FileManager.default
        var isDirectory: ObjCBool = false
        return files.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue && files.isExecutableFile(atPath: url.path)
    }

    /// 先通过状态栏回调读取（可同时拿到账号邮箱），失败后自动回退到官方 `agy usage --json` 子命令。
    private static func fetch(executable: URL, source: GeminiModelsUsageSource) async throws -> GeminiModelsSnapshot {
        try Task.checkCancellation()
        do {
            return try await fetchViaStatusLine(executable: executable, source: source)
        } catch {
            try Task.checkCancellation()
            if let fallback = try? await fetchViaUsageCommand(executable: executable, source: source) {
                return fallback
            }
            throw error
        }
    }

    /// 为一次读取创建私有会话。PTY 只让官方状态栏回调运行，终端输出直接丢弃。
    private static func fetchViaStatusLine(executable: URL, source: GeminiModelsUsageSource) async throws -> GeminiModelsSnapshot {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("codexmeter-agy-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let quotaFile = directory.appendingPathComponent("quota.json")
        let emailFile = directory.appendingPathComponent("email.txt")
        let override = try JSONSerialization.data(withJSONObject: ["statusLine": [
            "type": "command", "command": statusLineCommand, "enabled": true
        ]])

        var master: Int32 = -1
        var slave: Int32 = -1
        var size = winsize(ws_row: 30, ws_col: 110, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            throw GeminiModelsUsageClientError.notAvailable("无法启动 Antigravity CLI 额度读取会话。")
        }
        defer { close(master) }
        let terminal = FileHandle(fileDescriptor: slave, closeOnDealloc: true)
        guard fcntl(master, F_SETFL, O_NONBLOCK) != -1 else {
            throw GeminiModelsUsageClientError.notAvailable("无法初始化 Antigravity CLI 额度读取会话。")
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["--settings", String(decoding: override, as: UTF8.self), "--log-file", "/dev/null"]
        process.currentDirectoryURL = directory
        var environment = ProcessInfo.processInfo.environment
        environment["TERM"] = "dumb"
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        environment["CODEXMETER_AGY_QUOTA_DIRECTORY"] = directory.path
        process.environment = environment
        process.standardInput = terminal
        process.standardOutput = terminal
        process.standardError = terminal
        try process.run()
        defer { stop(process) }
        try terminal.close()

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        var discardedOutput = [UInt8](repeating: 0, count: 8192)
        while clock.now < deadline {
            try Task.checkCancellation()
            _ = discardedOutput.withUnsafeMutableBytes { read(master, $0.baseAddress, $0.count) }
            if let data = try? Data(contentsOf: quotaFile) {
                let email = (try? String(contentsOf: emailFile, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedEmail = (email?.isEmpty == false) ? email : nil
                if let snapshot = parse(data, fetchedAt: .now, source: source, accountEmail: normalizedEmail) {
                    return snapshot
                }
            }
            guard process.isRunning else { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw GeminiModelsUsageClientError.notAvailable("Antigravity CLI 未返回额度，请检查 agy 的登录状态。")
    }

    /// 无 PTY 兜底通道：直接调用官方 `agy usage --json` 子命令，避免状态栏协议变更导致无法读取额度。
    private static func fetchViaUsageCommand(executable: URL, source: GeminiModelsUsageSource) async throws -> GeminiModelsSnapshot {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = ["usage", "--json"]
        var environment = ProcessInfo.processInfo.environment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1"
        process.environment = environment

        let stdoutPipe = Pipe()
        let devNullInput = FileHandle(forReadingAtPath: "/dev/null")
        let devNullError = FileHandle(forWritingAtPath: "/dev/null")
        process.standardInput = devNullInput
        process.standardOutput = stdoutPipe
        process.standardError = devNullError

        try process.run()
        defer {
            stop(process)
            try? devNullInput?.close()
            try? devNullError?.close()
        }

        // 在独立线程持续排空 stdout，避免输出超过 Pipe 缓冲区时子进程阻塞。
        let outputTask = Task.detached(priority: .utility) {
            stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while process.isRunning && clock.now < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(150))
        }
        if process.isRunning {
            stop(process)
            outputTask.cancel()
            throw GeminiModelsUsageClientError.notAvailable("Antigravity CLI usage 命令超时。")
        }

        let data = await outputTask.value
        guard process.terminationStatus == 0,
              let snapshot = parseUsageCommandJSON(data, fetchedAt: .now, source: source) else {
            throw GeminiModelsUsageClientError.notAvailable("Antigravity CLI usage 命令未返回有效额度。")
        }
        return snapshot
    }

    /// 解析 `agy usage --json` 输出中的 `command.data.groups`，保持与状态栏通道一致的分组与窗口顺序。
    static func parseUsageCommandJSON(
        _ data: Data,
        fetchedAt: Date,
        source: GeminiModelsUsageSource
    ) -> GeminiModelsSnapshot? {
        // 兼容 stdout 前部可能出现的控制字符或旋转提示，定位顶层 JSON 对象起始位置。
        let jsonData: Data
        if let startIndex = data.firstIndex(of: UInt8(ascii: "{")) {
            jsonData = data.subdata(in: startIndex..<data.endIndex)
        } else {
            return nil
        }

        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let rawGroups = payload["groups"] as? [[String: Any]] else {
            return nil
        }

        let groups: [GeminiQuotaGroup] = rawGroups.compactMap { rawGroup in
            guard let name = rawGroup["name"] as? String, !name.isEmpty,
                  let rawBuckets = rawGroup["buckets"] as? [[String: Any]] else {
                return nil
            }
            let windows: [GeminiQuotaWindow] = rawBuckets.compactMap { bucket in
                guard bucket["disabled"] as? Bool != true,
                      let bucketID = bucket["id"] as? String, !bucketID.isEmpty,
                      let fraction = bucket["remaining_fraction"] as? NSNumber,
                      CFGetTypeID(fraction) != CFBooleanGetTypeID(),
                      (0...1).contains(fraction.doubleValue) else {
                    return nil
                }
                let title = (bucket["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? bucketID
                let resetTime = (bucket["reset_time"] as? String).flatMap { parseValidResetTime($0) }
                let description = (bucket["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return GeminiQuotaWindow(
                    bucketId: bucketID,
                    title: title,
                    remainingFraction: fraction.doubleValue,
                    resetsAt: resetTime,
                    resetDescription: resetTime == nil ? description : nil
                )
            }.sorted { lhs, rhs in
                windowSortOrder(lhs.bucketId) < windowSortOrder(rhs.bucketId)
            }
            guard !windows.isEmpty else { return nil }
            return GeminiQuotaGroup(
                id: canonicalGroupID(name: name, bucketIDs: windows.map(\.bucketId)),
                title: name,
                windows: windows
            )
        }

        guard !groups.isEmpty else { return nil }
        return GeminiModelsSnapshot(fetchedAt: fetchedAt, source: source, groups: groups)
    }

    /// 解析 ISO8601 重置时间，并过滤 Unix 0（1970-01-01）之类的未使用占位时间戳。
    private static func parseValidResetTime(_ value: String) -> Date? {
        let parsed = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
        return parsed.flatMap { $0.timeIntervalSince1970 > 86_400 ? $0 : nil }
    }

    /// 将组名和桶前缀映射为稳定分组 ID，确保设置页筛选和提醒命名空间与状态栏通道一致。
    /// 带版本号的独立 Gemini 分组（如 `Gemini 4 Argon`）保留独立 ID，避免与通用 `Gemini Models` 冲突。
    private static func canonicalGroupID(name: String, bucketIDs: [String]) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVersionDigit = trimmed.contains(where: \.isNumber)
        if hasVersionDigit {
            return trimmed
                .lowercased()
                .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        }
        if bucketIDs.contains(where: { $0.hasPrefix("gemini-") }) || trimmed.localizedCaseInsensitiveContains("gemini") {
            return "gemini-models"
        }
        if bucketIDs.contains(where: { $0.hasPrefix("3p-") }) || trimmed.localizedCaseInsensitiveContains("claude") {
            return "claude-gpt-models"
        }
        return trimmed
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// 统一窗口展示顺序：5 小时短周期在前，周周期在后。
    private static func windowSortOrder(_ bucketID: String) -> Int {
        if bucketID.hasSuffix("-5h") { return 0 }
        if bucketID.hasSuffix("-weekly") { return 1 }
        return 2
    }

    /// 只停止本次读取创建的子进程，退出通知由 Foundation 异步处理，避免刷新任务卡在等待退出。
    private static func stop(_ process: Process) {
        if process.isRunning {
            process.terminate()
            for _ in 0..<10 where process.isRunning { usleep(20_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    /// 将状态栏报告的桶映射为已有分组；未知、禁用或未测量的窗口不生成占位额度。
    static func parse(
        _ data: Data,
        fetchedAt: Date,
        source: GeminiModelsUsageSource,
        accountEmail: String? = nil
    ) -> GeminiModelsSnapshot? {
        guard let quotas = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: Any]] else { return nil }
        let gemini = group(in: quotas, prefix: "gemini", id: "gemini-models", title: "Gemini Models", fetchedAt: fetchedAt)
        guard let gemini else { return nil }
        let others = group(in: quotas, prefix: "3p", id: "claude-gpt-models", title: "Claude and GPT models", fetchedAt: fetchedAt)
        return GeminiModelsSnapshot(
            fetchedAt: fetchedAt,
            source: source,
            accountEmail: accountEmail,
            groups: [gemini] + [others].compactMap { $0 }
        )
    }

    /// 按稳定桶名识别周期；重置时优先使用服务器时间，其次使用同一回调给出的剩余秒数。
    /// CLI 对未使用过的 3p 桶常返回 Unix 0（1970-01-01）与 0 秒占位，这类占位值按未知重置时间处理。
    private static func group(in quotas: [String: [String: Any]], prefix: String, id: String, title: String,
                              fetchedAt: Date) -> GeminiQuotaGroup? {
        let windows = [("5h", "Five Hour Limit Remaining"), ("weekly", "Weekly Limit Remaining")].compactMap {
            suffix, label -> GeminiQuotaWindow? in
            let bucketID = "\(prefix)-\(suffix)"
            guard let bucket = quotas[bucketID], bucket["disabled"] as? Bool != true,
                  let fraction = bucket["remaining_fraction"] as? NSNumber,
                  CFGetTypeID(fraction) != CFBooleanGetTypeID(), (0...1).contains(fraction.doubleValue) else { return nil }
            let resetTime = (bucket["reset_time"] as? String).flatMap { parseValidResetTime($0) }
            let resetInterval = (bucket["reset_in_seconds"] as? Int).flatMap { seconds in
                (1...604_800).contains(seconds) ? fetchedAt.addingTimeInterval(Double(seconds)) : nil
            }
            return GeminiQuotaWindow(bucketId: bucketID, title: label, remainingFraction: fraction.doubleValue,
                                     resetsAt: resetTime ?? resetInterval)
        }
        return windows.isEmpty ? nil : GeminiQuotaGroup(id: id, title: title, windows: windows)
    }
}
