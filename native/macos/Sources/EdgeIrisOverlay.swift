import AppKit
import Foundation
import QuartzCore

/// Slim, pure-GPU soft atmospheric ambient glow wrapping all four screen edges
/// (and seamlessly hugging the physical MacBook notch contour on notched Air/Pro models).
///
/// Visual design (pure soft atmospheric glow wrapping all 4 edges + MacBook notch):
/// - Hidden outward bezel emitters cast a pure Gaussian light wash inward with zero hard edge or rim line.
/// - Strictly mirrors the exact calibrated MagSafe 3 emerald/amber color and 60fps two-phase
///   optical fade (`fade-out → switch → fade-in`) without orbiting or obstructing desktop content.
/// - Zero background timer when live-driven (0.0% CPU at steady state & idle).
final class EdgeIrisOverlayController: ObservableObject {
    static let minIntensity: Double = 0.30
    static let maxIntensity: Double = 1.50
    static let defaultIntensity: Double = 1.00

    @Published var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "agentiris.edgeIris.enabled")
            if enabled {
                rebuildWindows()
                triggerPreview(color: .green, duration: 2.6, dualColor: false)
            } else {
                stopPreview()
                teardownWindows()
            }
        }
    }

    @Published var intensity: Double {
        didSet {
            let clamped = max(Self.minIntensity, min(Self.maxIntensity, intensity))
            if abs(clamped - intensity) > 0.001 {
                intensity = clamped
                return
            }
            if enabled && isLiveLit {
                applyDisplay()
            }
            intensityDebounceWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(self.intensity, forKey: "agentiris.edgeIris.intensity")
                if self.enabled && !self.isLiveLit {
                    self.triggerPreview(color: .green, duration: 2.2, dualColor: false)
                }
            }
            intensityDebounceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
        }
    }

    /// Keeps overlay windows invisible in screen sharing (Zoom/Feishu/Tencent Meeting) & recordings via `sharingType = .none`.
    @Published var hideInScreenCapture: Bool {
        didSet {
            UserDefaults.standard.set(hideInScreenCapture, forKey: "agentiris.edgeIris.hideInScreenCapture")
            for w in windows {
                w.sharingType = hideInScreenCapture ? .none : .readOnly
            }
        }
    }

    /// Limits the screen glow to the primary built-in display instead of all external monitors.
    @Published var primaryScreenOnly: Bool {
        didSet {
            UserDefaults.standard.set(primaryScreenOnly, forKey: "agentiris.edgeIris.primaryScreenOnly")
            if enabled {
                rebuildWindows()
                applyDisplay()
            }
        }
    }

    /// Automatically pauses live edge glow while viewing full-screen apps (videos, Keynote, games).
    @Published var pauseInFullScreen: Bool {
        didSet {
            UserDefaults.standard.set(pauseInFullScreen, forKey: "agentiris.edgeIris.pauseInFullScreen")
            refreshFullScreenState()
            applyDisplay()
        }
    }

    var intensityPercent: Int {
        Int(round(intensity * 100.0))
    }

    private var windows: [NSWindow] = []
    private var glowViews: [FourEdgeAmbientView] = []
    private var screenObserver: NSObjectProtocol?
    private var spaceObserver: NSObjectProtocol?
    private var appActivateObserver: NSObjectProtocol?

    private var currentColor: MagSafeColor = .system
    private var currentPulseOpacity: CGFloat = 0.0
    private var isSuppressed: Bool = false
    private var isFrontmostFullScreen: Bool = false
    private var transitionGen: Int = 0
    private var liveIsLit: Bool = false

    // Pure-GPU preview state (zero 60fps CPU timers)
    private var previewActive: Bool = false
    private var previewGen: Int = 0
    private var previewColor: MagSafeColor = .green
    private var intensityDebounceWork: DispatchWorkItem?

    private var isLiveLit: Bool {
        !isSuppressed
            && !(pauseInFullScreen && isFrontmostFullScreen)
            && (currentColor == .green || currentColor == .orange)
            && currentPulseOpacity > 0.008
    }

    init() {
        let d = UserDefaults.standard
        let storedEnabled = d.bool(forKey: "agentiris.edgeIris.enabled")
        let storedIntensity = d.object(forKey: "agentiris.edgeIris.intensity") as? Double ?? Self.defaultIntensity
        self.enabled = storedEnabled
        self.intensity = max(Self.minIntensity, min(Self.maxIntensity, storedIntensity))
        self.hideInScreenCapture = d.object(forKey: "agentiris.edgeIris.hideInScreenCapture") as? Bool ?? true
        self.primaryScreenOnly = d.bool(forKey: "agentiris.edgeIris.primaryScreenOnly")
        self.pauseInFullScreen = d.bool(forKey: "agentiris.edgeIris.pauseInFullScreen")

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.enabled else { return }
            self.rebuildWindows()
            self.refreshFullScreenState()
            self.applyDisplay()
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        spaceObserver = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.enabled, self.pauseInFullScreen else { return }
            self.refreshFullScreenState()
            self.applyDisplay()
        }

        appActivateObserver = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.enabled, self.pauseInFullScreen else { return }
            self.refreshFullScreenState()
            self.applyDisplay()
        }

        if storedEnabled {
            DispatchQueue.main.async { [weak self] in
                self?.rebuildWindows()
                self?.refreshFullScreenState()
                self?.applyDisplay()
            }
        }
    }

    deinit {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let obs = spaceObserver { wsCenter.removeObserver(obs) }
        if let obs = appActivateObserver { wsCenter.removeObserver(obs) }
        stop()
    }

    func setSuppressed(_ suppressed: Bool) {
        guard isSuppressed != suppressed else { return }
        isSuppressed = suppressed
        if suppressed {
            stopPreview()
        }
        applyDisplay()
    }

    /// Pure-GPU two-phase MagSafe optical fade (zero 30/60fps CPU timer).
    /// Animates `containerLayer.opacity` directly on Core Animation render server.
    func transition(to next: MagSafeColor) {
        if next == .system && currentColor == .system && !liveIsLit {
            return
        }
        transitionGen += 1
        let gen = transitionGen

        if next == .off || next == .system {
            liveIsLit = false
            currentPulseOpacity = 0.0
            if next == .system { currentColor = .system }
            guard enabled, !previewActive else { return }
            animateLiveViews(color: currentColor, targetOpacity: 0.0, duration: MagSafeOptics.fadeOutToDark, easeIn: false, hideOnZero: true, gen: gen)
            return
        }

        let needsTwoPhase = liveIsLit && currentColor != next
        if needsTwoPhase {
            liveIsLit = false
            currentPulseOpacity = 0.0
            if enabled {
                if previewActive { stopPreview() }
                animateLiveViews(color: currentColor, targetOpacity: 0.0, duration: MagSafeOptics.twoPhaseFadeOut, easeIn: false, hideOnZero: false, gen: gen)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + MagSafeOptics.twoPhaseSwitchDelay) { [weak self] in
                guard let self, gen == self.transitionGen else { return }
                self.currentColor = next
                self.liveIsLit = true
                self.currentPulseOpacity = 1.0
                guard self.enabled, !self.isSuppressed, !(self.pauseInFullScreen && self.isFrontmostFullScreen) else { return }
                if self.windows.isEmpty { self.rebuildWindows() }
                self.animateLiveViews(color: next, targetOpacity: 1.0, duration: MagSafeOptics.fadeInFromDark, easeIn: true, hideOnZero: false, gen: gen)
            }
        } else {
            currentColor = next
            liveIsLit = true
            currentPulseOpacity = 1.0
            guard enabled else { return }
            if previewActive { stopPreview() }
            guard !isSuppressed, !(pauseInFullScreen && isFrontmostFullScreen) else {
                applyDisplay()
                return
            }
            if windows.isEmpty { rebuildWindows() }
            animateLiveViews(color: next, targetOpacity: 1.0, duration: MagSafeOptics.fadeInFromDark, easeIn: true, hideOnZero: false, gen: gen)
        }
    }

    private func showWindowsIfNeeded() {
        for w in windows {
            if !w.isVisible {
                w.orderFrontRegardless()
            }
            if w.alphaValue < 0.99 {
                w.alphaValue = 1.0
            }
        }
    }

    /// Orders overlay windows out when fully dark so WindowServer can release
    /// full-screen Retina backing stores (~90 MiB/display) while idle.
    private func hideWindowsOut() {
        for w in windows {
            if w.alphaValue > 0.01 {
                w.alphaValue = 0.0
            }
            if w.isVisible {
                w.orderOut(nil)
            }
        }
    }

    private func animateLiveViews(
        color: MagSafeColor,
        targetOpacity: CGFloat,
        duration: TimeInterval,
        easeIn: Bool,
        hideOnZero: Bool,
        gen: Int
    ) {
        let gain = CGFloat(intensity)
        let show = targetOpacity > 0.008 && (color == .green || color == .orange)
        if show {
            showWindowsIfNeeded()
        }
        for view in glowViews {
            view.animateGlow(color: color, targetOpacity: targetOpacity, userGain: gain, duration: duration, easeIn: easeIn)
        }
        if hideOnZero && targetOpacity <= 0.008 {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.04) { [weak self] in
                guard let self, gen == self.transitionGen, !self.isLiveLit, !self.previewActive else { return }
                self.hideWindowsOut()
            }
        }
    }

    /// Plays a pure-GPU Core Animation preview around all 4 edges + notch (zero 60fps CPU timer).
    func triggerPreview(color: MagSafeColor = .green, duration: TimeInterval = 2.6, dualColor: Bool = false) {
        guard enabled else { return }
        if windows.isEmpty {
            rebuildWindows()
        }
        let firstColor: MagSafeColor = (color == .orange) ? .orange : .green
        let secondColor: MagSafeColor = (firstColor == .green) ? .orange : .green
        let totalDur = dualColor ? max(3.4, duration) : max(1.2, duration)

        previewGen += 1
        let gen = previewGen
        previewActive = true
        previewColor = firstColor

        if dualColor {
            let half = totalDur * 0.5
            runPreviewPulse(color: firstColor, span: half, fadeOut: 0.34, gen: gen) { [weak self] in
                guard let self, self.enabled, gen == self.previewGen else { return }
                self.previewColor = secondColor
                self.runPreviewPulse(color: secondColor, span: half, fadeOut: 0.38, gen: gen) { [weak self] in
                    guard let self, gen == self.previewGen else { return }
                    self.previewActive = false
                    if !self.isLiveLit {
                        self.applyDisplay()
                    }
                }
            }
        } else {
            runPreviewPulse(color: firstColor, span: totalDur, fadeOut: 0.45, gen: gen) { [weak self] in
                guard let self, gen == self.previewGen else { return }
                self.previewActive = false
                if !self.isLiveLit {
                    self.applyDisplay()
                }
            }
        }
    }

    private func runPreviewPulse(
        color: MagSafeColor,
        span: TimeInterval,
        fadeOut: TimeInterval,
        gen: Int,
        completion: @escaping () -> Void
    ) {
        let fadeIn: TimeInterval = 0.28
        let hold = max(0.20, span - fadeIn - fadeOut)
        let gain = CGFloat(intensity)

        showWindowsIfNeeded()
        for view in glowViews {
            view.animateGlow(color: color, targetOpacity: 1.0, userGain: gain, duration: fadeIn, easeIn: true)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + fadeIn + hold) { [weak self] in
            guard let self, self.enabled, gen == self.previewGen else { return }
            let curGain = CGFloat(self.intensity)
            for view in self.glowViews {
                view.animateGlow(color: color, targetOpacity: 0.0, userGain: curGain, duration: fadeOut, easeIn: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + fadeOut + 0.04) { [weak self] in
                guard let self, gen == self.previewGen else { return }
                completion()
            }
        }
    }

    func stopPreview() {
        previewGen += 1
        previewActive = false
    }

    func stop() {
        if let pending = intensityDebounceWork {
            pending.cancel()
            intensityDebounceWork = nil
            UserDefaults.standard.set(intensity, forKey: "agentiris.edgeIris.intensity")
        }
        stopPreview()
        teardownWindows()
    }

    private func applyDisplay() {
        guard enabled else { return }
        let drawColor: MagSafeColor
        let drawOpacity: CGFloat
        if isLiveLit {
            drawColor = currentColor
            drawOpacity = currentPulseOpacity
        } else if previewActive {
            drawColor = previewColor
            drawOpacity = 1.0
        } else {
            drawColor = .system
            drawOpacity = 0.0
        }

        let active = (drawColor == .green || drawColor == .orange) && drawOpacity > 0.008
        let gain = CGFloat(intensity)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if active {
            showWindowsIfNeeded()
            for view in glowViews {
                view.applyGlow(color: drawColor, pulseOpacity: drawOpacity, userGain: gain)
            }
        } else {
            for view in glowViews {
                view.clearGlow()
            }
            hideWindowsOut()
        }
        CATransaction.commit()
    }

    // MARK: - Per-Display Full-Screen Click-Through Windows

    private func rebuildWindows() {
        teardownWindows()
        guard enabled else { return }

        let targetScreens: [NSScreen]
        if primaryScreenOnly, let primary = NSScreen.screens.first {
            targetScreens = [primary]
        } else {
            targetScreens = NSScreen.screens
        }

        for screen in targetScreens {
            let frame = screen.frame
            let notch = Self.computeLocalNotchRect(for: screen)

            let win = NSWindow(
                contentRect: frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: true
            )
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.ignoresMouseEvents = true
            win.sharingType = hideInScreenCapture ? .none : .readOnly
            win.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            win.isReleasedWhenClosed = false

            let view = FourEdgeAmbientView(
                frame: NSRect(origin: .zero, size: frame.size),
                notchRect: notch,
                scale: screen.backingScaleFactor
            )
            win.contentView = view
            win.alphaValue = 0.0

            windows.append(win)
            glowViews.append(view)
        }
    }

    private func refreshFullScreenState() {
        guard pauseInFullScreen else {
            isFrontmostFullScreen = false
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.bundleIdentifier != "com.apple.finder",
              front.bundleIdentifier != Bundle.main.bundleIdentifier else {
            isFrontmostFullScreen = false
            return
        }
        let pid = front.processIdentifier
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            isFrontmostFullScreen = false
            return
        }
        let screens = NSScreen.screens
        var foundFullScreen = false
        for info in list {
            guard let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t, ownerPid == pid,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let w = boundsDict["Width"] as? CGFloat,
                  let h = boundsDict["Height"] as? CGFloat else {
                continue
            }
            for s in screens {
                if w >= s.frame.width * 0.98 && h >= s.frame.height * 0.98 {
                    foundFullScreen = true
                    break
                }
            }
            if foundFullScreen { break }
        }
        isFrontmostFullScreen = foundFullScreen
    }

    private func teardownWindows() {
        for w in windows {
            w.orderOut(nil)
            w.close()
        }
        windows.removeAll()
        glowViews.removeAll()
    }

    private static func computeLocalNotchRect(for screen: NSScreen) -> CGRect? {
        let safeTop = screen.safeAreaInsets.top
        guard safeTop > 4.0 else { return nil }
        let f = screen.frame
        if let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea {
            let notchLeft = left.maxX - f.minX
            let notchRight = right.minX - f.minX
            let notchW = notchRight - notchLeft
            if notchW > 60.0 && notchW < f.width * 0.5 {
                return CGRect(x: notchLeft, y: 0, width: notchW, height: safeTop)
            }
        }
        let fallbackW: CGFloat = min(210.0, f.width * 0.14)
        return CGRect(x: (f.width - fallbackW) / 2.0, y: 0, width: fallbackW, height: safeTop)
    }
}

