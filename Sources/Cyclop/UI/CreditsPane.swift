import CyclopLogic
import SwiftUI

private struct RowHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct CreditsPane: View {
    @ObservedObject var usage: ClaudeUsageStore
    @ObservedObject var codex: CodexUsageStore
    @ObservedObject var cursor: CursorUsageStore
    @ObservedObject var opencode: OpenCodeUsageStore
    @ObservedObject var antigravity: AntigravityUsageStore
    @ObservedObject var sessions: ProcessMonitorStore
    @ObservedObject var providers: UsageProviderSettings

    /// Cards would otherwise hug their own content — Claude's extra-usage
    /// line makes it taller than a plain two-row card — so every card is
    /// pinned to whichever one actually needs the most room, and they all
    /// end up the same size regardless of which has more lines.
    @State private var cardHeight: CGFloat?
    /// Provider whose in-card limit-reset details panel is currently open.
    @State private var expandedResets: UsageProvider?

    private var enabledProviders: [UsageProvider] { providers.enabled }

    private var columns: Int { UsageGrid.columns(for: enabledProviders.count) }

    var body: some View {
        Group {
            if enabledProviders.isEmpty {
                caption(localized("No usage cards enabled — turn some on in Settings"))
            } else {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns),
                    alignment: .leading,
                    spacing: 8
                ) {
                    ForEach(enabledProviders) { provider in
                        cell { content(for: provider) }
                            .frame(height: cardHeight)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(RowHeightKey.self) { cardHeight = $0 }
        .task(id: providers.isEnabled(.antigravity)) {
            guard providers.isEnabled(.antigravity) else { return }
            antigravity.reload(force: true)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(60))
                } catch {
                    return
                }
                antigravity.reload()
            }
        }
    }

    @ViewBuilder
    private func content(for provider: UsageProvider) -> some View {
        switch provider {
        case .claude: claudeContent
        case .codex: codexContent
        case .cursor: cursorContent
        case .opencode: opencodeContent
        case .antigravity: antigravityContent
        }
    }

    private func cell<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: RowHeightKey.self, value: proxy.size.height)
            }
        )
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.surface)
        )
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Claude

    @ViewBuilder
    private var claudeContent: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let resets = usage.snapshot?.limitResets(now: context.date)
            VStack(alignment: .leading, spacing: 6) {
                brand("CLAUDE", running: sessions.claudeCount, resets: resets, provider: .claude, now: context.date)
                cardBody(provider: .claude, resets: resets, now: context.date) {
                    if let snapshot = usage.snapshot {
                        row(title: localized("5-hour window"), percent: snapshot.fiveHour.utilization, resetsAt: snapshot.fiveHour.resetsAt)
                        row(title: localized("7-day window"), percent: snapshot.sevenDay.utilization, resetsAt: snapshot.sevenDay.resetsAt)
                        if let extra = snapshot.extraUsage, extra.isEnabled {
                            extraRow(extra)
                        }
                        if let resets, let urgent = resets.expiringSoon(now: context.date) {
                            expiryBanner(urgent: urgent, provider: .claude, now: context.date)
                        }
                    } else if usage.noCredentials {
                        caption(localized("Not signed in to Claude"))
                    } else {
                        caption(localized("Can't reach Claude"))
                    }
                }
            }
        }
    }

    private func extraRow(_ extra: ClaudeExtraUsage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(localized("Extra usage"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondary)
                Spacer(minLength: 4)
                if let used = extra.used, let limit = extra.limit {
                    Text("\(currency(used, extra.currency)) / \(currency(limit, extra.currency))")
                        .font(.system(size: 9).monospacedDigit())
                        .foregroundStyle(Theme.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
            bar(extra.utilization)
        }
    }

    // MARK: - Codex

    @ViewBuilder
    private var codexContent: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let resets = codex.limitResets?.active(at: context.date)
            VStack(alignment: .leading, spacing: 6) {
                brand("CODEX", running: sessions.codexCount, resets: resets, provider: .codex, now: context.date)
                cardBody(provider: .codex, resets: resets, now: context.date) {
                    if let rateLimits = codex.snapshot {
                        if let primary = rateLimits.primary {
                            row(title: windowLabel(minutes: primary.windowMinutes), percent: primary.currentPercent, resetsAt: primary.currentResetDate)
                        }
                        if let secondary = rateLimits.secondary {
                            row(title: windowLabel(minutes: secondary.windowMinutes), percent: secondary.currentPercent, resetsAt: secondary.currentResetDate)
                        }
                        if let credits = rateLimits.credits, credits.hasCredits, let balance = credits.balance {
                            HStack(spacing: 4) {
                                Text(localized("Extra usage"))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Theme.secondary)
                                Spacer(minLength: 4)
                                Text(CodexCreditBalance.formatted(balance, locale: Locale(identifier: appLanguage)))
                                    .font(.system(size: 9).monospacedDigit())
                                    .foregroundStyle(Theme.tertiary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                            }
                        }
                        if let resets, let urgent = resets.expiringSoon(now: context.date) {
                            expiryBanner(urgent: urgent, provider: .codex, now: context.date)
                        } else if let asOf = codex.asOf {
                            caption(Self.asOfLabel(for: asOf, now: context.date))
                        }
                    } else {
                        caption(localized("No Codex sessions found yet"))
                        if let resets, let urgent = resets.expiringSoon(now: context.date) {
                            expiryBanner(urgent: urgent, provider: .codex, now: context.date)
                        }
                    }
                }
            }
        }
    }

    private func windowLabel(minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return localized("Usage") }
        if minutes % 1440 == 0 { return localized("%d-day window", minutes / 1440) }
        return localized("%d-hour window", max(minutes / 60, 1))
    }

    // MARK: - Cursor

    @ViewBuilder
    private var cursorContent: some View {
        brand("CURSOR", running: sessions.cursorCount)
        if let snapshot = cursor.snapshot {
            row(title: localized("Cursor Models"), percent: snapshot.cursorModelsPercent, resetsAt: snapshot.resetDate)
            row(title: localized("Other Models"), percent: snapshot.otherModelsPercent)
        } else if cursor.noCredentials {
            caption(localized("Not signed in to Cursor"))
        } else {
            caption(localized("Can't reach Cursor"))
        }
    }

    // MARK: - OpenCode

    @ViewBuilder
    private var opencodeContent: some View {
        brand("OPENCODE", running: sessions.opencodeCount)
        if let snapshot = opencode.snapshot {
            row(title: localized("5-hour window"), percent: snapshot.rollingUsage?.usagePercent, resetsAt: snapshot.rollingUsage?.resetDate)
            row(title: localized("Weekly window"), percent: snapshot.weeklyUsage?.usagePercent, resetsAt: snapshot.weeklyUsage?.resetDate)
            row(title: localized("Monthly window"), percent: snapshot.monthlyUsage?.usagePercent, resetsAt: snapshot.monthlyUsage?.resetDate)
        } else if let stats = opencode.local {
            statRow(title: localized("Today"), value: Self.breakdownSummary(stats.today))
            statRow(title: localized("This month"), value: Self.breakdownSummary(stats.month))
            if !stats.modelCosts.isEmpty {
                statRow(title: localized("Cost"), value: Self.costSummary(stats.modelCosts))
            }
            if let asOf = stats.asOf {
                caption(Self.asOfLabel(for: asOf))
            }
        } else if opencode.noCredentials {
            caption(localized("Not signed in to OpenCode"))
        } else if opencode.unreachable {
            caption(localized("Can't reach OpenCode"))
        } else {
            caption(localized("No OpenCode sessions found yet"))
        }
    }

    // MARK: - Antigravity

    @ViewBuilder
    private var antigravityContent: some View {
        brand("ANTIGRAVITY")
        Group {
            switch antigravity.status {
            case .loading:
                caption(localized("Checking Antigravity limits…"))
            case .notSignedIn:
                caption(localized("Sign in to Antigravity to see limits"))
            case .unavailable:
                caption(localized("Antigravity limits unavailable"))
            case .ready(let quota):
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let groups = quota.groups
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(groups.indices, id: \.self) { index in
                                let group = groups[index]
                                HStack(spacing: 4) {
                                    Text(group.displayName)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(Theme.secondary)
                                        .lineLimit(1)
                                        .help(group.displayName)
                                    // Remembered numbers, not live ones: say how old.
                                    if let updated = group.updatedAt, context.date.timeIntervalSince(updated) > 600 {
                                        Text(Self.asOfLabel(for: updated, now: context.date))
                                            .font(.system(size: 8.5))
                                            .foregroundStyle(Theme.tertiary)
                                            .lineLimit(1)
                                    }
                                }
                                HStack(alignment: .top, spacing: 8) {
                                    ForEach(group.windows, id: \.period) { window in
                                        antigravityWindow(window, now: context.date)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 116)
                }
            }
        }
    }

    private func antigravityWindow(_ window: AntigravityQuota.Window, now: Date) -> some View {
        let isWeekly = window.period == .weekly
        let utilization = window.usedPercent(at: now)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Text(isWeekly ? localized("7d") : localized("5h"))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
                    .accessibilityLabel(isWeekly ? localized("Weekly window") : localized("5-hour window"))
                Spacer(minLength: 2)
                Text(percent(utilization))
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .foregroundStyle(color(for: utilization))
            }
            bar(utilization)
            if let reset = window.resetsAt, reset > now {
                let interval = reset.timeIntervalSince(now)
                Text(Self.elapsedFormatter.string(from: interval) ?? "—")
                    .font(.system(size: 8.5))
                    .foregroundStyle(Theme.tertiary)
                    .help(Self.resetLabel(for: reset))
                    .accessibilityLabel(Self.resetLabel(for: reset))
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Shared row

    /// A dot for whether the CLI is running right now, and how many —
    /// separate from the quota above it, since one changes by the minute and
    /// the other by the session. Providers with banked limit resets also carry
    /// a compact clickable badge on the trailing edge.
    private func brand(
        _ name: String,
        running: Int? = nil,
        resets: LimitResetSummary? = nil,
        provider: UsageProvider? = nil,
        now: Date = .now
    ) -> some View {
        HStack(spacing: 5) {
            Text(name)
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.8)
                .foregroundStyle(Theme.tertiary)
            if let running {
                Circle()
                    .fill(running > 0 ? Color.white.opacity(0.85) : Theme.hairline)
                    .frame(width: 5, height: 5)
                if running > 0 {
                    Text("\(running)")
                        .font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.secondary)
                }
            }
            Spacer(minLength: 4)
            if let resets, let provider {
                resetBadge(resets, provider: provider, now: now)
            }
        }
    }

    private func resetBadge(_ resets: LimitResetSummary, provider: UsageProvider, now: Date) -> some View {
        let isUrgent = resets.expiringSoon(now: now) != nil
        let isExpanded = expandedResets == provider
        return Button {
            withAnimation(Theme.contentAnimation) {
                expandedResets = isExpanded ? nil : provider
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: isExpanded ? "xmark" : "arrow.counterclockwise")
                    .font(.system(size: isExpanded ? 7.5 : 8.5, weight: .semibold))
                Text("\(resets.totalCount)")
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(isUrgent ? Color.yellow : Color.white.opacity(isExpanded ? 0.95 : 0.82))
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2)
            .background(
                Capsule().fill(
                    isUrgent
                        ? Color.yellow.opacity(isExpanded ? 0.24 : 0.16)
                        : Color.white.opacity(isExpanded ? 0.18 : 0.10)
                )
            )
            .overlay(
                Capsule().stroke(
                    isUrgent
                        ? Color.yellow.opacity(0.34)
                        : Color.white.opacity(isExpanded ? 0.24 : 0),
                    lineWidth: 0.75
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(Self.resetTooltip(for: resets, now: now))
    }

    /// Crossfades between the provider's normal usage bars and the in-card
    /// reset breakdown without changing the card's measured height or opening
    /// an external NSPopover that could trip `PointerWatcher`'s hover bounds.
    @ViewBuilder
    private func cardBody<Content: View>(
        provider: UsageProvider,
        resets: LimitResetSummary?,
        now: Date,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isExpanded = expandedResets == provider && resets != nil
        VStack(alignment: .leading, spacing: 6) {
            content()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(isExpanded ? 0 : 1)
        .allowsHitTesting(!isExpanded)
        .overlay(alignment: .topLeading) {
            if let resets, isExpanded {
                resetDetails(resets, now: now)
                    .transition(.opacity)
            }
        }
    }

    private func resetDetails(_ resets: LimitResetSummary, now: Date) -> some View {
        let grouped = resets.groupedGrants()
        return VStack(alignment: .leading, spacing: 5) {
            Text(localized("Available resets").uppercased())
                .font(.system(size: 8.5, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Theme.tertiary)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 4.5) {
                    if grouped.isEmpty {
                        resetGrantRow(
                            title: Self.grantTitle(LimitResetGrant(scope: .full, count: resets.totalCount, expiresAt: nil)),
                            expiresAt: nil,
                            now: now
                        )
                    } else {
                        ForEach(Array(grouped.enumerated()), id: \.offset) { _, grant in
                            resetGrantRow(
                                title: Self.grantTitle(grant),
                                expiresAt: grant.expiresAt,
                                now: now
                            )
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(Theme.contentAnimation) { expandedResets = nil }
        }
    }

    private func resetGrantRow(title: String, expiresAt: Date?, now: Date) -> some View {
        let urgent = expiresAt.map { $0 > now && $0.timeIntervalSince(now) <= 24 * 3600 } ?? false
        return HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if let expiresAt {
                Text(Self.expiryLabel(for: expiresAt, now: now, urgent: urgent))
                    .font(.system(size: 9.5, weight: urgent ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(urgent ? Color.yellow : Theme.tertiary)
                    .lineLimit(1)
            }
        }
    }

    private func expiryBanner(urgent: (count: Int, earliest: Date), provider: UsageProvider, now: Date) -> some View {
        Button {
            withAnimation(Theme.contentAnimation) {
                expandedResets = expandedResets == provider ? nil : provider
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8))
                Text(Self.urgentBannerLabel(count: urgent.count, earliest: urgent.earliest, now: now))
                    .font(.system(size: 8.5, weight: .medium).monospacedDigit())
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(Color.yellow)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.yellow.opacity(0.11))
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5))
            .foregroundStyle(Theme.tertiary)
    }

    private func row(title: String, percent value: Double?, resetsAt: Date? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.secondary)
                Spacer(minLength: 4)
                Text(percent(value))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(color(for: value))
            }
            bar(value)
            if let resetsAt {
                Text(Self.resetLabel(for: resetsAt))
                    .font(.system(size: 8.5))
                    .foregroundStyle(Theme.tertiary)
            }
        }
    }

    private func bar(_ utilization: Double?) -> some View {
        let fraction = min(max((utilization ?? 0) / 100, 0), 1)
        return GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.hairline)
                Capsule()
                    .fill(color(for: utilization))
                    .frame(width: max(proxy.size.width * fraction, fraction > 0 ? 4 : 0))
            }
        }
        .frame(height: 4)
    }

    private func percent(_ utilization: Double?) -> String {
        guard let utilization else { return "—" }
        return "\(Int(utilization.rounded()))%"
    }

    private func currency(_ value: Double, _ code: String?) -> String {
        String(format: "%.2f %@", value, code ?? "")
    }

    /// A plain label/value line without a bar — the OpenCode card's local
    /// mirror has no limit to fill a bar against, so raw numbers it is.
    private func statRow(title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.secondary)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(Theme.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    /// 5,567,993 → "5.6M", 1,234 → "1.2K" — tokens, which are otherwise
    /// digits nobody can scan.
    private static func compact(_ value: Int) -> String {
        if value >= 1_000_000 {
            return String(format: "%.1fM", Double(value) / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", Double(value) / 1_000)
        }
        return "\(value)"
    }

    /// "203K in · 20K out · 24K rea · 6.8M cache" — the same split `opencode
    /// stats` prints, minus the components the window has nothing of.
    private static func breakdownSummary(_ breakdown: OpenCodeTokenBreakdown) -> String {
        var parts: [String] = []
        if let value = breakdown.input, value > 0 { parts.append("\(compact(value)) in") }
        if let value = breakdown.output, value > 0 { parts.append("\(compact(value)) out") }
        if let value = breakdown.reasoning, value > 0 { parts.append("\(compact(value)) rea") }
        if let value = breakdown.cacheRead, value > 0 { parts.append("\(compact(value)) cache") }
        if let value = breakdown.cacheWrite, value > 0 { parts.append("\(compact(value)) cw") }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    /// "big-pickle $0.00 · haiku-4-5 $0.00" — one line per model, most
    /// expensive first, truncated if the tail runs long.
    private static func costSummary(_ costs: [(model: String, cost: Double)]) -> String {
        costs.map { "\($0.model) $\(String(format: "%.2f", $0.cost))" }
            .joined(separator: " · ")
    }

    /// White past halfway, amber once it starts to matter, red once there is
    /// barely anything left — the same three-stop read as a phone's battery
    /// icon, chosen because nobody has to learn it.
    private func color(for utilization: Double?) -> Color {
        guard let utilization else { return Theme.tertiary }
        if utilization >= 90 { return .red }
        if utilization >= 70 { return .yellow }
        return .white.opacity(0.85)
    }

    private static let elapsedFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.day, .hour, .minute]
        formatter.maximumUnitCount = 1
        formatter.unitsStyle = .abbreviated
        formatter.calendar?.locale = Locale(identifier: appLanguage)
        return formatter
    }()

    private static func resetLabel(for date: Date) -> String {
        let interval = date.timeIntervalSinceNow
        guard interval > 0, let span = elapsedFormatter.string(from: interval) else {
            return localized("resets any moment")
        }
        return localized("resets in %@", span)
    }

    private static func asOfLabel(for date: Date, now: Date = .now) -> String {
        let interval = now.timeIntervalSince(date)
        guard interval > 60, let span = elapsedFormatter.string(from: interval) else {
            return localized("as of just now")
        }
        return localized("as of %@ ago", span)
    }

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: appLanguage)
        formatter.setLocalizedDateFormatFromTemplate("d MMM")
        return formatter
    }()

    private static func grantTitle(_ grant: LimitResetGrant) -> String {
        let base: String
        switch grant.scope {
        case .full:
            base = localized("Full reset (5h + 7d)")
        case .session:
            base = localized("5-hour reset")
        case .weekly:
            base = localized("Weekly reset")
        case .named(let name):
            base = localized("%@ reset", name)
        }
        return grant.count > 1 ? "\(base) ×\(grant.count)" : base
    }

    private static func expiryLabel(for date: Date, now: Date, urgent: Bool) -> String {
        if urgent {
            let interval = max(date.timeIntervalSince(now), 60)
            if let span = elapsedFormatter.string(from: interval) {
                return localized("in %@", span)
            }
        }
        return localized("until %@", shortDateFormatter.string(from: date))
    }

    private static func urgentBannerLabel(count: Int, earliest: Date, now: Date) -> String {
        let interval = max(earliest.timeIntervalSince(now), 60)
        let span = elapsedFormatter.string(from: interval) ?? localized("any moment")
        if count == 1 {
            return localized("1 reset expires in %@", span)
        }
        return localized("%d resets expiring · %@", count, span)
    }

    private static func resetTooltip(for resets: LimitResetSummary, now: Date) -> String {
        let header = resets.totalCount == 1
            ? localized("%d limit reset available", resets.totalCount)
            : localized("%d limit resets available", resets.totalCount)
        let lines = resets.groupedGrants().map { grant -> String in
            let title = grantTitle(grant)
            guard let expiresAt = grant.expiresAt else { return title }
            let urgent = expiresAt > now && expiresAt.timeIntervalSince(now) <= 24 * 3600
            return "\(title) — \(expiryLabel(for: expiresAt, now: now, urgent: urgent))"
        }
        return lines.isEmpty ? header : ([header] + lines).joined(separator: "\n")
    }
}
