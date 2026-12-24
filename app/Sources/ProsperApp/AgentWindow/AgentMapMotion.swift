import AppKit
import Combine
import IOKit.ps
import ProsperExtensionsMac
import SwiftUI

// #2906 (#2900): what lets the level in the agents map's vessels move, and the wave itself. Core Animation runs the wave: no
// timer, no display link and no work of this program per frame.

/// Where the map reads the power and the key window, and how it is told of a change. Tests give their own.
@MainActor
struct AgentMapPower {
    var onBattery: @MainActor () -> Bool
    var lowPower: @MainActor () -> Bool
    var isKey: @MainActor (NSWindow) -> Bool
    /// Calls back on main when the Mac goes on or off battery, until the answer is let go of; nil: nothing would tell.
    var watchBattery: @MainActor (_ tell: @escaping @MainActor () -> Void) -> AnyCancellable?
    /// Posts the key window's notices and Low Power Mode's.
    var center: NotificationCenter

    static let system = AgentMapPower(
        // "" is a Mac that names no source; a UPS counts as a battery.
        onBattery: { !["", kIOPMACPowerKey].contains(SystemInfo.powerSource()) },
        lowPower: { ProcessInfo.processInfo.isLowPowerModeEnabled },
        isKey: { $0.isKeyWindow },
        watchBattery: watchSource,
        center: .default)

    private final class Told {
        let tell: @MainActor () -> Void
        init(_ tell: @escaping @MainActor () -> Void) { self.tell = tell }
    }

    /// The system's notice for mains to battery and back only; the general one also comes with each percent.
    private static func watchSource(_ tell: @escaping @MainActor () -> Void) -> AnyCancellable? {
        let told = Unmanaged.passRetained(Told(tell))
        guard let source = IOPSCreateLimitedPowerNotification({ context in
            guard let context else { return }
            let told = Unmanaged<Told>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { told.tell() }   // the source is on the main run loop alone
        }, told.toOpaque())?.takeRetainedValue() else {
            told.release()
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return AnyCancellable {
            CFRunLoopSourceInvalidate(source)   // also takes it off the run loop
            told.release()
        }
    }
}

/// Whether the levels may move at all: the map is shown, its window is key, and the Mac is neither on battery nor in Low
/// Power Mode. AgentMapModel makes one when it opens and stops it when it closes; stopped, it is told of nothing.
@MainActor
final class AgentMapMotion: ObservableObject {
    /// For a vessel without a map: it never moves.
    static let inert = AgentMapMotion()

    @Published private(set) var isOn = false
    private var power: AgentMapPower?
    private var shown = false, key = false, battery = true, low = true
    private weak var window: NSWindow?
    private var powerNotices: [AnyCancellable] = [], keyNotices: [AnyCancellable] = []

    /// The notices it holds.
    var notices: Int { powerNotices.count + keyNotices.count }

    func start(shown: Bool, power: AgentMapPower) {
        stop()
        self.power = power
        self.shown = shown
        // Told first and read after, so that no change falls between.
        let watch = power.watchBattery { [weak self] in self?.readPower() }
        let mode = power.center.publisher(for: .NSProcessInfoPowerStateDidChange).sink { @Sendable [weak self] _ in
            // It comes on a queue of the system's, so this closure must not be the main actor's.
            guard Thread.isMainThread else { DispatchQueue.main.async { [weak self] in self?.readPower() }; return }
            MainActor.assumeIsolated { self?.readPower() }
        }
        powerNotices = [watch, mode].compactMap { $0 }
        readPower()
    }

    func stop() {
        power = nil
        powerNotices = []
        keyNotices = []
        window = nil
        key = false
        update()
    }

    func setShown(_ on: Bool) {
        shown = on
        update()
    }

    /// The window the vessels are in, told by them.
    func take(_ window: NSWindow) {
        guard let power, window !== self.window else { return }
        self.window = window
        func notice(_ name: Notification.Name, _ key: Bool) -> AnyCancellable {
            power.center.publisher(for: name, object: window).sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.key = key
                    self?.update()
                }
            }
        }
        keyNotices = [notice(NSWindow.didBecomeKeyNotification, true), notice(NSWindow.didResignKeyNotification, false)]
        key = power.isKey(window)
        update()
    }

    private func readPower() {
        guard let power else { return }   // a notice that was under way when the map closed
        battery = powerNotices.count < 2 || power.onBattery()   // nothing would tell of a change: as on battery
        low = power.lowPower()
        update()
    }

    private func update() {
        let on = power != nil && shown && key && !battery && !low
        if on != isOn { isOn = on }
    }
}

