import SwiftUI

// MARK: - 1. Appearance & Lighting ("灯光与外观")

struct AppearanceSettingsView: View {
    @ObservedObject var app: AppController
    @ObservedObject var driver: MagSafeDriver
    @ObservedObject var edgeIris: EdgeIrisOverlayController
    @ObservedObject var l10n: L10n = L10n.shared
    let onOpenPatternEditor: () -> Void
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference

        VStack(alignment: .leading, spacing: 10) {
            SubPageHeaderBar(
                title: L10n.tr("灯光与外观", "Lighting & Display"),
                onBack: onBack
            )

            VStack(alignment: .leading, spacing: 10) {
                magsafeCard
                screenGlowCard
                menuBarStyleCard
            }
        }
    }

    private var magsafeCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.tr("MagSafe 3 硬件与合盖策略", "MagSafe 3 Hardware & Clamshell"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(L10n.tr("合盖不休眠", "Prevent Clamshell Sleep"))
                            .font(.callout)
                        if !driver.onACPower && driver.preventClamshellSleep {
                            Text(L10n.tr("电池已暂停", "Paused on battery"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.15), in: Capsule())
                        }
                    }
                    Text(L10n.tr("仅接通电源且有活跃任务时生效，拔电即刻恢复休眠", "AC power + active tasks only; restores sleep on unplug"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                Spacer()
                Toggle("", isOn: $driver.preventClamshellSleep)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            Divider().opacity(0.18)

            Toggle(L10n.tr("仅合盖时接管 MagSafe 指示灯", "Control MagSafe LED Only When Lid Closed"), isOn: $driver.lidOnly)
                .font(.callout)
                .toggleStyle(.switch)
                .controlSize(.small)

            Divider().opacity(0.18)

            Button(action: onOpenPatternEditor) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(L10n.tr("自定义 MagSafe 闪烁灯语", "Custom MagSafe Blink Patterns"))
                            .font(.callout.weight(.medium))
                        Text(L10n.tr("5 种状态独立编排节拍并实时预警原生冲突", "Edit 5 state rhythms with native conflict warnings"))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.66))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle(pressScale: 0.985))
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private var screenGlowCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("屏幕四周柔光（适配刘海屏）", "4-Edge Soft Ambient Glow"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("纯高斯羽化柔光包裹四边与刘海，与 MagSafe 同频", "Pure feathered Gaussian aura hugging all 4 edges & notch"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { edgeIris.enabled },
                    set: { next in
                        withAnimation(IrisMotion.disclosure) {
                            edgeIris.enabled = next
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if edgeIris.enabled {
                VStack(alignment: .leading, spacing: 9) {
                    Divider().opacity(0.18)

                    HStack(spacing: 8) {
                        Text(L10n.tr("光效强度", "Intensity"))
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.76))

                        Slider(
                            value: $edgeIris.intensity,
                            in: EdgeIrisOverlayController.minIntensity...EdgeIrisOverlayController.maxIntensity,
                            step: 0.05
                        )
                        .controlSize(.mini)

                        Text("\(edgeIris.intensityPercent)%")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.76))
                            .contentTransition(.numericText())
                            .animation(.snappy(duration: 0.18, extraBounce: 0.0), value: edgeIris.intensityPercent)
                            .frame(width: 34, alignment: .trailing)

                        Button(action: {
                            edgeIris.triggerPreview(color: .green, duration: 3.4, dualColor: true)
                        }) {
                            Text(L10n.tr("试看", "Test"))
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                        }
                        .buttonStyle(TactileButtonStyle(pressScale: 0.94))
                        .liquidGlassPill(tint: .green)
                    }

                    Divider().opacity(0.18)

                    HStack {
                        Text(L10n.tr("显示范围", "Displays"))
                            .font(.callout)
                        Spacer()
                        HStack(spacing: 2) {
                            segmentedPill(
                                title: L10n.tr("全部屏幕", "All"),
                                selected: !edgeIris.primaryScreenOnly
                            ) {
                                withAnimation(IrisMotion.micro) { edgeIris.primaryScreenOnly = false }
                            }

                            segmentedPill(
                                title: L10n.tr("仅主屏", "Primary"),
                                selected: edgeIris.primaryScreenOnly
                            ) {
                                withAnimation(IrisMotion.micro) { edgeIris.primaryScreenOnly = true }
                            }
                        }
                        .padding(2)
                        .background(Color.white.opacity(0.05), in: Capsule())
                    }

                    Divider().opacity(0.18)

                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.tr("投屏 / 录屏自动隐身", "Hide in Screen Sharing & Recording"))
                                .font(.callout)
                            Text(L10n.tr("会议共享与录屏中完全不可见，仅自己肉眼可见", "Invisible to Zoom / Feishu / OBS, visible only to you"))
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.66))
                        }
                        Spacer()
                        Toggle("", isOn: $edgeIris.hideInScreenCapture)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }

                    Divider().opacity(0.18)

                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(L10n.tr("全屏应用时暂停柔光", "Pause in Full-Screen Apps"))
                                .font(.callout)
                            Text(L10n.tr("看全屏视频或演示 PPT 时自动避让", "Auto-hides during full-screen movies or presentations"))
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.66))
                        }
                        Spacer()
                        Toggle("", isOn: $edgeIris.pauseInFullScreen)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                }
                .transition(IrisMotion.expandReveal)
            }
        }
        .padding(12)
        .clipped()
        .liquidGlassCard(cornerRadius: 15)
    }

    private var menuBarStyleCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.tr("菜单栏显示样式", "Menu Bar Appearance"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 4) {
                ForEach(MenuBarStyle.allCases) { style in
                    let selected = app.menuBarStyle == style
                    Button(action: {
                        withAnimation(IrisMotion.micro) {
                            app.menuBarStyle = style
                        }
                    }) {
                        VStack(spacing: 2) {
                            Text(style.previewBadge)
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(selected ? .green : .secondary)
                            Text(style.title)
                                .font(.caption2.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(
                            selected ? Color.white.opacity(0.12) : Color.white.opacity(0.03),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(selected ? Color.green.opacity(0.40) : Color.white.opacity(0.06), lineWidth: 1)
                        )
                    }
                    .buttonStyle(TactileButtonStyle(pressScale: 0.96))
                }
            }

            Text(L10n.tr("空闲时始终保持极简光点，有活跃任务时才显示计数或计时。", "Always collapses to a minimal dot when idle; shows count or timer only while active."))
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.66))

            HStack(spacing: 5) {
                Image(systemName: "info.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(app.menuBarStyle == .dotAndTimer ? Color.orange.opacity(0.92) : Color.white.opacity(0.62))
                Text(L10n.tr("启用菜单计时器可能会导致占用增加", "Enabling the menu bar timer may increase CPU usage"))
                    .font(.system(size: 11))
                    .foregroundStyle(app.menuBarStyle == .dotAndTimer ? Color.orange.opacity(0.92) : Color.white.opacity(0.66))
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }
}

