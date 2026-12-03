// 本文件提供 Antigravity 常用模型（Google Gemini 与 Anthropic Claude）的公开 API 列表单价与远程价格缓存。
import CoreFoundation
import Foundation

/// 描述单个模型在特定币种下的每百万 Token 公开单价，可选支持长上下文阶梯价。
struct LocalAntigravityModelPrice: Codable, Equatable, Sendable {
    let inputPerMillion: Double
    let cachedInputPerMillion: Double?
    let outputPerMillion: Double
    let thresholdTokens: Int?
    let inputAboveThreshold: Double?
    let cachedInputAboveThreshold: Double?
    let outputAboveThreshold: Double?
    var currency: String = "USD"
    var source: String = "公开 API 列表价"
}

/// 维护 Antigravity 本机用量折算所需的公开单价与模型名归一化规则；未知模型不猜价。
enum LocalAntigravityPricing {
    /// 将 Antigravity 会话日志中的模型标识归一化为便于计价和分组展示的基础模型名。
    /// 例如 `gemini-4-neon-high`、`gemini-4-hydrogen-tiered-high` 会归并为 `gemini-4-neon`、`gemini-4-hydrogen`。
    static func normalizedModel(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return "unknown" }

        for prefix in ["google/", "anthropic/", "openai/"] where name.hasPrefix(prefix) {
            name = String(name.dropFirst(prefix.count))
        }
        // 去掉标准日期快照后缀，避免不同快照日期在明细中拆成多行。
        name = name.replacingOccurrences(of: "-\\d{4}-\\d{2}-\\d{2}$", with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: "-\\d{8}$", with: "", options: .regularExpression)

