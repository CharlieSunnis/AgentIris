import Combine
import SwiftUI

// MARK: - Live Pattern Editor Controller

/// Isolated high-frequency preview state so 350ms LED beats only redraw the tiny preview orb,
/// step highlight ring, and ambient backdrop without triggering full `PatternEditorView` re-layout
/// or repeated `store.conflicts(for:)` recomputation.
final class PatternEditorPreviewState: ObservableObject {
    @Published var activeStepIndex: Int?
    @Published var previewLedColor: MagSafeColor = .system
    @Published var previewLedOpacity: Double = 0.0
}

final class PatternEditorController: ObservableObject {
    let store: PatternStore
    private let driver: MagSafeDriver
    let previewState = PatternEditorPreviewState()

    @Published var selectedState: AgentLightState = .working {
        didSet {
            if isOpen {
                restartPreview()
            }
        }
    }
    @Published var hardwareTestEnabled: Bool = false

    var onToast: ((String) -> Void)?

    private var isOpen: Bool = false
    private var previewLoopGen: Int = 0
    private var previewTransitionGen: Int = 0
    private var isPreviewLit: Bool = false

    init(store: PatternStore = .shared, driver: MagSafeDriver) {
        self.store = store
        self.driver = driver
    }

    func open() {
        isOpen = true
        restartPreview()
    }

    func close() {
        isOpen = false
        previewLoopGen += 1
        previewTransitionGen += 1
        previewState.activeStepIndex = nil
        isPreviewLit = false
        previewState.previewLedOpacity = 0.0
        if hardwareTestEnabled {
            hardwareTestEnabled = false
            driver.setEditorHardwarePreview(nil)
        }
    }

    func toggleHardwareTest() {
        if hardwareTestEnabled {
            hardwareTestEnabled = false
            driver.setEditorHardwarePreview(nil)
            onToast?(L10n.tr("已停止真机试灯", "Hardware preview stopped"))
            return
        }

        guard driver.hasPrivilege else {
            onToast?(L10n.tr("请先完成系统权限授权后再真机试灯", "Authorize system permission before testing on MagSafe"))
            return
        }

        hardwareTestEnabled = true
        pushHardwarePreview()
        onToast?(L10n.tr("已开启 MagSafe 真机试灯", "Testing pattern on MagSafe LED"))
    }

    func setColor(_ color: MagSafeColor, at index: Int) {
        var list = store.steps(for: selectedState)
        guard list.indices.contains(index) else { return }
        list[index].color = color
        store.updateSteps(list, for: selectedState)
        restartPreview()
    }

    func adjustDuration(_ delta: Double, at index: Int) {
        var list = store.steps(for: selectedState)
        guard list.indices.contains(index) else { return }
        list[index].duration = LedPatternStep.clampDuration(list[index].duration + delta)
        store.updateSteps(list, for: selectedState)
        restartPreview()
    }

    func addStep() {
        var list = store.steps(for: selectedState)
        guard list.count < MagSafeOptics.maxStepsPerPattern else { return }
        let nextColor: MagSafeColor
        let nextDuration: Double
        if let last = list.last {
            if last.color == .off {
                nextColor = .green
                nextDuration = 0.45
            } else {
                nextColor = .off
                nextDuration = 0.40
            }
        } else {
            nextColor = .green
            nextDuration = 0.45
        }
        list.append(LedPatternStep(color: nextColor, duration: nextDuration))
        store.updateSteps(list, for: selectedState)
        restartPreview()
    }

    func removeStep(at index: Int) {
        var list = store.steps(for: selectedState)
        guard list.count > 1, list.indices.contains(index) else { return }
        list.remove(at: index)
        store.updateSteps(list, for: selectedState)
        restartPreview()
    }

    func applyPreset(_ preset: LedPatternPreset) {
        store.applyPreset(preset, to: selectedState)
        restartPreview()
    }

    func resetCurrentState() {
        store.resetState(selectedState)
        restartPreview()
        onToast?(L10n.tr("已恢复「\(selectedState.displayName)」默认灯效", "Reset '\(selectedState.displayName)' to default"))
    }

    private func pushHardwarePreview() {
        guard hardwareTestEnabled else { return }
        let tuples = store.steps(for: selectedState).map { ($0.color, $0.duration) }
        driver.setEditorHardwarePreview(tuples)
    }