// MARK: - 2. Behavior, Shortcuts & System ("行为与联动")

struct BehaviorAndShortcutsView: View {
    @ObservedObject var app: AppController
    @ObservedObject var engine: AgentStateEngine
    @ObservedObject var driver: MagSafeDriver
    @ObservedObject var shortcuts: ShortcutsAndCLIController
    @ObservedObject var relay: AgentRelayController
    @ObservedObject var l10n: L10n = L10n.shared
    let onOpenRelay: () -> Void
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference

        VStack(alignment: .leading, spacing: 10) {
            SubPageHeaderBar(
                title: L10n.tr("行为与联动", "Behavior & System"),
                onBack: onBack
            )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    relayNavigationCard
                    thresholdCard
                    hotkeysCard
                    cliAndShortcutsCard
                    systemGeneralCard
                }
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 540)
            .mask(SoftScrollFadeMask(bottomFade: 14))
        }
    }

    private var relayNavigationCard: some View {
        Button(action: onOpenRelay) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.teal.opacity(0.18))
                        .frame(width: 30, height: 30)
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.teal)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(L10n.tr("跨 Agent 流转", "Cross-Agent Relay"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                        if let active = relay.activeRelay, active.phase == .running {
                            Text(L10n.tr("流转中", "Active"))
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.green.opacity(0.18), in: Capsule())
                        }
                    }
                    Text(
                        relay.config.enabled
                            ? L10n.tr(
                                "\(relay.config.defaultTarget.displayName) · \(relay.config.defaultMode.displayName) · \(relay.config.allowWrite ? "可写" : "只读") · \(relay.config.maxRounds) 轮上限",
                                "\(relay.config.defaultTarget.displayName) · \(relay.config.defaultMode.displayName) · \(relay.config.allowWrite ? "Write" : "Read-only") · Max \(relay.config.maxRounds)"
                            )
                            : L10n.tr("已关闭默认配置同步，点击查看设置", "Sync disabled — tap to configure")
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.50))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .liquidGlassCard(cornerRadius: 15)
        }
        .buttonStyle(TactileButtonStyle(pressScale: 0.985))
    }

    private var thresholdCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("疑似卡住判定阈值", "Stalled Detection Timeout"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("长推理模型或耗时编译可调大或关闭，避免误报", "Increase or disable for long reasoning models or builds"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                Spacer()
            }

            HStack(spacing: 4) {
                ForEach(AgentStateEngine.stallOptionsSeconds, id: \.self) { sec in
                    let selected = engine.stallAfterSeconds == sec
                    let label = sec == 0
                        ? L10n.tr("关闭", "Off")
                        : L10n.tr("\(sec / 60) 分钟", "\(sec / 60)m")
                    Button(action: {
                        withAnimation(IrisMotion.micro) {
                            engine.stallAfterSeconds = sec
                        }
                    }) {
                        Text(label)
                            .font(.caption2.weight(selected ? .semibold : .regular))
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
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private var hotkeysCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.tr("全局快捷键", "Global Hotkeys"))
                        .font(.callout.weight(.medium))
                    Text(L10n.tr("原生 Carbon 注册，无需授予辅助功能权限", "Native macOS hotkeys — no Accessibility permission needed"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { shortcuts.hotkeysEnabled },
                    set: { next in
                        withAnimation(IrisMotion.disclosure) {
                            shortcuts.hotkeysEnabled = next
                        }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if shortcuts.hotkeysEnabled {
                VStack(alignment: .leading, spacing: 8) {
                    Divider().opacity(0.18)
                    hotkeyRow(keys: "⌥⌘I", desc: L10n.tr("呼出 / 收起 AgentIris 面板", "Toggle AgentIris panel"))
                    hotkeyRow(keys: "⌥⌘R", desc: L10n.tr("一键清除状态并重置灯效", "Clear sessions & reset LED"))
                    hotkeyRow(keys: "⌥⌘S", desc: L10n.tr("快速暂挂 / 恢复提醒 30 分钟", "Toggle 30-min snooze"))
                }
                .transition(IrisMotion.expandReveal)
            }
        }
        .padding(12)
        .clipped()
        .liquidGlassCard(cornerRadius: 15)
    }

    private func hotkeyRow(keys: String, desc: String) -> some View {
        HStack {
            Text(desc)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(keys)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private var cliAndShortcutsCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(L10n.tr("命令行 CLI & 快捷指令", "CLI & Apple Shortcuts"))
                            .font(.callout.weight(.medium))
                        if shortcuts.cliInstalledPath != nil {
                            Text(L10n.tr("已安装", "Installed"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.green.opacity(0.15), in: Capsule())
                        }
                    }
                    Text(L10n.tr("支持包装任意脚本与 agentiris:// 自动化联动", "Wrap shell commands & trigger via agentiris:// URLs"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("agentiris run npm run build")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.teal)
                Text("agentiris://snooze?min=30  ·  agentiris://reset")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.76))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(Color.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            HStack(spacing: 8) {
                if shortcuts.cliInstalledPath == nil {
                    Button(action: {
                        let (_, msg) = shortcuts.installCliHelper()
                        app.showToast(msg)
                    }) {
                        Label(L10n.tr("一键安装 agentiris 命令", "Install agentiris CLI"), systemImage: "terminal")
                            .font(.caption2.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5.5)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassPill(tint: .accentColor)
                } else {
                    Button(action: {
                        let (_, msg) = shortcuts.uninstallCliHelper()
                        app.showToast(msg)
                    }) {
                        Label(L10n.tr("移除 CLI", "Remove CLI"), systemImage: "trash")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5.5)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassPill(tint: nil)
                }

                Button(action: {
                    shortcuts.copyShortcutURLSample()
                    app.showToast(L10n.tr("已复制 agentiris://snooze?min=30", "Copied agentiris://snooze?min=30"))
                }) {
                    Label(L10n.tr("复制快捷指令 URL", "Copy URL Scheme"), systemImage: "doc.on.doc")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                }
                .buttonStyle(.plain)
                .liquidGlassPill(tint: .teal)
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }

    private var systemGeneralCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(L10n.tr("系统常规与权限", "System & Permissions"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Toggle(L10n.tr("开机自启", "Launch at Login"), isOn: Binding(
                get: { app.autoStart },
                set: { app.setAutoStart($0) }
            ))
            .font(.callout)
            .toggleStyle(.switch)
            .controlSize(.small)

            Divider().opacity(0.18)

            HStack {
                Text(L10n.tr("界面语言", "Language"))
                    .font(.callout)
                Spacer()
                HStack(spacing: 2) {
                    ForEach(AppLanguage.allCases) { lang in
                        segmentedPill(title: lang.label, selected: l10n.preference == lang) {
                            withAnimation(IrisMotion.micro) {
                                l10n.preference = lang
                            }
                        }
                    }
                }
                .padding(2)
                .background(Color.white.opacity(0.05), in: Capsule())
            }

            Divider().opacity(0.18)

            HStack {
                Text(L10n.tr("MagSafe SMC 权限", "MagSafe SMC Permission"))
                    .font(.callout)
                Spacer()
                if driver.hasPrivilege {
                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.circle.fill")
                            Text(L10n.tr("已授权", "Authorized"))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)

                        Button(action: {
                            driver.removePrivilege { _, msg in
                                app.showToast(msg)
                            }
                        }) {
                            Text(L10n.tr("清除", "Revoke"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(Color.white.opacity(0.76))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                        }
                        .buttonStyle(.plain)
                        .liquidGlassPill(tint: nil)
                    }
                } else {
                    Button(action: {
                        driver.setupPrivilege { _, msg in
                            app.showToast(msg)
                        }
                    }) {
                        Text(L10n.tr("点击授权", "Authorize"))
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                    .liquidGlassPill(tint: .orange)
                }
            }
        }
        .padding(12)
        .liquidGlassCard(cornerRadius: 15)
    }
}

// MARK: - 3. Activity History & Today Stats ("任务历史与统计")

struct ActivityHistoryView: View {
    @ObservedObject var app: AppController
    @ObservedObject var history: ActivityHistoryStore
    @ObservedObject var l10n: L10n = L10n.shared
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference

        VStack(alignment: .leading, spacing: 10) {
            SubPageHeaderBar(
                title: L10n.tr("任务历史", "Activity History"),
                onBack: onBack
            ) {
                Button(action: {
                    withAnimation(IrisMotion.disclosure) {
                        history.clearAll()
                    }
                    app.showToast(L10n.tr("已清空任务历史", "History cleared"))
                }) {
                    Text(L10n.tr("清空", "Clear"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(history.entries.isEmpty ? .tertiary : .secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                }
                .buttonStyle(TactileButtonStyle(pressScale: 0.95))
                .liquidGlassPill(tint: nil)
                .disabled(history.entries.isEmpty)
            }

            todayStatsCard

            if history.entries.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title3)
                        .foregroundStyle(Color.white.opacity(0.66))
                    Text(L10n.tr("暂无历史记录", "No Runs Recorded Yet"))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.white.opacity(0.76))
                    Text(L10n.tr("每次 AI Agent 任务完成或异常时会自动记录耗时与项目，仅保存在本机。", "Completed or errored runs are logged locally with duration and project context."))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.white.opacity(0.66))
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .padding(.horizontal, 14)
                .liquidGlassCard(cornerRadius: 15)
            } else if history.entries.count <= 6 {
                VStack(spacing: 6) {
                    ForEach(history.entries) { item in
                        historyRow(item)
                    }
                }
            } else {
                // 7+ rows (>378pt) always fill the 340pt scroll frame completely with zero bottom blank space.
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 6) {
                        ForEach(history.entries) { item in
                            historyRow(item)
                        }
                    }
                    .padding(.bottom, 14)
                }
                .frame(height: 340, alignment: .top)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .mask(SoftScrollFadeMask(bottomFade: 20))
            }
        }
    }

    private var todayStatsCard: some View {
        HStack(spacing: 8) {
            statTile(
                title: L10n.tr("今日任务", "Runs Today"),
                value: "\(history.todayCount)",
                accent: .green
            )
            statTile(
                title: L10n.tr("今日耗时", "Active Time"),
                value: ActivityHistoryEntry.formatDuration(history.todayTotalSeconds),
                accent: .teal
            )
            statTile(
                title: L10n.tr("异常 / 卡住", "Errors"),
                value: "\(history.todayErrorCount)",
                accent: history.todayErrorCount > 0 ? .orange : .secondary
            )
        }
        .padding(10)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func statTile(title: String, value: String, accent: Color) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(accent)
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.24, extraBounce: 0.0), value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func historyRow(_ item: ActivityHistoryEntry) -> some View {
        let color: Color = (item.outcome == .error || item.outcome == .stalled)
            ? Color(red: 1.00, green: 0.42, blue: 0.28)
            : Color(red: 0.22, green: 0.84, blue: 0.76)

        return Button(action: {
            app.focusAgent(agentId: item.agent, project: item.project, preferRunning: true)
        }) {
            HStack(spacing: 9) {
                AgentBrandIconView(
                    agentId: item.agent,
                    isActive: false,
                    statusColor: color,
                    size: 26
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(AgentVisualCatalog.displayName(for: item.agent))
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                        if !item.project.isEmpty {
                            Text(item.project)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.76))
                                .lineLimit(1)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.07), in: Capsule())
                        }
                    }

                    HStack(spacing: 5) {
                        Circle()
                            .fill(color)
                            .frame(width: 5.5, height: 5.5)
                        Text(item.outcome.displayName)
                            .font(.system(size: 11))
                            .foregroundStyle(color)
                        Text("·")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.white.opacity(0.66))
                        Text(item.formattedDuration)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.76))
                    }
                }

                Spacer(minLength: 4)

                Text(item.formattedDateClock)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.66))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(pressScale: 0.985))
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        )
        .help(L10n.tr("点击切回对应 Agent 与项目窗口", "Click to jump back to this Agent & project"))
    }
}

// MARK: - Shared Helpers

private func segmentedPill(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Text(title)
            .font(.caption2.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                selected ? Color.white.opacity(0.15) : Color.clear,
                in: Capsule()
            )
    }
    .buttonStyle(TactileButtonStyle(pressScale: 0.95))
}
