import AppKit
import SwiftUI

// MARK: - Canonical Icon Mapping Helper

private func canonicalRelayIconId(_ raw: String) -> String {
    switch raw.lowercased() {
    case "antigravity", "agy": return "antigravity"
    case "codex", "chatgpt": return "codex"
    case "claude", "claude-code": return "claude-code"
    case "gemini", "gemini-cli": return "gemini-cli"
    case "cursor": return "cursor"
    case "windsurf": return "windsurf"
    default: return raw
    }
}

// MARK: - Live Relay Status Banner (Main Dashboard)

/// Appears gracefully right beneath the Hero Card whenever a cross-agent relay is running
/// or has a recent verdict/decision awaiting attention. Zero height & zero redraws when idle.
struct RelayStatusBannerView: View {
    let app: AppController
    @ObservedObject var relay: AgentRelayController
    let clock: PopoverClockState
    @ObservedObject var l10n: L10n = L10n.shared

    var body: some View {
        let _ = l10n.preference
        if relay.config.showStatusBanner, let snap = relay.activeRelay {
            let accent = phaseAccentColor(for: snap)

            VStack(alignment: .leading, spacing: 7) {
                // Row 1: From -> To route + live timer + verdict badge + settings/dismiss
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        AgentBrandIconView(
                            agentId: canonicalRelayIconId(snap.fromAgent),
                            isActive: snap.phase == .running,
                            statusColor: accent,
                            size: 20
                        )
                        Text(snap.fromDisplayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .lineLimit(1)

                        HStack(spacing: 2) {
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(accent)
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(accent.opacity(0.18), in: Capsule())

                        AgentBrandIconView(
                            agentId: canonicalRelayIconId(snap.toAgent),
                            isActive: snap.phase == .running,
                            statusColor: accent,
                            size: 20
                        )
                        Text(snap.toDisplayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if snap.phase == .running {
                        RelayLiveTimerPill(snapshot: snap, clock: clock, color: accent)
                    } else {
                        Text(phaseBadgeText(for: snap))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(accent.opacity(0.18), in: Capsule())
                    }

                    Button(action: {
                        app.openRelay(returnTo: .main)
                    }) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.65))
                            .frame(width: 20, height: 20)
                            .background(Color.white.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("流转设置", "Relay Settings"))

                    Button(action: {
                        withAnimation(IrisMotion.micro) {
                            relay.dismissActiveRelay()
                        }
                    }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Color.white.opacity(0.58))
                            .frame(width: 18, height: 18)
                            .background(Color.white.opacity(0.05), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(L10n.tr("隐藏流转卡片", "Dismiss relay banner"))
                }

                // Row 2: Mode + Round + Permission + Project metadata
                HStack(spacing: 5) {
                    metaChip(snap.mode.displayName, icon: snap.mode.iconName, color: accent)
                    metaChip(
                        L10n.tr("第 \(snap.round)/\(snap.maxRounds) 轮", "R\(snap.round)/\(snap.maxRounds)"),
                        icon: nil,
                        color: Color.white.opacity(0.80)
                    )
                    metaChip(
                        snap.permissionLabel,
                        icon: snap.allowWrite ? "pencil" : "lock.fill",
                        color: snap.allowWrite ? .orange : .teal
                    )
                    if !snap.project.isEmpty {
                        Text(snap.project)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.white.opacity(0.66))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    if snap.phase != .running {
                        Text(snap.formattedElapsed(now: snap.updatedAt))
                            .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.56))
                    }
                }

                // Row 3: Findings counts + concise summary (when returned)
                if snap.phase != .running {
                    if snap.p0Count > 0 || snap.p1Count > 0 || snap.p2Count > 0 || snap.decisionsCount > 0 {
                        HStack(spacing: 5) {
                            if snap.p0Count > 0 {
                                severityPill("P0 \(snap.p0Count)", color: .red)
                            }
                            if snap.p1Count > 0 {
                                severityPill("P1 \(snap.p1Count)", color: .orange)
                            }
                            if snap.p2Count > 0 {
                                severityPill("P2 \(snap.p2Count)", color: .cyan)
                            }
                            if snap.decisionsCount > 0 {
                                severityPill(L10n.tr("待拍板 \(snap.decisionsCount)", "Decisions \(snap.decisionsCount)"), color: .purple)
                            }
                            Spacer(minLength: 0)
                        }
                    }

                    if !snap.summary.isEmpty {
                        Text(snap.summary)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.84))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if !snap.reportPath.isEmpty {
                        HStack {
                            Spacer()
                            Button(action: {
                                relay.openReport(snap)
                            }) {
                                Label(L10n.tr("查看完整报告", "Open Report"), systemImage: "doc.text.magnifyingglass")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(accent)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(11)
            .liquidGlassCard(cornerRadius: 15)
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(accent.opacity(snap.phase == .running ? 0.34 : 0.24), lineWidth: 1)
            )
            .transition(IrisMotion.expandReveal)
        }
    }

    private func phaseAccentColor(for snap: RelaySnapshot) -> Color {
        switch snap.phase {
        case .running:
            return Color(red: 0.16, green: 0.89, blue: 0.62)
        case .waiting:
            return .purple
        case .error:
            return .red
        case .completed:
            switch snap.verdict {
            case .approve: return Color(red: 0.16, green: 0.89, blue: 0.36)
            case .changesRequested: return .orange
            case .needsUserDecision: return .purple
            case .blocked: return .red
            case .unknown: return .teal
            }
        }
    }

    private func phaseBadgeText(for snap: RelaySnapshot) -> String {
        switch snap.phase {
        case .running: return L10n.tr("流转中", "Relaying")
        case .waiting: return L10n.tr("需你拍板", "Decision")
        case .error: return L10n.tr("执行异常", "Error")
        case .completed: return snap.verdict.badgeText
        }
    }

    private func metaChip(_ text: String, icon: String?, color: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 9.5, weight: .semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.14), in: Capsule())
    }