/// The moving surface of one level: two periods of a wave, each as wide as the vessel, that Core Animation moves to the left
/// by one, again and again. It covers `lift` points above and below the level and `foot` points of the liquid under them.
final class AgentMapWaveView: NSView {
    static let animationKey = "wave"
    /// The time for one period.
    static let period: TimeInterval = 7

    private struct Shape: Equatable { var width: CGFloat = 0, swell: CGFloat = 0, middle: CGFloat = 0 }

    let wave = CAShapeLayer()
    private var ink = NSColor.clear
    private var lift: CGFloat = 0, foot: CGFloat = 0
    private var shape = Shape()
    private weak var motion: AgentMapMotion?
    private var told: AnyCancellable?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        wave.anchorPoint = .zero
        wave.isHidden = true
        layer?.addSublayer(wave)
        setAccessibilityElement(false)
        setAccessibilityHidden(true)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// `lift` 0: the level is still and drawn without this view.
    func set(ink: NSColor, lift: CGFloat, foot: CGFloat, motion: AgentMapMotion) {
        self.ink = ink
        self.lift = lift
        self.foot = foot
        if motion !== self.motion {
            self.motion = motion
            // Told directly too: SwiftUI may draw a hidden window late or never, and the animation must be gone at once.
            told = motion.$isOn.dropFirst().sink { [weak self] on in MainActor.assumeIsolated { self?.draw(on) } }
            tellWindow()
        }
        draw(motion.isOn)
    }

    override func layout() {
        super.layout()
        draw(motion?.isOn ?? false)
    }

    override func viewDidMoveToWindow() {   // Core Animation drops animations with the window
        super.viewDidMoveToWindow()
        wave.removeAnimation(forKey: Self.animationKey)
        tellWindow()
        draw(motion?.isOn ?? false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        draw(motion?.isOn ?? false)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// After SwiftUI's update, as the answer can change what it draws.
    private func tellWindow() {
        guard window != nil else { return }
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window else { return }
                self.motion?.take(window)
            }
        }
    }

    private func draw(_ on: Bool) {
        let runs = on && lift > 0 && window != nil && bounds.width > 0
        let new = Shape(width: bounds.width, swell: runs ? lift : 0, middle: foot + lift)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wave.isHidden = lift <= 0
        effectiveAppearance.performAsCurrentDrawingAppearance { wave.fillColor = ink.cgColor }
        if new != shape { wave.path = Self.path(width: new.width, swell: new.swell, middle: new.middle) }
        if !runs {
            wave.removeAnimation(forKey: Self.animationKey)
        } else if new.width != shape.width || wave.animation(forKey: Self.animationKey) == nil {
            let a = CABasicAnimation(keyPath: "position.x")
            a.fromValue = 0
            a.toValue = -new.width
            a.duration = Self.period
            a.repeatCount = .infinity
            a.isRemovedOnCompletion = false   // else Core Animation drops it in a window that is not on screen
            a.preferredFrameRateRange = CAFrameRateRange(minimum: 15, maximum: 30, preferred: 30)   // slow: no more is seen
            wave.add(a, forKey: Self.animationKey)   // in place of the one with the same key
        }
        shape = new
        CATransaction.commit()
    }

    /// From the bottom up to the surface; `swell` 0 is flat at `middle`.
    static func path(width: CGFloat, swell: CGFloat, middle: CGFloat) -> CGPath {
        let p = CGMutablePath(), steps = swell > 0 ? 80 : 1
        p.move(to: .zero)
        for i in 0...steps {
            let part = CGFloat(i) / CGFloat(steps)
            p.addLine(to: CGPoint(x: 2 * width * part, y: middle + swell * sin(part * 4 * .pi)))
        }
        p.addLine(to: CGPoint(x: 2 * width, y: 0))
        p.closeSubpath()
        return p
    }
}

struct AgentMapWave: NSViewRepresentable {
    let ink: Color
    let lift: CGFloat, foot: CGFloat
    let motion: AgentMapMotion

    func makeNSView(context: Context) -> AgentMapWaveView { AgentMapWaveView() }
    func updateNSView(_ v: AgentMapWaveView, context: Context) { v.set(ink: NSColor(ink), lift: lift, foot: foot, motion: motion) }
}