        // 依次剥离推理档位与分层调度后缀，保留模型主版本号。
        let suffixes = [
            "-tiered-xhigh", "-tiered-high", "-tiered-medium", "-tiered-low",
            "-xhigh", "-high", "-medium", "-low", "-tiered", "-n"
        ]
        var changed = true
        while changed {
            changed = false
            for suffix in suffixes where name.hasSuffix(suffix) && name.count > suffix.count {
                name = String(name.dropLast(suffix.count))
                changed = true
                break
            }
        }
        return name
    }

    /// 返回内置的公开 API 单价（核对于 2026-12-03 models.dev 列表）；未知模型返回 nil。
    static func builtinPrice(for model: String, on day: String? = nil) -> LocalAntigravityModelPrice? {
        let key = normalizedModel(model)

        // Google Gemini 系列公开美元列表价。
        if key == "gemini-4-neon" {
            return makeUSDPrice(input: 3.0, cachedInput: 0.15, output: 15.0)
        }
        if key == "gemini-4-carbon" || key == "gemini-4-argon" {
            return makeUSDPrice(input: 4.0, cachedInput: 0.20, output: 20.0)
        }
        if key == "gemini-4-hydrogen" {
            return makeUSDPrice(input: 1.5, cachedInput: 0.075, output: 7.5)
        }
        if key == "gemini-3.8-flash" || key == "gemini-3.7-flash" || key == "gemini-3.6-flash" {
            return makeUSDPrice(input: 0.75, cachedInput: 0.075, output: 3.75)
        }
        if key == "gemini-3.5-flash" {
            return makeUSDPrice(input: 1.5, cachedInput: 0.15, output: 9.0)
        }
        if key == "gemini-3.5-flash-lite" {
            return makeUSDPrice(input: 0.3, cachedInput: 0.03, output: 2.5)
        }
        if key == "gemini-3.1-pro-preview" || key == "gemini-3.1-pro" || key == "gemini-3.1-pro-preview-customtools" {
            return LocalAntigravityModelPrice(
                inputPerMillion: 2.0,
                cachedInputPerMillion: 0.2,
                outputPerMillion: 12.0,
                thresholdTokens: 200_000,
                inputAboveThreshold: 4.0,
                cachedInputAboveThreshold: 0.4,
                outputAboveThreshold: 18.0
            )
        }
        if key == "gemini-3.1-flash-lite" {
            return makeUSDPrice(input: 0.25, cachedInput: 0.025, output: 1.5)
        }
        if key == "gemini-3-flash-preview" || key == "gemini-3-flash" {
            return makeUSDPrice(input: 0.5, cachedInput: 0.05, output: 3.0)
        }
        if key == "gemini-2.5-pro" {
            return makeUSDPrice(input: 0.75, cachedInput: 0.075, output: 3.75)
        }
        if key == "gemini-2.5-flash" {
            return makeUSDPrice(input: 0.3, cachedInput: 0.03, output: 2.5)
        }
        if key == "gemini-2.5-flash-lite" {
            return makeUSDPrice(input: 0.1, cachedInput: 0.01, output: 0.4)
        }

        // Anthropic Claude 系列公开美元列表价（Antigravity 第三方模型组）。
        if key == "claude-opus-5-5" || key == "claude-opus-5.5" {
            return makeUSDPrice(input: 4.0, cachedInput: 0.20, output: 20.0)
        }
        if key == "claude-sonnet-5-5" || key == "claude-sonnet-5.5" {
            return makeUSDPrice(input: 2.0, cachedInput: 0.10, output: 10.0)
        }
        if key == "claude-opus-5" || key.hasPrefix("claude-opus-4") {
            return makeUSDPrice(input: 5.0, cachedInput: 0.50, output: 25.0)
        }
        if key == "claude-sonnet-5" {
            return makeUSDPrice(input: 2.0, cachedInput: 0.20, output: 10.0)
        }
        if key.hasPrefix("claude-sonnet-4") {
            return makeUSDPrice(input: 3.0, cachedInput: 0.30, output: 15.0)
        }

        // 若 Antigravity 调用了 GPT 系列模型，复用 Codex 侧已核对的单价表。
        if let codexPrice = LocalCodexPricing.price(for: key, on: day) {
            return LocalAntigravityModelPrice(
                inputPerMillion: codexPrice.inputPerMillion,
                cachedInputPerMillion: codexPrice.cachedInputPerMillion,
                outputPerMillion: codexPrice.outputPerMillion,
                thresholdTokens: codexPrice.thresholdTokens,
                inputAboveThreshold: codexPrice.inputAboveThreshold,
                cachedInputAboveThreshold: codexPrice.cachedInputAboveThreshold,
                outputAboveThreshold: codexPrice.outputAboveThreshold,
                currency: "USD",
                source: codexPrice.source
            )
        }
        return nil
    }

    /// 按单次调用的新输入、缓存读取与总输出 Token 计算等效费用；长上下文超过阈值时使用高阶单价。
    static func estimateCost(
        inputTokens: Int64,
        cachedInputTokens: Int64,
        outputTokens: Int64,
        price: LocalAntigravityModelPrice
    ) -> Double {
        let clampedInput = max(0, inputTokens)
        let clampedCached = max(0, cachedInputTokens)
        let clampedOutput = max(0, outputTokens)
        let totalPrompt = clampedInput + clampedCached
        let isAboveThreshold = price.thresholdTokens.map { totalPrompt > Int64($0) } ?? false

        let inputRate = isAboveThreshold ? (price.inputAboveThreshold ?? price.inputPerMillion) : price.inputPerMillion
        let cachedRate: Double = if isAboveThreshold {
            price.cachedInputAboveThreshold ?? price.cachedInputPerMillion ?? inputRate
        } else {
            price.cachedInputPerMillion ?? inputRate
        }
        let outputRate = isAboveThreshold ? (price.outputAboveThreshold ?? price.outputPerMillion) : price.outputPerMillion

        let inputCost = Double(clampedInput) / 1_000_000 * inputRate
        let cachedCost = Double(clampedCached) / 1_000_000 * cachedRate
        let outputCost = Double(clampedOutput) / 1_000_000 * outputRate
        return inputCost + cachedCost + outputCost
    }

    /// 构造标准单档美元价格，减少重复样板代码。
    private static func makeUSDPrice(input: Double, cachedInput: Double?, output: Double) -> LocalAntigravityModelPrice {
        LocalAntigravityModelPrice(
            inputPerMillion: input,
            cachedInputPerMillion: cachedInput,
            outputPerMillion: output,
            thresholdTokens: nil,
            inputAboveThreshold: nil,
            cachedInputAboveThreshold: nil,
            outputAboveThreshold: nil,
            currency: "USD",
            source: "公开 API 列表价"
        )
    }
}

/// 缓存 models.dev 中 Google 与 Anthropic 模型的远程价格，缺失或离线时平滑回退到内置单价。
struct LocalAntigravityPricingCatalog: Codable, Equatable, Sendable {
    var fetchedAt: Date?
    var prices: [String: LocalAntigravityModelPrice] = [:]

    /// 优先返回远程同步价格，未命中时回退至内置列表价。
    func price(for model: String, on day: String? = nil) -> LocalAntigravityModelPrice? {
        let key = LocalAntigravityPricing.normalizedModel(model)
        if let cached = prices[key] {
            return cached
        }
        return LocalAntigravityPricing.builtinPrice(for: key, on: day)
    }