    private func severityPill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .bold, design: .rounded))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
    }
}

private struct RelayLiveTimerPill: View {
    let snapshot: RelaySnapshot
    @ObservedObject var clock: PopoverClockState
    let color: Color

    var body: some View {
        let elapsed = snapshot.formattedElapsed(now: clock.now)
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(elapsed)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(color)
                .contentTransition(.numericText(countsDown: false))
                .animation(.snappy(duration: 0.28, extraBounce: 0.0), value: elapsed)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(color.opacity(0.16), in: Capsule())
    }
}

// MARK: - Cross-Agent Relay Settings Sub-Page

struct RelaySettingsPage: View {
    let app: AppController
    @ObservedObject var relay: AgentRelayController
    @ObservedObject var l10n: L10n = L10n.shared
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference

        VStack(alignment: .leading, spacing: 10) {
            SubPageHeaderBar(
                title: L10n.tr("跨 Agent 流转", "Agent Relay"),
                onBack: onBack,
                trailing: {
                    Button(action: {
                        relay.refreshEnvironmentAndHistory()
                        app.showToast(L10n.tr("已刷新流转环境与历史", "Refreshed relay status"))
                    }) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(TactileButtonStyle(pressScale: 0.92))
                    .liquidGlassPill(tint: nil)
                }
            )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    statusAndVisibilityCard
                    targetAgentsCard
                    strategyConfigCard
                    recentRelaysCard
                }
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 540)
            .mask(SoftScrollFadeMask(bottomFade: 14))
        }
    }

    private var statusAndVisibilityCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle(isOn: Binding(
                get: { relay.config.enabled },
                set: { relay.config.enabled = $0 }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("启用跨 Agent 流转配置同步", "Enable Cross-Agent Relay Sync"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("同步默认策略至 ~/.agentiris/relay-config.json", "Sync defaults to ~/.agentiris/relay-config.json"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider().opacity(0.18)

            Toggle(isOn: Binding(
                get: { relay.config.showStatusBanner },
                set: { relay.config.showStatusBanner = $0 }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("主面板展示流转状态卡片", "Show Live Relay Card on Dashboard"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("平时隐藏零占位，仅流转进行中或出结论时浮现", "Hidden while idle; appears during active handoffs & verdicts"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            HStack(spacing: 6) {
                envStatusPill(
                    title: "agent-relay CLI",
                    ready: relay.relayCliInstalled
                )
                envStatusPill(
                    title: L10n.tr("AGY 插件", "AGY Plugin"),
                    ready: relay.relayPluginInstalled
                )
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private var targetAgentsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("默认流转目标 CLI", "Default Target CLI"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.tr("点击设为默认", "Tap to select"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.56))
            }

            VStack(spacing: 6) {
                ForEach(RelayTarget.allCases) { target in
                    let probe = relay.detectedTargets.first(where: { $0.target == target })
                    let installed = probe?.installed ?? false
                    let authReady = probe?.authReady ?? false
                    let authLabel = probe?.authLabel ?? ""
                    let selected = relay.config.defaultTarget == target

                    HStack(spacing: 9) {
                        AgentBrandIconView(
                            agentId: canonicalRelayIconId(target.rawValue),
                            isActive: selected && installed,
                            statusColor: installed ? (authReady ? .green : .orange) : .secondary,
                            size: 26
                        )

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(target.displayName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.95))
                                if selected {
                                    Text(L10n.tr("默认", "Default"))
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.teal)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.teal.opacity(0.20), in: Capsule())
                                }
                            }
                            Text(
                                installed
                                    ? (authReady
                                        ? L10n.tr("已安装 · \(authLabel) 已就绪", "Installed · \(authLabel) ready")
                                        : L10n.tr("已安装 · \(authLabel)", "Installed · \(authLabel)"))
                                    : L10n.tr("未安装 · 点击右侧复制安装命令", "Not installed · copy install cmd")
                            )
                            .font(.system(size: 10.5))
                            .foregroundStyle(installed ? Color.white.opacity(0.72) : Color.white.opacity(0.52))
                        }

                        Spacer(minLength: 4)

                        if installed {
                            Button(action: {
                                withAnimation(IrisMotion.micro) {
                                    relay.config.defaultTarget = target
                                }
                                app.showToast(L10n.tr("默认流转目标：\(target.displayName)", "Default target: \(target.displayName)"))
                            }) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 16))
                                    .foregroundStyle(selected ? .teal : Color.white.opacity(0.35))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Button(action: {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(target.installCommand, forType: .string)
                                app.showToast(L10n.tr("已复制 \(target.installCommand)", "Copied \(target.installCommand)"))
                            }) {
                                Text(L10n.tr("复制安装", "Copy Cmd"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.teal.opacity(0.16), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        selected ? Color.white.opacity(0.085) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(selected ? Color.teal.opacity(0.40) : Color.white.opacity(0.06), lineWidth: 1)
                    )
                }
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private var strategyConfigCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.tr("流转策略与安全边界", "Relay Policy & Guardrails"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            // Default Mode
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.tr("默认流转模式", "Default Mode"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.86))
                HStack(spacing: 4) {
                    ForEach(RelayMode.allCases) { mode in
                        let selected = relay.config.defaultMode == mode
                        Button(action: {
                            withAnimation(IrisMotion.micro) {
                                relay.config.defaultMode = mode
                            }
                        }) {
                            Text(mode.displayName)
                                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .primary : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.white.opacity(0.14) : Color.white.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.teal.opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
                                )
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.96))
                    }
                }
            }

            // Max Rounds Circuit Breaker
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(L10n.tr("轮次熔断上限", "Round Limit"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.86))
                    Spacer()
                    Text(L10n.tr("防 AI 无限乒乓互怼", "Prevents infinite loops"))
                        .font(.system(size: 10))
                        .foregroundStyle(Color.white.opacity(0.56))
                }
                HStack(spacing: 4) {
                    ForEach([1, 2, 3], id: \.self) { cap in
                        let selected = relay.config.maxRounds == cap
                        Button(action: {
                            withAnimation(IrisMotion.micro) {
                                relay.config.maxRounds = cap
                            }
                        }) {
                            Text(L10n.tr("\(cap) 轮", "\(cap) Round\(cap > 1 ? "s" : "")"))
                                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .primary : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.white.opacity(0.14) : Color.white.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.orange.opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
                                )
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.96))
                    }
                }
            }

            // Effort
            VStack(alignment: .leading, spacing: 5) {
                Text(L10n.tr("推理深度（Effort）", "Reasoning Effort"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.86))
                HStack(spacing: 4) {
                    ForEach(RelayEffort.allCases) { eff in
                        let selected = relay.config.effort == eff
                        Button(action: {
                            withAnimation(IrisMotion.micro) {
                                relay.config.effort = eff
                            }
                        }) {
                            Text(eff.displayName)
                                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .primary : .secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .background(
                                    selected ? Color.white.opacity(0.14) : Color.white.opacity(0.03),
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Color.accentColor.opacity(0.5) : Color.white.opacity(0.06), lineWidth: 1)
                                )
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.96))
                    }
                }
            }

            Divider().opacity(0.18)

            // Single-writer safety toggles
            Toggle(isOn: Binding(
                get: { relay.config.allowWrite },
                set: { next in
                    withAnimation(IrisMotion.disclosure) {
                        relay.config.allowWrite = next
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("允许目标 Agent 直接改代码", "Allow Target Agent Writes"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("关闭时强制只读沙盒（单写者安全，推荐）", "Read-only sandbox when off (recommended single-writer safety)"))
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if relay.config.allowWrite {
                Toggle(isOn: Binding(
                    get: { relay.config.useWorktree },
                    set: { relay.config.useWorktree = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.tr("写入时自动隔离到 Git Worktree", "Isolate Writes in Git Worktree"))
                            .font(.callout.weight(.medium))
                        Text(L10n.tr("避免与主工作区并发改文件冲突", "Prevents concurrent edits colliding with your working tree"))
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.white.opacity(0.66))
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .transition(IrisMotion.expandReveal)
            }
        }
        .padding(12)
        .clipped()
        .liquidGlassCard(cornerRadius: 15)
    }

    private var recentRelaysCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("最近流转记录", "Recent Relays"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !relay.recentRelays.isEmpty {
                    Text(L10n.tr("共 \(relay.recentRelays.count) 条", "\(relay.recentRelays.count) saved"))
                        .font(.system(size: 10))
                        .foregroundStyle(Color.white.opacity(0.56))
                }
            }

            if relay.recentRelays.isEmpty {
                Text(L10n.tr("暂无流转记录。在 Antigravity 中说「交给 Codex 审计一下」即可触发。", "No relays yet. Ask Antigravity to hand off a review to Codex."))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 6) {
                    ForEach(relay.recentRelays.prefix(5)) { item in
                        let vColor: Color = {
                            switch item.verdict {
                            case .approve: return Color(red: 0.16, green: 0.89, blue: 0.36)
                            case .changesRequested: return .orange
                            case .needsUserDecision: return .purple
                            case .blocked: return .red
                            case .unknown: return .secondary
                            }
                        }()

                        Button(action: {
                            relay.openReport(item)
                        }) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text("\(item.fromDisplayName) → \(item.toDisplayName)")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Color.white.opacity(0.92))
                                    Text("· \(item.mode.displayName) R\(item.round)/\(item.maxRounds)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.white.opacity(0.66))
                                    Spacer()
                                    Text(item.verdict.badgeText)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(vColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(vColor.opacity(0.16), in: Capsule())
                                }
                                if !item.summary.isEmpty {
                                    Text(item.summary)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.white.opacity(0.72))
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6.5)
                            .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func envStatusPill(title: String, ready: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(ready ? Color.green : Color.orange)
                .frame(width: 5.5, height: 5.5)
            Text("\(title): " + (ready ? L10n.tr("已就绪", "Ready") : L10n.tr("未安装", "Missing")))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.82))
        }
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(Color.white.opacity(0.055), in: Capsule())
    }
}
