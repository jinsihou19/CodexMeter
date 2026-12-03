// Antigravity 下拉面板与设置页共用的 Tab 切换栏、本机消耗与 API 折算明细视图；视觉风格与 Codex 本机卡片保持一致。
import CodexMeterShared
import SwiftUI

/// 下拉面板顶部的供应商页签；启用 Antigravity 时在 Antigravity 与 Codex 之间切换。
enum MenuBarPopoverTab: String, CaseIterable, Identifiable {
    case antigravity
    case codex

    var id: String { rawValue }

    /// 返回页签显示标题；产品名保持品牌原样。
    var title: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .codex: return "Codex"
        }
    }
}

/// 低存在感的中性分段切换控件：选中态使用柔和毛玻璃底色，把高饱和度强调色留给核心数据与图表。
struct SubtleSegmentedControl<Option: Hashable & Identifiable>: View {
    @Environment(\.colorScheme) private var colorScheme
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var height: CGFloat = 21
    var font: Font = .caption2

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = selection == option
                Button {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(font.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: height)
                        .background(
                            RoundedRectangle(cornerRadius: max(4, height / 4), style: .continuous)
                                .fill(isSelected ? selectedFill : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: max(4, height / 4), style: .continuous)
                                .stroke(isSelected ? selectedBorder : Color.clear, lineWidth: 0.5)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: max(6, height / 4 + 2), style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.06))
        )
    }

    /// 深色与浅色模式下的柔和中性选中底色，确保可读性同时不抢主指标视觉焦点。
    private var selectedFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.white.opacity(0.86)
    }

    /// 选中滑块的极细描边，在半透明玻璃背景上维持清晰边界。
    private var selectedBorder: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
    }
}

/// 顶部分段式页签切换控件：满宽等分、柔和中性选中态，不与下方配额和费用指标争夺视觉焦点。
struct MenuBarPopoverTabBar: View {
    @Binding var selection: MenuBarPopoverTab

    var body: some View {
        SubtleSegmentedControl(
            options: MenuBarPopoverTab.allCases,
            selection: $selection,
            title: \.title,
            height: 24,
            font: .caption
        )
    }
}

/// 展示 Antigravity 本机（桌面 + CLI）Token 消耗、公开 API 美元估算、Token 构成、模型明细、项目排行及热力图趋势。
/// 区间与热力图模式由外部绑定传入，确保弹窗可见视图与高度测量副本状态完全一致，切换时不发生抽动。
struct AntigravityLocalUsageSection: View {
    let snapshot: LocalAntigravityUsageSnapshot?
    let formatter: UsageFormatter
    @Binding var selectedPeriod: LocalAntigravityUsagePeriod
    @Binding var heatmapMode: LocalUsageHeatmapMode
    let showsCardBackground: Bool
    let heatmapWeekCount: Int

    init(
        snapshot: LocalAntigravityUsageSnapshot?,
        formatter: UsageFormatter = UsageFormatter(language: currentAppLanguage()),
        selectedPeriod: Binding<LocalAntigravityUsagePeriod>,
        heatmapMode: Binding<LocalUsageHeatmapMode>,
        showsCardBackground: Bool = true,
        heatmapWeekCount: Int = 26
    ) {
        self.snapshot = snapshot
        self.formatter = formatter
        self._selectedPeriod = selectedPeriod
        self._heatmapMode = heatmapMode
        self.showsCardBackground = showsCardBackground
        self.heatmapWeekCount = heatmapWeekCount
    }

    var body: some View {
        Group {
            if showsCardBackground {
                cardContent
                    .menuSectionCard(padding: 8)
            } else {
                cardContent
            }
        }
    }

    /// 卡片主体：区间切换固定在顶部标题下方，保证点击时按钮位置与上方区域绝不位移。
    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerRow

            if let snapshot, snapshot.hasAnyUsage {
                let summary = snapshot.summary(for: selectedPeriod)

                periodPicker
                costHeader(summary: summary, snapshot: snapshot)
                overviewSection(summary: summary, snapshot: snapshot)
                Divider()
                modelBreakdownSection(summary)
                if !summary.projects.isEmpty {
                    Divider()
                    projectRankingSection(summary)
                }
                Divider()
                trendSection(snapshot)
            } else {
                emptyState
            }
        }
        .transaction { transaction in
            transaction.animation = nil
        }
    }

    /// 标题栏：与 Codex 一致的“消耗与成本”标题，右侧标明本地合并来源（如“桌面 + CLI”）。
    private var headerRow: some View {
        HStack {
            Label(AppLocalization.string("消耗与成本"), systemImage: "dollarsign.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if let snapshot, snapshot.hasAnyUsage {
                Text(localizedSources(snapshot.sources))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    /// 满宽等分四段区间切换栏；采用弱化中性选中态并禁用动画，避免抢焦点或引起布局抽动。
    private var periodPicker: some View {
        SubtleSegmentedControl(
            options: LocalAntigravityUsagePeriod.allCases,
            selection: $selectedPeriod,
            title: localizedPeriodTitle,
            height: 21,
            font: .caption2
        )
    }

    /// 主费用头：按当前所选区间显示美元估算金额，右侧保留估算口径与更新时间。
    private func costHeader(
        summary: LocalAntigravityUsageSummary,
        snapshot: LocalAntigravityUsageSnapshot
    ) -> some View {
        HStack(alignment: .lastTextBaseline) {
            VStack(alignment: .leading, spacing: 0) {
                Text(localizedCostHeading(for: selectedPeriod))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(AntigravityUsageTextFormatter.currency(summary.estimatedCost, currency: summary.currency))
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 1) {
                Text(AppLocalization.string("API 等效估算"))
                    .help(
                        AppLocalization.usesEnglish()
                            ? "Estimated from local Desktop & CLI logs using public API list prices (\(snapshot.pricingSourceLabel)); does not represent subscription billing."
                            : "按本机桌面端与 CLI 日志中的模型和 Token，以公开 API 列表价估算（\(snapshot.pricingSourceLabel)），不代表订阅账单。"
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(
                    AppLocalization.usesEnglish()
                        ? "Updated \(AntigravityUsageTextFormatter.shortClock(snapshot.fetchedAt)) · \(summary.currency)"
                        : "更新于 \(AntigravityUsageTextFormatter.shortClock(snapshot.fetchedAt)) · \(summary.currency)"
                )
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
            }
        }
    }

    /// 总览指标（今日 / 近 7 天 / 累计 / 调用）与 Token 构成比例条，与 Codex 保持同一视觉规范。
    private func overviewSection(
        summary: LocalAntigravityUsageSummary,
        snapshot: LocalAntigravityUsageSnapshot
    ) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 0) {
                metric("今日", snapshot.today.totalTokens)
                Divider().frame(height: 30).padding(.horizontal, 8)
                metric("近 7 天", snapshot.sevenDays.totalTokens)
                Divider().frame(height: 30).padding(.horizontal, 8)
                metric("累计", snapshot.allCached.totalTokens)
                Divider().frame(height: 30).padding(.horizontal, 8)
                metric(localized("调用", "Calls"), Int64(summary.requestCount))
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .firstTextBaseline) {
                    subsectionTitle("Token 构成")
                    Spacer()
                    Text("\(AppLocalization.string("缓存率")) \(cacheRateText(summary))")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                }
                tokenCompositionBar(summary)
                HStack(spacing: 12) {
                    costMetric("未缓存", summary.inputTokens, color: CodexMeterChartPalette.tokenInput, helpText: nil)
                    costMetric("缓存输入", summary.cachedInputTokens, color: CodexMeterChartPalette.tokenCachedInput, helpText: nil)
                    costMetric(
                        "输出",
                        summary.outputTokens,
                        color: CodexMeterChartPalette.tokenOutput,
                        helpText: summary.thinkingTokens > 0
                            ? (AppLocalization.usesEnglish()
                                ? "Includes \(formatter.tokenCount(summary.thinkingTokens)) thinking tokens"
                                : "含思考 \(formatter.tokenCount(summary.thinkingTokens))")
                            : nil
                    )
                }
            }
        }
    }

    /// 所选区间按模型排行：复用 Codex 排行行的序号、数值与暖橙细比例条样式。
    private func modelBreakdownSection(_ summary: LocalAntigravityUsageSummary) -> some View {
        let maximum = max(1, summary.models.map(\.totalTokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                subsectionTitle(localized("模型明细", "Models"))
                Spacer()
                Text(localizedPeriodTitle(selectedPeriod))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if summary.models.isEmpty {
                Text(localized("所选区间暂无消耗记录", "No usage in this period"))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(summary.models.prefix(5).enumerated()), id: \.element.id) { index, item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("\(index + 1)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 14, alignment: .trailing)
                                Text(item.model)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                Text(formatter.tokenCount(item.totalTokens))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.tertiary)
                                Text(AntigravityUsageTextFormatter.currency(item.estimatedCost, currency: item.currency))
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            GeometryReader { geometry in
                                Capsule()
                                    .fill(CodexMeterChartPalette.primary.opacity(index == 0 ? 0.9 : 0.64))
                                    .frame(width: max(4, geometry.size.width * CGFloat(item.totalTokens) / CGFloat(maximum)))
                            }
                            .frame(height: 2)
                            .padding(.leading, 20)
                        }
                    }
                }
            }
        }
    }

    /// 所选区间按项目（工作区）消耗排行，与 Codex 的“项目排行”视觉与交互保持一致。
    private func projectRankingSection(_ summary: LocalAntigravityUsageSummary) -> some View {
        let topProjects = Array(summary.projects.prefix(5))
        let maximum = max(1, topProjects.map(\.totalTokens).max() ?? 1)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                subsectionTitle("项目排行")
                Spacer()
                Text(localizedPeriodTitle(selectedPeriod))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(topProjects.enumerated()), id: \.element.id) { index, project in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text("\(index + 1)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                                .frame(width: 14, alignment: .trailing)
                            Text(project.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Text(
                                AppLocalization.usesEnglish()
                                    ? "\(project.conversationCount) chats"
                                    : "\(project.conversationCount) 会话"
                            )
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            Text(formatter.tokenCount(project.totalTokens))
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                            Text(AntigravityUsageTextFormatter.currency(project.estimatedCost, currency: project.currency))
                                .font(.caption.weight(.semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        GeometryReader { geometry in
                            Capsule()
                                .fill(CodexMeterChartPalette.primary.opacity(index == 0 ? 0.9 : 0.64))
                                .frame(width: max(4, geometry.size.width * CGFloat(project.totalTokens) / CGFloat(maximum)))
                        }
                        .frame(height: 2)
                        .padding(.leading, 20)
                    }
                    .help(project.path)
                }
            }
        }
    }

    /// 趋势热力图：直接复用 Codex 的 `LocalMenuUsageHeatmap`，支持“每日 / 每周 / 累计”切换与悬停成本查看。
    private func trendSection(_ snapshot: LocalAntigravityUsageSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(AppLocalization.string("趋势"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                SubtleSegmentedControl(
                    options: LocalUsageHeatmapMode.allCases,
                    selection: $heatmapMode,
                    title: { AppLocalization.string($0.title) },
                    height: 20,
                    font: .caption2
                )
                .frame(width: 132)
            }

            LocalMenuUsageHeatmap(
                buckets: snapshot.dailyBuckets,
                fetchedAt: snapshot.fetchedAt,
                mode: heatmapMode,
                formatter: formatter,
                weekCount: heatmapWeekCount
            )
        }
    }

    /// 绘制未缓存输入、缓存输入与输出的三段比例条，配色与 Codex `tokenComposition` 完全一致。
    private func tokenCompositionBar(_ summary: LocalAntigravityUsageSummary) -> some View {
        let total = max(1, summary.inputTokens + summary.cachedInputTokens + summary.outputTokens)
        return GeometryReader { geometry in
            let availableWidth = max(0, geometry.size.width - 4)
            HStack(spacing: 2) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(CodexMeterChartPalette.tokenInput.opacity(0.9))
                    .frame(width: availableWidth * CGFloat(summary.inputTokens) / CGFloat(total))
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(CodexMeterChartPalette.tokenCachedInput.opacity(0.82))
                    .frame(width: availableWidth * CGFloat(summary.cachedInputTokens) / CGFloat(total))
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(CodexMeterChartPalette.tokenOutput.opacity(0.82))
                    .frame(width: availableWidth * CGFloat(summary.outputTokens) / CGFloat(total))
            }
            .help(
                "\(AppLocalization.string("未缓存")) \(formatter.tokenCount(summary.inputTokens))，\(AppLocalization.string("缓存输入")) \(formatter.tokenCount(summary.cachedInputTokens))，\(AppLocalization.string("输出")) \(formatter.tokenCount(summary.outputTokens))"
            )
        }
        .frame(height: 8)
    }

    /// 生成纵向栏目紧凑小标题。
    private func subsectionTitle(_ title: String) -> some View {
        Text(AppLocalization.string(title))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
    }

    /// 生成四栏紧凑指标单元，沿用 `UsageFormatter.tokenCount` 与 Codex 单位一致。
    private func metric(_ title: String, _ value: Int64) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(AppLocalization.string(title))
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text(formatter.tokenCount(value))
                .font(.callout.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.72)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 生成 Token 构成下方的色条图例指标。
    private func costMetric(_ title: String, _ value: Int64, color: Color, helpText: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Capsule()
                .fill(color.opacity(0.88))
                .frame(width: 18, height: 2)
            Text(AppLocalization.string(title))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(formatter.tokenCount(value))
                .fontWeight(.semibold)
                .monospacedDigit()
        }
        .font(.caption2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(helpText ?? "")
    }

    /// 本机尚未扫描到 Antigravity 会话数据时的简洁空态提示。
    private var emptyState: some View {
        Label(
            localized("未检测到本机 Antigravity 消耗记录（支持桌面端与 CLI）。", "No local Antigravity usage logs found yet (Desktop & CLI)."),
            systemImage: "doc.text.magnifyingglass"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// 格式化缓存命中率百分比。
    private func cacheRateText(_ summary: LocalAntigravityUsageSummary) -> String {
        guard let rate = summary.cacheHitRate else { return "0%" }
        return "\(Int((rate * 100).rounded()))%"
    }

    /// 返回当前所选区间对应的费用标题。
    private func localizedCostHeading(for period: LocalAntigravityUsagePeriod) -> String {
        switch period {
        case .today: return localized("今日估算", "Today's estimate")
        case .sevenDays: return localized("近 7 天估算", "7-day estimate")
        case .thisMonth: return localized("本月估算", "Monthly estimate")
        case .allCached: return localized("累计估算", "Total estimate")
        }
    }

    /// 返回本地化的区间短标题。
    private func localizedPeriodTitle(_ period: LocalAntigravityUsagePeriod) -> String {
        switch period {
        case .today: return localized("今日", "Today")
        case .sevenDays: return localized("近 7 天", "7 Days")
        case .thisMonth: return localized("本月", "Month")
        case .allCached: return localized("全部", "All")
        }
    }

    /// 返回本地化的来源组合文案（如“桌面 + CLI” / “Desktop + CLI”）。
    private func localizedSources(_ sources: [LocalAntigravityDataSource]) -> String {
        let ordered = LocalAntigravityDataSource.allCases.filter { sources.contains($0) }
        guard !ordered.isEmpty else {
            return localized("本机缓存", "Local")
        }
        return ordered.map { source in
            switch source {
            case .desktop: return localized("桌面", "Desktop")
            case .cli: return "CLI"
            case .ide: return "IDE"
            }
        }.joined(separator: " + ")
    }

    /// 跟随当前应用语言选择中文或英文文案。
    private func localized(_ zh: String, _ en: String) -> String {
        AppLocalization.usesEnglish() ? en : zh
    }
}

/// 统一格式化 Antigravity 本机 Token 数量、币种金额与短时钟。
enum AntigravityUsageTextFormatter {
    /// 将 Token 总量格式化为紧凑英文单位（如 `32.09M`、`274.6K`），供测试与工具提示使用。
    static func compactTokens(_ tokens: Int64) -> String {
        let absValue = abs(tokens)
        if absValue >= 1_000_000_000 {
            return String(format: "%.2fB", Double(tokens) / 1_000_000_000)
        }
        if absValue >= 1_000_000 {
            return String(format: "%.2fM", Double(tokens) / 1_000_000)
        }
        if absValue >= 1_000 {
            return String(format: "%.1fK", Double(tokens) / 1_000)
        }
        return "\(tokens)"
    }

    /// 按原始计价币种格式化金额：美元显示 `$xx.xx`，若数据源为人民币则显示 `¥xx.xx`；缺失返回 `--`。
    static func currency(_ amount: Double?, currency: String = "USD") -> String {
        guard let amount, amount.isFinite else { return "--" }
        let symbol = currency.uppercased() == "CNY" ? "¥" : "$"
        return String(format: "%@%.2f", symbol, amount)
    }

    /// 将刷新时间戳格式化为 `HH:mm`。
    static func shortClock(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