    private func restartPreview() {
        previewLoopGen += 1
        let gen = previewLoopGen
        previewState.activeStepIndex = nil
        if hardwareTestEnabled {
            pushHardwarePreview()
        }
        guard isOpen else { return }
        runPreviewStep(index: 0, generation: gen)
    }

    private func runPreviewStep(index: Int, generation gen: Int) {
        guard isOpen, gen == previewLoopGen else { return }
        let steps = store.steps(for: selectedState)
        guard !steps.isEmpty else { return }

        let safeIndex = index % steps.count
        let step = steps[safeIndex]
        previewState.activeStepIndex = safeIndex
        transitionPreviewLed(to: step.color)

        DispatchQueue.main.asyncAfter(deadline: .now() + step.duration) { [weak self] in
            self?.runPreviewStep(index: (safeIndex + 1) % steps.count, generation: gen)
        }
    }

    /// Mirrors real Apple MagSafe 3 cable optical behavior using MagSafeOptics constants.
    private func transitionPreviewLed(to next: MagSafeColor) {
        previewTransitionGen += 1
        let gen = previewTransitionGen

        if next == .off {
            isPreviewLit = false
            withAnimation(.easeOut(duration: MagSafeOptics.fadeOutToDark)) {
                previewState.previewLedOpacity = 0.0
            }
            return
        }

        let targetOpacity = (next == .system) ? 0.38 : 1.0
        let needsTwoPhase = isPreviewLit && previewState.previewLedColor != next

        if needsTwoPhase {
            isPreviewLit = false
            withAnimation(.easeOut(duration: MagSafeOptics.twoPhaseFadeOut)) {
                previewState.previewLedOpacity = 0.0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + MagSafeOptics.twoPhaseSwitchDelay) { [weak self] in
                guard let self, gen == self.previewTransitionGen else { return }
                self.previewState.previewLedColor = next
                self.isPreviewLit = (next != .system)
                withAnimation(.easeIn(duration: MagSafeOptics.fadeInFromDark)) {
                    self.previewState.previewLedOpacity = targetOpacity
                }
            }
        } else {
            previewState.previewLedColor = next
            isPreviewLit = (next != .system)
            withAnimation(.easeIn(duration: MagSafeOptics.fadeInFromDark)) {
                previewState.previewLedOpacity = targetOpacity
            }
        }
    }
}

// MARK: - Custom Pattern Editor SwiftUI View

struct PatternEditorView: View {
    @ObservedObject var editor: PatternEditorController
    @ObservedObject var store: PatternStore
    @ObservedObject var driver: MagSafeDriver
    @ObservedObject var l10n: L10n = L10n.shared
    let onBack: () -> Void

    var body: some View {
        let _ = l10n.preference
        let steps = store.steps(for: editor.selectedState)
        let conflicts = store.conflicts(for: editor.selectedState)
        let totalCycle = steps.reduce(0.0) { $0 + $1.duration }

        VStack(alignment: .leading, spacing: 10) {
            headerBar
            stateSelectorBar
            previewCard(stepsCount: steps.count, totalCycle: totalCycle)

            if !conflicts.isEmpty {
                conflictWarningCard(conflicts)
                    .transition(IrisMotion.expandReveal)
            }

            sequenceEditorCard(steps: steps)
            nativeReferenceNote
        }
    }

