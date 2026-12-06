import AppKit
import SwiftUI

// MARK: - Canonical Icon & Color Helpers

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

private func relayPhaseAccentColor(for snap: RelaySnapshot) -> Color {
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

private func relayPhaseBadgeText(for snap: RelaySnapshot) -> String {
    switch snap.phase {
    case .running: return L10n.tr("流转中", "Relaying")
    case .waiting: return L10n.tr("需你拍板", "Decision")
    case .error: return L10n.tr("执行异常", "Error")
    case .completed: return snap.verdict.badgeText
    }
}

private func findingSeverityColor(_ sev: String) -> Color {
    switch sev.uppercased() {
    case "P0": return .red
    case "P1": return .orange
    case "P2": return .cyan
    default: return Color.white.opacity(0.68)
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
            let accent = relayPhaseAccentColor(for: snap)

            VStack(alignment: .leading, spacing: 7) {
                // Row 1: From -> To route + live timer / verdict badge + settings / dismiss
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

                        Image(systemName: "arrow.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(accent)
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
                        Text(relayPhaseBadgeText(for: snap))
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

                // Row 2: Mode + Auto indicator + Round + Permission + Project metadata
                HStack(spacing: 5) {
                    metaChip(
                        snap.autoSelected
                            ? L10n.tr("自动·\(snap.mode.displayName)", "Auto·\(snap.mode.displayName)")
                            : snap.mode.displayName,
                        icon: snap.autoSelected ? "sparkles" : snap.mode.iconName,
                        color: accent
                    )
                    metaChip(
                        L10n.tr("第 \(snap.round)/\(snap.maxRounds) 轮", "R\(snap.round)/\(snap.maxRounds)"),
                        icon: nil,
                        color: Color.white.opacity(0.82)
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

                // Row 3: Findings counts + concise summary + native Timeline button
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
                            .foregroundStyle(Color.white.opacity(0.86))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack {
                        if snap.autoSelected && !snap.routingReason.isEmpty {
                            Text(snap.routingReason)
                                .font(.system(size: 10))
                                .foregroundStyle(Color.white.opacity(0.56))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button(action: {
                            app.openRelayTimeline(relayId: snap.relayId, returnTo: .main)
                        }) {
                            Label(L10n.tr("查看流转时间线", "View Timeline"), systemImage: "timeline.selection")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                        .buttonStyle(.plain)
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
        let sessions = relay.timelineSessionGroups()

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
                    recentRelaysCard(sessions: sessions)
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
                Text(L10n.tr("流转目标 CLI", "Target CLI Agent"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(L10n.tr("点击设为默认", "Tap to select"))
                    .font(.system(size: 10))
                    .foregroundStyle(Color.white.opacity(0.56))
            }

            VStack(spacing: 6) {
                // Featured Auto-Route option
                let autoSelected = relay.config.defaultTarget == .auto
                Button(action: {
                    withAnimation(IrisMotion.micro) {
                        relay.config.defaultTarget = .auto
                    }
                    app.showToast(L10n.tr("目标路由：智能自动选择最优 CLI", "Target routing: Auto"))
                }) {
                    HStack(spacing: 9) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.teal.opacity(0.20))
                                .frame(width: 26, height: 26)
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.teal)
                        }

                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(RelayTarget.auto.displayName)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.95))
                                if autoSelected {
                                    Text(L10n.tr("推荐", "Recommended"))
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.teal)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1.5)
                                        .background(Color.teal.opacity(0.20), in: Capsule())
                                }
                            }
                            Text(L10n.tr("由主 Agent 按任务强项自动从已就绪 CLI 中匹配", "Auto-pick the best ready CLI for each task"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color.white.opacity(0.70))
                        }

                        Spacer(minLength: 4)

                        Image(systemName: autoSelected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 16))
                            .foregroundStyle(autoSelected ? .teal : Color.white.opacity(0.35))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(
                        autoSelected ? Color.teal.opacity(0.11) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(autoSelected ? Color.teal.opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                ForEach(RelayTarget.concreteTargets) { target in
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
                                    Text(L10n.tr("固定", "Pinned"))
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
            Text(L10n.tr("流转模式与安全边界", "Relay Mode & Guardrails"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            // Featured Auto Mode Card + 4 Explicit Mode Pills
            VStack(alignment: .leading, spacing: 6) {
                let isAutoMode = relay.config.defaultMode == .auto
                Button(action: {
                    withAnimation(IrisMotion.micro) {
                        relay.config.defaultMode = .auto
                    }
                }) {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(isAutoMode ? .teal : Color.white.opacity(0.65))
                        VStack(alignment: .leading, spacing: 1.5) {
                            HStack(spacing: 5) {
                                Text(L10n.tr("智能自动模式（推荐）", "Auto Mode (Recommended)"))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Color.white.opacity(0.95))
                                if isAutoMode {
                                    Text(L10n.tr("已启用", "Active"))
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(.teal)
                                        .padding(.horizontal, 5.5)
                                        .padding(.vertical, 1)
                                        .background(Color.teal.opacity(0.20), in: Capsule())
                                }
                            }
                            Text(L10n.tr("由主 Agent 结合插件自主判定 4 种模式、范围与推理深度", "Agent decides mode, diff scope & reasoning effort automatically"))
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color.white.opacity(0.68))
                        }
                        Spacer(minLength: 4)
                        Image(systemName: isAutoMode ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 15))
                            .foregroundStyle(isAutoMode ? .teal : Color.white.opacity(0.32))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7.5)
                    .background(
                        isAutoMode ? Color.teal.opacity(0.11) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(isAutoMode ? Color.teal.opacity(0.45) : Color.white.opacity(0.06), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                // Manual pin row for the 4 concrete modes
                HStack(spacing: 4) {
                    ForEach(RelayMode.concreteModes) { mode in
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
                    Text(L10n.tr("自动模式同样受此硬约束", "Hard cap even in Auto mode"))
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
                    Text(L10n.tr("关闭时强制只读沙盒（即使自动模式也绝不越权修改）", "Read-only ceiling — even Auto mode cannot write when off"))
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

    private func recentRelaysCard(sessions: [RelaySessionGroup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr("最近流转时间线", "Recent Relay Timelines"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !sessions.isEmpty {
                    Button(action: {
                        app.openRelayTimeline(relayId: nil, returnTo: .relay)
                    }) {
                        Label(L10n.tr("全部时间线", "All Timelines"), systemImage: "timeline.selection")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.teal)
                    }
                    .buttonStyle(.plain)
                }
            }

            if sessions.isEmpty {
                Text(L10n.tr("暂无流转记录。在 Antigravity 中说「交给 Codex 审计一下」即可触发。", "No relays yet. Ask Antigravity to hand off a task to Codex."))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .padding(.vertical, 4)
            } else {
                VStack(spacing: 6) {
                    ForEach(sessions.prefix(5)) { group in
                        let latest = group.latest
                        let vColor = relayPhaseAccentColor(for: latest)

                        Button(action: {
                            app.openRelayTimeline(relayId: group.relayId, returnTo: .relay)
                        }) {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 5) {
                                    Text("\(latest.fromDisplayName) → \(latest.toDisplayName)")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Color.white.opacity(0.94))
                                    Text("· \(latest.mode.displayName)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.white.opacity(0.68))
                                    if group.rounds.count > 1 {
                                        Text(L10n.tr("共 \(group.rounds.count) 轮", "\(group.rounds.count) rounds"))
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(Color.white.opacity(0.62))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.white.opacity(0.08), in: Capsule())
                                    }
                                    Spacer()
                                    Text(relayPhaseBadgeText(for: latest))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(vColor)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1.5)
                                        .background(vColor.opacity(0.16), in: Capsule())
                                }
                                if !latest.summary.isEmpty {
                                    Text(latest.summary)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color.white.opacity(0.74))
                                        .lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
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

// MARK: - Native Liquid Glass Relay Timeline Report Page

struct RelayTimelineView: View {
    let app: AppController
    @ObservedObject var relay: AgentRelayController
    @ObservedObject var l10n: L10n = L10n.shared
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference
        let groups = relay.timelineSessionGroups()

        VStack(alignment: .leading, spacing: 10) {
            SubPageHeaderBar(
                title: L10n.tr("流转报告时间线", "Relay Timeline"),
                onBack: onBack,
                trailing: {
                    if relay.timelineFilterRelayId != nil {
                        Button(action: {
                            withAnimation(IrisMotion.micro) {
                                relay.timelineFilterRelayId = nil
                            }
                        }) {
                            Text(L10n.tr("全部", "All"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.94))
                        .liquidGlassPill(tint: .teal)
                    } else {
                        Button(action: {
                            relay.reloadRecentHistory()
                            app.showToast(L10n.tr("已刷新时间线", "Timeline refreshed"))
                        }) {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.92))
                        .liquidGlassPill(tint: nil)
                    }
                }
            )

            if groups.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "timeline.selection")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.white.opacity(0.45))
                    Text(L10n.tr("暂无跨 Agent 流转记录", "No cross-agent relay history yet"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.75))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 36)
                .liquidGlassCard(cornerRadius: 15)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 11) {
                        ForEach(groups) { group in
                            sessionTimelineCard(group)
                        }
                    }
                    .padding(.bottom, 12)
                }
                .frame(maxHeight: 540)
                .mask(SoftScrollFadeMask(bottomFade: 14))
            }
        }
    }

    private func sessionTimelineCard(_ group: RelaySessionGroup) -> some View {
        let finalVerdictColor = relayPhaseAccentColor(for: group.latest)
        return VStack(alignment: .leading, spacing: 10) {
            // Session group header
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 5) {
                        Text(group.project.isEmpty ? group.relayId : group.project)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.96))
                            .lineLimit(1)
                        Text(L10n.tr("共 \(group.rounds.count) 轮", "\(group.rounds.count) round\(group.rounds.count > 1 ? "s" : "")"))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.68))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                    Text(group.relayId)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.46))
                }

                Spacer(minLength: 4)

                Button(action: {
                    relay.copyMarkdownSummary(for: group)
                    app.showToast(L10n.tr("已复制时间线 Markdown 摘要", "Copied timeline Markdown"))
                }) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.70))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.tr("复制 Markdown 摘要", "Copy Markdown Summary"))

                Text(relayPhaseBadgeText(for: group.latest))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(finalVerdictColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(finalVerdictColor.opacity(0.18), in: Capsule())
            }

            Divider().opacity(0.16)

            // Vertical chronological timeline of rounds
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(group.rounds.enumerated()), id: \.element.id) { idx, roundSnap in
                    timelineRoundRow(
                        snap: roundSnap,
                        isLast: idx == group.rounds.count - 1
                    )
                }
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func timelineRoundRow(snap: RelaySnapshot, isLast: Bool) -> some View {
        let accent = relayPhaseAccentColor(for: snap)

        return HStack(alignment: .top, spacing: 10) {
            // Left vertical timeline rail
            VStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.24))
                        .frame(width: 16, height: 16)
                    Circle()
                        .fill(accent)
                        .frame(width: 8, height: 8)
                }
                .padding(.top, 2)

                if !isLast {
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(0.55), Color.white.opacity(0.14)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(width: 1.5)
                        .frame(maxHeight: .infinity)
                        .padding(.vertical, 3)
                }
            }
            .frame(width: 16)

            // Right round detail column
            VStack(alignment: .leading, spacing: 6) {
                // Header: Timestamp + Route + Round + Elapsed
                HStack(spacing: 5) {
                    Text(snap.formattedTimestamp)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.56))
                    Text("\(snap.fromDisplayName) → \(snap.toDisplayName)")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(0.95))
                    Spacer(minLength: 2)
                    Text(snap.formattedElapsed(now: snap.updatedAt))
                        .font(.system(size: 10, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(Color.white.opacity(0.58))
                }

                // Meta tags row
                HStack(spacing: 4) {
                    timelineChip(
                        L10n.tr("第 \(snap.round)/\(snap.maxRounds) 轮", "R\(snap.round)/\(snap.maxRounds)"),
                        color: Color.white.opacity(0.84)
                    )
                    timelineChip(
                        snap.autoSelected
                            ? L10n.tr("✦ 自动·\(snap.mode.displayName)", "✦ Auto·\(snap.mode.displayName)")
                            : snap.mode.displayName,
                        color: accent
                    )
                    timelineChip(
                        snap.permissionLabel,
                        color: snap.allowWrite ? .orange : .teal
                    )
                    if !snap.effortUsed.isEmpty {
                        timelineChip(snap.effortUsed.capitalized, color: Color.white.opacity(0.68))
                    }
                    Spacer(minLength: 0)
                    Text(relayPhaseBadgeText(for: snap))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(accent)
                }

                // Auto-routing explanation strip
                if snap.autoSelected && !snap.routingReason.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.teal)
                        Text(snap.routingReason)
                            .font(.system(size: 10))
                            .foregroundStyle(Color.white.opacity(0.74))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(Color.teal.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }

                // Full human-readable summary
                if !snap.summary.isEmpty {
                    Text(snap.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .fixedSize(horizontal: false, vertical: true)
                }

                // Structured Findings Cards
                if !snap.findings.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snap.findings) { finding in
                            findingCard(finding)
                        }
                    }
                    .padding(.top, 2)
                }

                // Structured User Decision Cards
                if !snap.decisions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(snap.decisions) { dec in
                            decisionCard(dec)
                        }
                    }
                    .padding(.top, 2)
                }

                // Footer action: open raw JSON escape hatch
                if !snap.reportPath.isEmpty {
                    HStack {
                        Spacer()
                        Button(action: {
                            relay.openRawReport(snap)
                        }) {
                            Label(L10n.tr("打开原始 JSON", "Raw JSON"), systemImage: "curlybraces")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.54))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.bottom, isLast ? 2 : 12)
        }
    }

    private func findingCard(_ finding: RelayFinding) -> some View {
        let sevColor = findingSeverityColor(finding.severity)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(finding.severity)
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(sevColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 1.5)
                    .background(sevColor.opacity(0.18), in: Capsule())

                Text(finding.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !finding.shortLocation.isEmpty {
                Button(action: {
                    let full = finding.line > 0 ? "\(finding.file):\(finding.line)" : finding.file
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(full, forType: .string)
                    app.showToast(L10n.tr("已复制 \(finding.shortLocation)", "Copied \(finding.shortLocation)"))
                }) {
                    Text(finding.shortLocation)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.teal)
                }
                .buttonStyle(.plain)
            }

            if !finding.detail.isEmpty {
                Text(finding.detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !finding.suggestedFix.isEmpty {
                Text(L10n.tr("建议：\(finding.suggestedFix)", "Fix: \(finding.suggestedFix)"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color(red: 0.45, green: 0.90, blue: 0.72).opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(sevColor.opacity(0.24), lineWidth: 0.8)
        )
    }

    private func decisionCard(_ dec: RelayDecision) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.purple)
                Text(dec.topic)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.94))
            }
            ForEach(dec.options, id: \.self) { opt in
                Text("• \(opt)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.white.opacity(0.78))
            }
            if !dec.recommendation.isEmpty {
                Text(L10n.tr("推荐：\(dec.recommendation)", "Recommended: \(dec.recommendation)"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.purple.opacity(0.95))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.purple.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.purple.opacity(0.32), lineWidth: 0.8)
        )
    }

    private func timelineChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }
}
