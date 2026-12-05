import Foundation
import ServiceManagement

/// User preferences, stored in UserDefaults. Only used from the main thread.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private enum Key {
        static let enabled = "enabled"
        static let zoneLeft = "zoneLeft"
        static let zoneCenter = "zoneCenter"
        static let zoneRight = "zoneRight"
        static let pointerSpeed = "pointerSpeed"
        static let scrollMultiplier = "scrollMultiplier"
        static let scrollTrimVertical = "scrollTrimVertical"
        static let scrollTrimHorizontal = "scrollTrimHorizontal"
        static let pointerTrimHorizontal = "pointerTrimHorizontal"
        static let pointerTrimVertical = "pointerTrimVertical"
        static let naturalScroll = "naturalScroll"
        static let disableAcceleration = "disableAcceleration"
        static let launchedBefore = "launchedBefore"
    }

    private let defaults = UserDefaults.standard
    private let tuning = MouseTuning.shared

    /// Master switch: when off, the app changes no clicks, speeds or direction.
    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Key.enabled)
            push()
            if enabled { applyMotion() } else { restoreSystemMotion() }
        }
    }

    @Published private(set) var zones: ZoneConfig {
        didSet {
            defaults.set(zones.left, forKey: Key.zoneLeft)
            defaults.set(zones.center, forKey: Key.zoneCenter)
            defaults.set(zones.right, forKey: Key.zoneRight)
            push()
        }
    }

    /// Custom pointer speed, or nil to keep the macOS one.
    @Published var pointerSpeed: Double? {
        didSet {
            store(pointerSpeed, Key.pointerSpeed)
            if pointerSpeed == nil && oldValue != nil { tuning.restorePointerSpeed() }
            applyMotion()
        }
    }

    /// Magic Mouse pointer factor for horizontal / vertical movement on top of the pointer speed, or nil (×1).
    @Published var pointerTrimHorizontal: Double? {
        didSet { store(pointerTrimHorizontal, Key.pointerTrimHorizontal); applyMotion() }
    }
    @Published var pointerTrimVertical: Double? {
        didSet { store(pointerTrimVertical, Key.pointerTrimVertical); applyMotion() }
    }

    /// Whether pointer acceleration is off in macOS (System Settings → Mouse → Advanced). Read-only for the app;
    /// refreshed while the settings window is open.
    @Published private(set) var systemAccelerationOff = false

    /// Magic Mouse scrolling multiplier (1 = same as macOS), or nil to leave it alone.
    @Published var scrollMultiplier: Double? {
        didSet { store(scrollMultiplier, Key.scrollMultiplier); applyMotion() }
    }

    /// Extra factor for vertical / horizontal scrolling on top of scrollMultiplier, or nil (×1) to follow it.
    @Published var scrollTrimVertical: Double? {
        didSet { store(scrollTrimVertical, Key.scrollTrimVertical); applyMotion() }
    }
    @Published var scrollTrimHorizontal: Double? {
        didSet { store(scrollTrimHorizontal, Key.scrollTrimHorizontal); applyMotion() }
    }

    /// Scrolling multiplier actually applied to each axis.
    var verticalScrollMultiplier: Double { effectiveScroll(scrollTrimVertical) }
    var horizontalScrollMultiplier: Double { effectiveScroll(scrollTrimHorizontal) }

    /// Magic Mouse scroll direction (true = natural), or nil to follow macOS.
    @Published var naturalScroll: Bool? {
        didSet {
            if let naturalScroll { defaults.set(naturalScroll, forKey: Key.naturalScroll) } else { defaults.removeObject(forKey: Key.naturalScroll) }
            applyMotion()
        }
    }

    private init() {
        defaults.register(defaults: [Key.enabled: true])
        enabled = defaults.bool(forKey: Key.enabled)
        let stored = ZoneConfig(left: defaults.integer(forKey: Key.zoneLeft),
                                center: defaults.integer(forKey: Key.zoneCenter),
                                right: defaults.integer(forKey: Key.zoneRight))
        zones = stored.isValid ? stored : .default
        pointerSpeed = (defaults.object(forKey: Key.pointerSpeed) as? Double).map { min(max($0, MouseTuning.pointerRange.lowerBound), MouseTuning.pointerRange.upperBound) }
        scrollMultiplier = (defaults.object(forKey: Key.scrollMultiplier) as? Double).map { min(max($0, MouseTuning.scrollMultiplierRange.lowerBound), MouseTuning.scrollMultiplierRange.upperBound) }
        scrollTrimVertical = AppSettings.sanitizedTrim(defaults.object(forKey: Key.scrollTrimVertical) as? Double)
        scrollTrimHorizontal = AppSettings.sanitizedTrim(defaults.object(forKey: Key.scrollTrimHorizontal) as? Double)
        pointerTrimHorizontal = AppSettings.sanitizedTrim(defaults.object(forKey: Key.pointerTrimHorizontal) as? Double,
                                                          in: MouseTuning.pointerTrimRange)
        pointerTrimVertical = AppSettings.sanitizedTrim(defaults.object(forKey: Key.pointerTrimVertical) as? Double,
                                                        in: MouseTuning.pointerTrimRange)
        naturalScroll = defaults.object(forKey: Key.naturalScroll) as? Bool
        systemAccelerationOff = tuning.systemAccelerationOff
        migrateOldSettings()
        push()
    }

    /// true only the first time the app is opened.
    func consumeFirstLaunch() -> Bool {
        if defaults.bool(forKey: Key.launchedBefore) { return false }
        defaults.set(true, forKey: Key.launchedBefore)
        return true
    }

    private func push() {
        GestureEngine.shared.configure(enabled: enabled, zones: zones)
    }

    private func store(_ value: Double?, _ key: String) {
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    // MARK: Pointer and scrolling

    /// Applies speeds and direction. Called again when the mouse connects, on wake,
    /// and when macOS changes its own scroll direction setting.
    func applyMotion() {
        guard enabled else {
            EventTap.shared.invertMouseScroll = false
            EventTap.shared.verticalScrollMultiplier = 1
            EventTap.shared.horizontalScrollMultiplier = 1
            EventTap.shared.horizontalPointerFactor = 1
            EventTap.shared.verticalPointerFactor = 1
            return
        }
        if let pointerSpeed { tuning.setPointerSpeed(pointerSpeed) }
        EventTap.shared.horizontalPointerFactor = pointerTrimHorizontal ?? 1
        EventTap.shared.verticalPointerFactor = pointerTrimVertical ?? 1
        EventTap.shared.verticalScrollMultiplier = verticalScrollMultiplier
        EventTap.shared.horizontalScrollMultiplier = horizontalScrollMultiplier
        let wantNatural = naturalScroll ?? tuning.systemNaturalScroll
        EventTap.shared.invertMouseScroll = wantNatural != tuning.systemNaturalScroll
        objectWillChange.send()
    }

    /// Puts the macOS values back (when the app is turned off or quits).
    func restoreSystemMotion() {
        if pointerSpeed != nil { tuning.restorePointerSpeed() }
        EventTap.shared.invertMouseScroll = false
        EventTap.shared.verticalScrollMultiplier = 1
        EventTap.shared.horizontalScrollMultiplier = 1
        EventTap.shared.horizontalPointerFactor = 1
        EventTap.shared.verticalPointerFactor = 1
    }

    /// General speed × axis trim, kept within the slider range. The trim itself is kept, so the ratio
    /// between the axes comes back once the general speed moves away from the edge.
    private func effectiveScroll(_ trim: Double?) -> Double {
        let range = MouseTuning.scrollMultiplierRange
        let value = min(max((scrollMultiplier ?? 1) * (trim ?? 1), range.lowerBound), range.upperBound)
        // general × (axis / general) can land a hair off ×1 (1.9 × 1/1.9 = 0.9999…); ×1 must stay exact,
        // otherwise single lines and points get truncated to zero.
        return abs(value - 1) < 1e-9 ? 1 : value
    }

    /// New trim for an axis whose slider reports the speed `value`; nil when it equals the general speed.
    /// If the reported speed is the one already shown (a click on a slider held at ×0.2 or ×5 by the general
    /// speed), the stored trim is kept, so the ratio between the axes isn't lost.
    func scrollTrim(_ trim: Double?, forAxisSpeed value: Double) -> Double? {
        if abs(value - (effectiveScroll(trim) * 10).rounded() / 10) < 0.001 { return trim }
        guard let newTrim = AppSettings.sanitizedTrim(value / (scrollMultiplier ?? 1)) else { return nil }
        return abs(newTrim - 1) < 0.001 ? nil : newTrim
    }

    /// New pointer factor for an axis whose slider reports `value`; nil (follow the pointer speed) at ×1.
    static func pointerTrim(forAxisFactor value: Double) -> Double? {
        guard let trim = sanitizedTrim(value, in: MouseTuning.pointerTrimRange) else { return nil }
        return abs(trim - 1) < 0.001 ? nil : trim
    }

    /// Stored trims that aren't a positive finite number are ignored (the axis follows the general speed);
    /// the rest is kept within `range`.
    private static func sanitizedTrim(_ trim: Double?, in range: ClosedRange<Double> = MouseTuning.scrollTrimRange) -> Double? {
        guard let trim, trim.isFinite, trim > 0 else { return nil }
        return min(max(trim, range.lowerBound), range.upperBound)
    }

    /// Re-reads the macOS settings the app shows but can't change.
    func refreshSystemState() {
        let off = tuning.systemAccelerationOff
        if off != systemAccelerationOff { systemAccelerationOff = off }
        // Optimize was waiting for the user to turn macOS acceleration off: finish it now.
        if off && optimizeWaitingForMacOS {
            optimizeWaitingForMacOS = false
            pointerSpeed = MouseTuning.optimizedPointerSpeed
        }
    }

    /// Optimize was pressed while macOS acceleration was on; it finishes once the user turns it off.
    @Published private(set) var optimizeWaitingForMacOS = false

    /// The setup closest to how mice feel on Windows: macOS pointer acceleration off (linear movement), a
    /// moderate speed and classic scrolling. Acceleration can only be turned off in System Settings, and with
    /// it on a speed meant for linear mode would be uncontrollable, so the speed is applied only once it's off.
    func optimize() {
        naturalScroll = false
        refreshSystemState()
        if systemAccelerationOff {
            pointerSpeed = MouseTuning.optimizedPointerSpeed
        } else {
            optimizeWaitingForMacOS = true
            tuning.openMouseSettings()
        }
    }

    /// Cleans up settings from earlier versions.
    private func migrateOldSettings() {
        // The old scrolling speed was applied through HID: put the macOS value back.
        if defaults.object(forKey: "scrollSpeed") != nil {
            tuning.restoreScrollAcceleration()
            defaults.removeObject(forKey: "scrollSpeed")
        }
        // Version 1.0.0 had its own "no acceleration" option (acceleration -1, at a fixed, slow speed).
        // It was replaced by the macOS setting; drop it and give the pointer a normal speed again.
        if defaults.object(forKey: Key.disableAcceleration) != nil {
            let wasOn = defaults.bool(forKey: Key.disableAcceleration)
            defaults.removeObject(forKey: Key.disableAcceleration)
            if wasOn && pointerSpeed == nil { tuning.restorePointerSpeed() }
        }
        for key in ["mode", "highlightPointer", "highlightSize"] { defaults.removeObject(forKey: key) }
    }

    // MARK: Zones

    private static func clamp(_ v: Int, _ lo: Int, _ hi: Int) -> Int { min(max(v, lo), hi) }

    /// Changes the left width; the right stays and the middle takes the rest.
    func setLeft(_ value: Int) {
        let l = AppSettings.clamp(value, ZoneConfig.minimumLeft, 100 - zones.right - ZoneConfig.minimum)
        zones = ZoneConfig(left: l, center: 100 - l - zones.right, right: zones.right)
    }

    /// Changes the right width; the left stays and the middle takes the rest.
    func setRight(_ value: Int) {
        let r = AppSettings.clamp(value, ZoneConfig.minimum, 100 - zones.left - ZoneConfig.minimum)
        zones = ZoneConfig(left: zones.left, center: 100 - zones.left - r, right: r)
    }

    /// Moves the line between left and middle (percent from the left edge).
    func moveLeftDivider(to percent: Int) { setLeft(percent) }

    /// Moves the line between middle and right (percent from the left edge).
    func moveRightDivider(to percent: Int) { setRight(100 - percent) }

    func resetZones() { zones = .default }

    // MARK: Open at login

    var launchAtLogin: Bool { SMAppService.mainApp.status == .enabled }

    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            appLog.error("Open at login: \(error.localizedDescription, privacy: .public)")
        }
        objectWillChange.send()
    }
}

/// Live state shown by the settings window. Only touched from the main thread.
final class LiveTouches: ObservableObject {
    static let shared = LiveTouches()
    @Published var points: [TouchPoint] = []
    @Published var lastClick: MouseButton?
    @Published var connectedMice = 0
    @Published var accessibilityGranted = false
}