    private var headerBar: some View {
        let customized = store.isCustomized(editor.selectedState)
        return SubPageHeaderBar(
            title: L10n.tr("自定义闪烁模式", "Custom Blink Patterns"),
            onBack: onBack
        ) {
            Button(action: {
                editor.resetCurrentState()
            }) {
                Text(L10n.tr("恢复默认", "Reset"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(customized ? .primary : .tertiary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
            }
            .buttonStyle(TactileButtonStyle(pressScale: 0.95))
            .liquidGlassPill(tint: nil)
            .disabled(!customized)
        }
    }

    private var stateSelectorBar: some View {
        HStack(spacing: 4) {
            ForEach(PatternStore.editableStates, id: \.self) { state in
                let selected = editor.selectedState == state
                let hasConflict = !store.conflicts(for: state).isEmpty
                let customized = store.isCustomized(state)

                Button(action: {
                    withAnimation(IrisMotion.micro) {
                        editor.selectedState = state
                    }
                }) {
                    HStack(spacing: 3) {
                        Text(shortStateName(state))
                            .font(.caption2.weight(selected ? .semibold : .medium))
                            .lineLimit(1)
                        if hasConflict {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 8))
                                .foregroundStyle(.orange)
                        } else if customized {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 4.5, height: 4.5)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5.5)
                    .background(
                        selected ? Color.white.opacity(0.15) : Color.white.opacity(0.03),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                selected ? Color.white.opacity(0.24) : Color.white.opacity(0.06),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func previewCard(stepsCount: Int, totalCycle: Double) -> some View {
        HStack(spacing: 12) {
            PatternPreviewOrbView(previewState: editor.previewState)

            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.tr("MagSafe 光学实时预览", "Live MagSafe Preview"))
                    .font(.caption.weight(.semibold))
                Text(L10n.tr(
                    "\(stepsCount) 拍 · 周期 \(String(format: "%.2f", totalCycle))s",
                    "\(stepsCount) steps · \(String(format: "%.2f", totalCycle))s cycle"
                ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            Button(action: {
                editor.toggleHardwareTest()
            }) {
                Label(
                    editor.hardwareTestEnabled
                        ? L10n.tr("试灯中", "Testing")
                        : L10n.tr("真机试灯", "Test LED"),
                    systemImage: editor.hardwareTestEnabled ? "bolt.fill" : "lightbulb.fill"
                )
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .liquidGlassPill(tint: editor.hardwareTestEnabled ? .green : nil)
        }
        .padding(11)
        .liquidGlassCard(cornerRadius: 14)
    }

    private func conflictWarningCard(_ conflicts: [PatternConflict]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(conflicts) { conflict in
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 1.5)
                    Text(conflict.message)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 1)
        )
    }

    private func sequenceEditorCard(steps: [LedPatternStep]) -> some View {
        let canAdd = steps.count < MagSafeOptics.maxStepsPerPattern
        let needsScroll = steps.count > 4

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L10n.tr(
                    "闪烁节拍（\(steps.count)/\(MagSafeOptics.maxStepsPerPattern)）",
                    "Blink Sequence (\(steps.count)/\(MagSafeOptics.maxStepsPerPattern))"
                ))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: {
                    withAnimation(IrisMotion.disclosure) {
                        editor.addStep()
                    }
                }) {
                    Label(L10n.tr("添加节拍", "Add Step"), systemImage: "plus")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                }
                .buttonStyle(.plain)
                .liquidGlassPill(tint: canAdd ? .accentColor : nil)
                .disabled(!canAdd)
                .opacity(canAdd ? 1.0 : 0.45)
            }

            // One-tap safe rhythm templates
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(PatternStore.presets) { preset in
                        Button(action: {
                            withAnimation(IrisMotion.disclosure) {
                                editor.applyPreset(preset)
                            }
                        }) {
                            Text(preset.name)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(Color.white.opacity(0.05), in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(Color.white.opacity(0.09), lineWidth: 0.8)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if needsScroll {
                ScrollView(.vertical, showsIndicators: true) {
                    stepRowsStack(steps)
                }
                .frame(height: 162)
            } else {
                stepRowsStack(steps)
            }
        }
        .padding(11)
        .liquidGlassCard(cornerRadius: 15)
    }

    private func stepRowsStack(_ steps: [LedPatternStep]) -> some View {
        VStack(spacing: 5) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                PatternStepRowView(
                    step: step,
                    index: idx,
                    total: steps.count,
                    previewState: editor.previewState,
                    editor: editor
                )
            }
        }
    }

    private var nativeReferenceNote: some View {
        HStack(alignment: .top, spacing: 5) {
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.72))
                .padding(.top, 1.5)
            Text(L10n.tr(
                "原生灯语提醒：常亮绿=已满电 · 常亮橙=充电中 · 纯橙闪=电源故障，建议避开；单拍 ≥0.35s 以贴合 MagSafe 渐入渐出。",
                "macOS native LEDs: solid green (charged), solid amber (charging), amber blink (power fault) — avoid mimicking these. Steps ≥0.35s match MagSafe fade optics."
            ))
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.72))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2)
    }

    private func shortStateName(_ state: AgentLightState) -> String {
        switch state {
        case .working: return L10n.tr("运行中", "Work")
        case .waiting: return L10n.tr("等待", "Input")
        case .done: return L10n.tr("完成", "Done")
        case .error: return L10n.tr("异常", "Error")
        case .stalled: return L10n.tr("卡住", "Stall")
        case .idle: return L10n.tr("空闲", "Idle")
        }
    }
}