// MARK: - Soft Four-Edge + Notch-Contour Atmospheric Glow (Pure GPU Hidden-Bezel Gaussian Emitters)

private final class FourEdgeAmbientView: NSView {
    private let emitterPad: CGFloat = 36.0
    private let containerLayer = CALayer()
    private let maskLayer = CAShapeLayer()
    private let wideAura = CAShapeLayer()
    private let midHalo = CAShapeLayer()

    private var cachedColor: MagSafeColor = .system
    private var cachedGain: CGFloat = -1.0

    init(frame: NSRect, notchRect: CGRect?, scale: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = CGColor.clear
        layer?.masksToBounds = true
        setupLayers(size: frame.size, notch: notchRect, scale: scale)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    private func setupLayers(size: CGSize, notch: CGRect?, scale: CGFloat) {
        guard let root = layer else { return }

        containerLayer.frame = CGRect(origin: .zero, size: size)
        containerLayer.opacity = 0.0
        // Cache the static Gaussian bezel blur into a native-DPI GPU texture so 60fps
        // opacity breathing fades composite as a single quad with zero blur rebuilds.
        containerLayer.shouldRasterize = true
        containerLayer.rasterizationScale = max(1.0, scale)
        root.addSublayer(containerLayer)

        // Exact visible-screen mask (excludes the physical notch cutout so hidden bezel emitters
        // cast pure smooth Gaussian soft light inward with zero hard edge or hairline visible anywhere).
        maskLayer.frame = CGRect(origin: .zero, size: size)
        maskLayer.path = Self.buildPerimeterPath(size: size, notch: notch, inset: 0.0, offset: .zero)
        maskLayer.fillColor = CGColor(gray: 1.0, alpha: 1.0)
        containerLayer.mask = maskLayer

        let expandedFrame = CGRect(
            x: -emitterPad,
            y: -emitterPad,
            width: size.width + emitterPad * 2.0,
            height: size.height + emitterPad * 2.0
        )
        let padOffset = CGPoint(x: emitterPad, y: emitterPad)

        // 1. Wide atmospheric inward soft wash (emitter tucked 8pt outside bezel / inside physical notch)
        wideAura.frame = expandedFrame
        wideAura.path = Self.buildPerimeterPath(size: size, notch: notch, inset: -8.0, offset: padOffset)
        wideAura.fillColor = nil
        wideAura.lineWidth = 16.0
        wideAura.lineJoin = .round
        wideAura.lineCap = .round
        wideAura.shadowOffset = .zero
        wideAura.shadowOpacity = 1.0
        containerLayer.addSublayer(wideAura)

        // 2. Near-bezel rich soft bloom (emitter tucked 4.5pt outside bezel / inside physical notch)
        midHalo.frame = expandedFrame
        midHalo.path = Self.buildPerimeterPath(size: size, notch: notch, inset: -4.5, offset: padOffset)
        midHalo.fillColor = nil
        midHalo.lineWidth = 9.0
        midHalo.lineJoin = .round
        midHalo.lineCap = .round
        midHalo.shadowOffset = .zero
        midHalo.shadowOpacity = 1.0
        containerLayer.addSublayer(midHalo)
    }

    func applyGlow(color: MagSafeColor, pulseOpacity p: CGFloat, userGain: CGFloat) {
        let g = max(0.30, min(1.50, userGain))

        // Only update geometry/shadow parameters when color or intensity slider actually changes;
        // during 60fps MagSafe optical fades we only modulate containerLayer.opacity (0 shadow rebuilds!).
        if color != cachedColor || abs(g - cachedGain) > 0.005 {
            cachedColor = color
            cachedGain = g

            let spreadScale = 0.76 + 0.24 * g       // ~0.83 at 30%, 1.00 at 100%, 1.12 at 150%
            let alphaScale = min(1.36, 0.56 + 0.44 * g)

            let baseColor: CGColor = (color == .green)
                ? CGColor(red: 0.16, green: 0.89, blue: 0.36, alpha: 1.0)
                : CGColor(red: 1.00, green: 0.54, blue: 0.04, alpha: 1.0)

            wideAura.strokeColor = baseColor
            wideAura.shadowColor = baseColor
            wideAura.shadowRadius = 16.5 * spreadScale
            wideAura.opacity = Float(min(1.0, 0.92 * alphaScale))

            midHalo.strokeColor = baseColor
            midHalo.shadowColor = baseColor
            midHalo.shadowRadius = 6.5 * spreadScale
            midHalo.opacity = Float(min(1.0, 0.90 * alphaScale))
        }

        containerLayer.removeAnimation(forKey: "irisOpacity")
        containerLayer.opacity = Float(max(0.0, min(1.0, p)))
    }

    func animateGlow(color: MagSafeColor, targetOpacity: CGFloat, userGain: CGFloat, duration: TimeInterval, easeIn: Bool) {
        if color == .green || color == .orange {
            let g = max(0.30, min(1.50, userGain))
            if color != cachedColor || abs(g - cachedGain) > 0.005 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                cachedColor = color
                cachedGain = g

                let spreadScale = 0.76 + 0.24 * g
                let alphaScale = min(1.36, 0.56 + 0.44 * g)
                let baseColor: CGColor = (color == .green)
                    ? CGColor(red: 0.16, green: 0.89, blue: 0.36, alpha: 1.0)
                    : CGColor(red: 1.00, green: 0.54, blue: 0.04, alpha: 1.0)

                wideAura.strokeColor = baseColor
                wideAura.shadowColor = baseColor
                wideAura.shadowRadius = 16.5 * spreadScale
                wideAura.opacity = Float(min(1.0, 0.92 * alphaScale))

                midHalo.strokeColor = baseColor
                midHalo.shadowColor = baseColor
                midHalo.shadowRadius = 6.5 * spreadScale
                midHalo.opacity = Float(min(1.0, 0.90 * alphaScale))
                CATransaction.commit()
            }
        }

        let target = Float(max(0.0, min(1.0, targetOpacity)))
        let current = containerLayer.presentation()?.opacity ?? containerLayer.opacity
        containerLayer.removeAnimation(forKey: "irisOpacity")

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.opacity = target
        CATransaction.commit()

        guard duration > 0.01, abs(target - current) > 0.005 else { return }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = current
        anim.toValue = target
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: easeIn ? .easeIn : .easeOut)
        containerLayer.add(anim, forKey: "irisOpacity")
    }

    func clearGlow() {
        containerLayer.removeAnimation(forKey: "irisOpacity")
        containerLayer.opacity = 0.0
    }

    private static func buildPerimeterPath(
        size: CGSize,
        notch: CGRect?,
        inset: CGFloat,
        offset: CGPoint
    ) -> CGPath {
        let w = size.width
        let h = size.height
        let leftX = inset
        let rightX = w - inset
        let topY = h - inset
        let botY = inset
        let topCornerR: CGFloat = max(4.0, 11.0 - inset)
        let botCornerR: CGFloat = max(2.0, 4.0 - inset)

        let p = CGMutablePath()

        if let n = notch {
            // Clamp negative inset into the physical notch so walls never cross on any screen size.
            let maxNotchExpand = min(n.height * 0.42, n.width * 0.25)
            let nInset = max(-maxNotchExpand, inset)

            let nL = n.minX - nInset
            let nR = n.maxX + nInset
            let nMidX = (nL + nR) / 2.0
            let nBotY = h - n.height - nInset
            let shoulderR: CGFloat = min(10.0, max(2.0, 6.0 - nInset))
            let nBotR: CGFloat = max(2.0, 10.0 + nInset)

            p.move(to: CGPoint(x: nMidX, y: nBotY))
            p.addLine(to: CGPoint(x: nR - nBotR, y: nBotY))
            p.addQuadCurve(to: CGPoint(x: nR, y: nBotY + nBotR), control: CGPoint(x: nR, y: nBotY))
            p.addLine(to: CGPoint(x: nR, y: topY - shoulderR))
            p.addQuadCurve(to: CGPoint(x: nR + shoulderR, y: topY), control: CGPoint(x: nR, y: topY))
            p.addLine(to: CGPoint(x: rightX - topCornerR, y: topY))
            p.addQuadCurve(to: CGPoint(x: rightX, y: topY - topCornerR), control: CGPoint(x: rightX, y: topY))
            p.addLine(to: CGPoint(x: rightX, y: botY + botCornerR))
            p.addQuadCurve(to: CGPoint(x: rightX - botCornerR, y: botY), control: CGPoint(x: rightX, y: botY))
            p.addLine(to: CGPoint(x: leftX + botCornerR, y: botY))
            p.addQuadCurve(to: CGPoint(x: leftX, y: botY + botCornerR), control: CGPoint(x: leftX, y: botY))
            p.addLine(to: CGPoint(x: leftX, y: topY - topCornerR))
            p.addQuadCurve(to: CGPoint(x: leftX + topCornerR, y: topY), control: CGPoint(x: leftX, y: topY))
            p.addLine(to: CGPoint(x: nL - shoulderR, y: topY))
            p.addQuadCurve(to: CGPoint(x: nL, y: topY - shoulderR), control: CGPoint(x: nL, y: topY))
            p.addLine(to: CGPoint(x: nL, y: nBotY + nBotR))
            p.addQuadCurve(to: CGPoint(x: nL + nBotR, y: nBotY), control: CGPoint(x: nL, y: nBotY))
            p.closeSubpath()
        } else {
            let cornerR: CGFloat = max(2.0, 6.0 - inset)
            let rect = CGRect(x: leftX, y: botY, width: rightX - leftX, height: topY - botY)
            p.addRoundedRect(in: rect, cornerWidth: cornerR, cornerHeight: cornerR)
        }

        if offset != .zero {
            var tx = CGAffineTransform(translationX: offset.x, y: offset.y)
            return p.copy(using: &tx) ?? p
        }
        return p
    }
}