    /// 合并 models.dev 中 google、anthropic、openai 三个供应商的有效 USD 价格行。
    mutating func merge(_ data: Data, now: Date) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        var parsed: [String: LocalAntigravityModelPrice] = [:]
        for providerKey in ["google", "anthropic", "openai"] {
            guard let provider = root[providerKey] as? [String: Any],
                  let models = provider["models"] as? [String: Any] else { continue }
            for id in models.keys.sorted() {
                guard !id.contains("/"),
                      let row = models[id] as? [String: Any],
                      let cost = row["cost"] as? [String: Any],
                      let price = Self.decodePrice(cost) else { continue }
                let normalized = LocalAntigravityPricing.normalizedModel(id)
                // 基础模型名优先于带日期后缀的快照名，保持映射稳定。
                if normalized != id.lowercased(), models[normalized] != nil {
                    continue
                }
                parsed[normalized] = price
            }
        }
        guard !parsed.isEmpty else { throw URLError(.cannotParseResponse) }
        prices.merge(parsed) { _, newer in newer }
        fetchedAt = now
    }

    /// 校验并解码单条 models.dev 价格对象；拒绝负数、布尔值及非法阶梯结构。
    private static func decodePrice(_ cost: [String: Any]) -> LocalAntigravityModelPrice? {
        guard let input = validNonNegativeNumber(cost["input"]),
              let output = validNonNegativeNumber(cost["output"]) else { return nil }
        let cached = cost["cache_read"].flatMap(validNonNegativeNumber)
        if cost["cache_read"] != nil && cached == nil { return nil }

        var threshold: Int?
        var longInput: Double?
        var longCached: Double?
        var longOutput: Double?

        if let tiers = cost["tiers"] as? [[String: Any]], tiers.count == 1,
           let tier = tiers[0]["tier"] as? [String: Any],
           tier["type"] as? String == "context",
           let size = validNonNegativeNumber(tier["size"]),
           size > 0, size <= Double(Int32.max), size.rounded() == size,
           let tierInput = validNonNegativeNumber(tiers[0]["input"]),
           let tierOutput = validNonNegativeNumber(tiers[0]["output"])
        {
            threshold = Int(size)
            longInput = tierInput
            longOutput = tierOutput
            longCached = tiers[0]["cache_read"].flatMap(validNonNegativeNumber)
        } else if let over200k = cost["context_over_200k"] as? [String: Any],
                  let tierInput = validNonNegativeNumber(over200k["input"]),
                  let tierOutput = validNonNegativeNumber(over200k["output"])
        {
            threshold = 200_000
            longInput = tierInput
            longOutput = tierOutput
            longCached = over200k["cache_read"].flatMap(validNonNegativeNumber)
        }

        return LocalAntigravityModelPrice(
            inputPerMillion: input,
            cachedInputPerMillion: cached,
            outputPerMillion: output,
            thresholdTokens: threshold,
            inputAboveThreshold: longInput,
            cachedInputAboveThreshold: longCached,
            outputAboveThreshold: longOutput,
            currency: "USD",
            source: "models.dev"
        )
    }

    /// 严格过滤非数字与布尔值，避免 JSON 中的 true/false 被 NSNumber 隐式转成 1/0。
    private static func validNonNegativeNumber(_ raw: Any?) -> Double? {
        guard let number = raw as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite,
              number.doubleValue >= 0 else { return nil }
        return number.doubleValue
    }
}

/// 串行管理 Antigravity 价格目录的磁盘缓存与按需刷新；失败时保留已有缓存或回退内置价。
actor LocalAntigravityPricingStore {
    static let shared = LocalAntigravityPricingStore(
        cacheURL: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexMeter/model-pricing/antigravity-models-dev-v1.json")
    )

    private let cacheURL: URL
    private let fetch: @Sendable () async throws -> Data
    private var catalog: LocalAntigravityPricingCatalog
    private var lastAttempt: Date?
    private var inFlight: Task<LocalAntigravityPricingCatalog, Never>?

    /// 从磁盘恢复上次成功拉取的价格目录；缺失或损坏时从空目录起步并回退内置单价。
    init(
        cacheURL: URL,
        fetch: @escaping @Sendable () async throws -> Data = { try await LocalCodexPricingStore.fetchCatalog() }
    ) {
        self.cacheURL = cacheURL
        self.fetch = fetch
        self.catalog = (try? Data(contentsOf: cacheURL)).flatMap {
            try? JSONDecoder().decode(LocalAntigravityPricingCatalog.self, from: $0)
        } ?? LocalAntigravityPricingCatalog()
    }

    /// 返回当前可用目录；24 小时内直接命中缓存，避免每次弹窗刷新触发外网请求。
    func snapshot(now: Date = Date()) async -> LocalAntigravityPricingCatalog {
        if let inFlight { return await inFlight.value }
        let age = catalog.fetchedAt.map { now.timeIntervalSince($0) } ?? .infinity
        guard age >= 86_400,
              lastAttempt.map({ now.timeIntervalSince($0) >= 900 }) ?? true else {
            return catalog
        }
        lastAttempt = now
        let task = Task { await self.refresh(now: now) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    /// 原子更新价格缓存；网络异常或解析失败时静默保持旧目录，不阻塞本地统计展示。
    private func refresh(now: Date) async -> LocalAntigravityPricingCatalog {
        do {
            let data = try await fetch()
            var updated = catalog
            try updated.merge(data, now: now)
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try JSONEncoder().encode(updated).write(to: cacheURL, options: .atomic)
            catalog = updated
        } catch {
            // 降级使用内置公开列表价。
        }
        return catalog
    }
}