private struct PatternPreviewOrbView: View {
    @ObservedObject var previewState: PatternEditorPreviewState

    var body: some View {
        let primary = previewState.previewLedColor.swiftUIColor
        let opacity = previewState.previewLedOpacity

        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.13), Color(white: 0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: 44, height: 44)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )

            Circle()
                .fill(Color(white: 0.13))
                .frame(width: 13, height: 13)

            Circle()
                .fill(primary)
                .frame(width: 28, height: 28)
                .blur(radius: 9)
                .opacity(0.62 * opacity)

            Circle()
                .fill(primary)
                .frame(width: 13, height: 13)
                .shadow(color: primary.opacity(0.85 * opacity), radius: 6)
                .opacity(opacity)
        }
    }
}

private struct PatternStepRowView: View {
    let step: LedPatternStep
    let index: Int
    let total: Int
    @ObservedObject var previewState: PatternEditorPreviewState
    let editor: PatternEditorController

    var body: some View {
        let isPlaying = previewState.activeStepIndex == index
        let accent = step.color.swiftUIColor

        HStack(spacing: 7) {
            Text("\(index + 1)")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(isPlaying ? .primary : .secondary)
                .frame(width: 16, height: 16)
                .background(
                    isPlaying ? accent.opacity(0.32) : Color.white.opacity(0.06),
                    in: Circle()
                )

            // Color 3-pill selector: Green / Amber / Off
            HStack(spacing: 2) {
                colorOptionButton(.green, selected: step.color == .green, label: L10n.tr("绿", "G")) {
                    editor.setColor(.green, at: index)
                }
                colorOptionButton(.orange, selected: step.color == .orange, label: L10n.tr("橙", "A")) {
                    editor.setColor(.orange, at: index)
                }
                colorOptionButton(.off, selected: step.color == .off, label: L10n.tr("灭", "Off")) {
                    editor.setColor(.off, at: index)
                }
            }
            .padding(2)
            .background(Color.white.opacity(0.05), in: Capsule())

            Spacer(minLength: 2)

            // Fine duration stepper (>= 0.35s hardware-safe floor)
            HStack(spacing: 4) {
                Button(action: {
                    editor.adjustDuration(-MagSafeOptics.durationIncrement, at: index)
                }) {
                    Image(systemName: "minus")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(step.duration <= MagSafeOptics.minStepDuration + 0.001)
                .opacity(step.duration <= MagSafeOptics.minStepDuration + 0.001 ? 0.35 : 1.0)

                Text(String(format: "%.2fs", step.duration))
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.18, extraBounce: 0.0), value: step.duration)
                    .frame(width: 40, alignment: .center)

                Button(action: {
                    editor.adjustDuration(MagSafeOptics.durationIncrement, at: index)
                }) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .bold))
                        .frame(width: 18, height: 18)
                        .background(Color.white.opacity(0.07), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(step.duration >= MagSafeOptics.maxStepDuration - 0.001)
                .opacity(step.duration >= MagSafeOptics.maxStepDuration - 0.001 ? 0.35 : 1.0)
            }

            Button(action: {
                withAnimation(IrisMotion.disclosure) {
                    editor.removeStep(at: index)
                }
            }) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(total > 1 ? .secondary : .quaternary)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .disabled(total <= 1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isPlaying ? accent.opacity(0.11) : Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isPlaying ? accent.opacity(0.36) : Color.white.opacity(0.06),
                    lineWidth: 1
                )
        )
    }

    private func colorOptionButton(
        _ color: MagSafeColor,
        selected: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        let dotColor: Color
        switch color {
        case .green: dotColor = Color(red: 0.16, green: 0.89, blue: 0.36)
        case .orange: dotColor = Color(red: 1.00, green: 0.54, blue: 0.04)
        case .off, .system: dotColor = Color(white: 0.36)
        }

        return Button(action: action) {
            HStack(spacing: 3) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.system(size: 10, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(
                selected ? Color.white.opacity(0.15) : Color.clear,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }
}
