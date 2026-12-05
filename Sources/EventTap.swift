import AppKit
import CoreGraphics
import IOKit

private func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent,
                         refcon: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    EventTap.shared.handle(type: type, event: event)
}

/// Intercepts the system's left/right clicks and turns them into the button of the zone under the finger,
/// applies the requested speed and direction to Magic Mouse scrolling, and its per-direction pointer speed.
/// Requires the Accessibility permission.
final class EventTap {
    static let shared = EventTap()

    private enum Phase { case down, dragged, up }

    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    /// Physical button pressed → button it is being turned into (so drag and release match the press).
    private var pending: [MouseButton: MouseButton] = [:]

    /// Reverse the direction of scrolling that comes from the Magic Mouse (set by AppSettings).
    var invertMouseScroll = false
    /// Multipliers for vertical and horizontal scrolling that comes from the Magic Mouse
    /// (set by AppSettings; 1 = unchanged).
    var verticalScrollMultiplier: Double = 1
    var horizontalScrollMultiplier: Double = 1
    /// The current scroll gesture started with a finger on the Magic Mouse.
    private var scrollFromMouse = false
    private var lineRemainder: (Double, Double) = (0, 0)
    private var pointRemainder: (Double, Double) = (0, 0)

    /// Pointer factors for horizontal and vertical movement of the Magic Mouse, on top of the HID pointer speed
    /// (set by AppSettings; 1 = unchanged).
    var horizontalPointerFactor: Double = 1 { didSet { updateMotionTap() } }
    var verticalPointerFactor: Double = 1 { didSet { updateMotionTap() } }
    /// Registry entry IDs of the Magic Mice's multitouch services and their parents (set by Multitouch).
    var mouseRegistryIDs: Set<UInt64> = [] {
        didSet {
            // A sender may have come or gone even if the set is the same.
            senderIsMouse.removeAll()
            guard mouseRegistryIDs != oldValue else { return }
            motion.target = nil
            motionLogBudget = 20
            appLog.notice("Magic Mouse registry IDs: \(self.mouseRegistryIDs.sorted(), privacy: .public)")
            updateMotionTap()
        }
    }
    /// Sender ID (registry entry ID of the HID service) → whether it is a Magic Mouse.
    private var senderIsMouse: [UInt64: Bool] = [:]
    /// Second tap, for mouseMoved and otherMouseDragged only (see updateMotionTap).
    private var motionPort: CFMachPort?
    private var motionSource: CFRunLoopSource?
    private var motion = Motion()
    /// How many more pointer lines may be logged (reset when the mice change), to keep the log readable.
    private var motionLogBudget = 20
    /// Bounds of the active displays; nil until needed again after a display change.
    private var displayBounds: [CGRect]?

    /// Pointer movement being adjusted.
    private struct Motion {
        /// Where the pointer was last put, or nil when the next event has nothing to be measured against.
        var target: CGPoint?
        /// Where macOS had put the pointer before that warp.
        var native: CGPoint = .zero
        /// Fractions of a pixel not applied yet (the pointer is put on whole pixels). Kept when another device moves
        /// the pointer, so slow movement at a low factor isn't lost.
        var carry: (x: Double, y: Double) = (0, 0)

        /// Measure the next event from here, without moving anything.
        mutating func restart(at point: CGPoint) {
            target = point
            native = point
        }
    }

    /// Not a public CGEventField: the registry entry ID of the IOKit service that sent the event, 0 when
    /// an app posted it (Mac Mouse Fix's kMFCGEventFieldSenderID). Imported C enums accept values they don't
    /// list, so this doesn't fail (Mos builds the same field this way).
    private static let senderIDField = CGEventField(rawValue: 87)!

    private init() {
        _ = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.displayBounds = nil
            self?.motion.target = nil
        }
    }

    var isRunning: Bool { port != nil }

    @discardableResult
    func start() -> Bool {
        if port != nil { return true }
        guard let (port, source) = EventTap.createTap([.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                                       .rightMouseDown, .rightMouseUp, .rightMouseDragged,
                                                       .scrollWheel]) else {
            appLog.error("Could not create the event tap (is the Accessibility permission missing?)")
            return false
        }
        self.port = port
        self.source = source
        appLog.notice("Event tap active")
        updateMotionTap()
        return true
    }

    private static func createTap(_ types: [CGEventType]) -> (CFMachPort, CFRunLoopSource)? {
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1.rawValue)) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                           options: .defaultTap, eventsOfInterest: mask,
                                           callback: tapCallback, userInfo: nil) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return (port, source)
    }

    /// mouseMoved and otherMouseDragged go through a second tap that only exists while a pointer factor is in use
    /// and a Magic Mouse is known: otherwise every movement would wake the app, and a busy main thread would hold
    /// the pointer back. A tap's events can't be changed once it exists, and a separate one means adding or
    /// removing it never touches the tap that clicks and scrolling go through. If it can't be created, the next
    /// change of factors or mice tries again.
    private func updateMotionTap() {
        let needed = port != nil && !mouseRegistryIDs.isEmpty
            && (horizontalPointerFactor != 1 || verticalPointerFactor != 1)
        if !needed { motion.target = nil }
        if needed == (motionPort != nil) { return }
        if let motionPort {
            CGEvent.tapEnable(tap: motionPort, enable: false)
            if let motionSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), motionSource, .commonModes) }
            CFMachPortInvalidate(motionPort)
            self.motionPort = nil
            motionSource = nil
            appLog.notice("Pointer movement tap removed")
            return
        }
        guard let (newPort, newSource) = EventTap.createTap([.mouseMoved, .otherMouseDragged]) else {
            appLog.error("Could not create the pointer movement tap")
            return
        }
        motionPort = newPort
        motionSource = newSource
        appLog.notice("Pointer movement tap active")
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // The callback doesn't say which tap it was: turn both back on.
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            if let motionPort { CGEvent.tapEnable(tap: motionPort, enable: true) }
            motion.target = nil
            return pass
        case .scrollWheel:
            handleScroll(event)
            return pass
        case .mouseMoved:
            scalePointer(event)
            return pass
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            // Then on to the button rewrite below.
            scalePointer(event)
        default:
            break
        }

        guard let (physical, phase) = EventTap.classify(type) else { return pass }

        switch phase {
        case .down:
            let decided = GestureEngine.shared.currentZone
            let target = decided ?? physical
            pending[physical] = target
            if target != physical { EventTap.rewrite(event, to: target, phase: .down) }
            if let decided { LiveTouches.shared.lastClick = decided }
            if target == .center { Engagement.recordMiddleClick() }
        case .dragged:
            if let target = pending[physical], target != physical {
                EventTap.rewrite(event, to: target, phase: .dragged)
            }
        case .up:
            if let target = pending.removeValue(forKey: physical), target != physical {
                EventTap.rewrite(event, to: target, phase: .up)
            }
        }
        return pass
    }

    /// Applies speed and direction to scrolling that comes from the Magic Mouse. Mouse and trackpad scroll
    /// events look the same, so a gesture that starts with a finger on the mouse is attributed to the mouse;
    /// the momentum that follows belongs to that gesture.
    private func handleScroll(_ event: CGEvent) {
        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        // Phases: 0 = none (plain wheel), 1 = began, 128 = may begin
        if momentum == 0 && (phase == 0 || phase == 1 || phase == 128) {
            let fromMouse = GestureEngine.shared.isTouched
            if phase == 1 {
                appLog.notice("Scroll: mouse \(fromMouse, privacy: .public), vertical x\(self.verticalScrollMultiplier, privacy: .public), horizontal x\(self.horizontalScrollMultiplier, privacy: .public), invert \(self.invertMouseScroll, privacy: .public)")
            }
            if fromMouse != scrollFromMouse || phase != 0 { lineRemainder = (0, 0); pointRemainder = (0, 0) }
            scrollFromMouse = fromMouse
        }
        // Axis 1 is vertical, axis 2 horizontal.
        let sign: Double = invertMouseScroll ? -1 : 1
        let factor1 = verticalScrollMultiplier * sign
        let factor2 = horizontalScrollMultiplier * sign
        guard scrollFromMouse, factor1 != 1 || factor2 != 1 else { return }
        // An axis at ×1 passes through exactly: drop what it carried over from another speed.
        if factor1 == 1 { lineRemainder.0 = 0; pointRemainder.0 = 0 }
        if factor2 == 1 { lineRemainder.1 = 0; pointRemainder.1 = 0 }

        // Read everything before writing: setting one field can recompute the others.
        let d1 = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let d2 = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        let f1 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let f2 = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let p1 = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        let p2 = Double(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))

        // Lines and points are integers: whatever doesn't reach a whole unit is carried to the next event,
        // so small movements aren't lost at low speeds.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: EventTap.scaled(d1, factor1, &lineRemainder.0))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: EventTap.scaled(d2, factor2, &lineRemainder.1))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: f1 * factor1)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: f2 * factor2)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: EventTap.scaled(p1, factor1, &pointRemainder.0))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: EventTap.scaled(p2, factor2, &pointRemainder.1))
    }

    /// Applies the horizontal and vertical pointer factors to movement of the Magic Mouse. By the time the tap
    /// sees the event macOS has already moved the pointer, and changing the event doesn't move it, so the pointer
    /// is put (warped) where the factors say. The event then reports that place and movement, so apps agree.
    private func scalePointer(_ event: CGEvent) {
        let kx = horizontalPointerFactor, ky = verticalPointerFactor
        guard kx != 1 || ky != 1, !mouseRegistryIDs.isEmpty else { return }
        let location = event.location
        // Something else moved the pointer (the trackpad, another mouse, an app): measure from here.
        guard isFromMouse(event) else { motion.restart(at: location); return }
        let field = (x: event.getDoubleValueField(.mouseEventDeltaX), y: event.getDoubleValueField(.mouseEventDeltaY))
        // Nothing to measure against: the delta fields may still hold an earlier warp, so this event only sets
        // where the next one is measured from.
        guard let target = motion.target else { motion.restart(at: location); return }
        guard let moved = EventTap.movement(location: location, target: target, native: motion.native, field: field) else {
            logMotion("Pointer: movement (\(Double(location.x - target.x)), \(Double(location.y - target.y))) doesn't match delta (\(field.x), \(field.y)): starting over")
            motion.restart(at: location)
            return
        }

        // The pointer goes where it was put plus the scaled movement. A direction at ×1 keeps macOS's position
        // exactly (it was never warped, so the two agree); the other is put on whole pixels (a warp lands on whole
        // pixels anyway) and the rest is carried.
        if kx == 1 { motion.carry.x = 0 }
        if ky == 1 { motion.carry.y = 0 }
        let wantX = Double(target.x) + kx * moved.x + motion.carry.x
        let wantY = Double(target.y) + ky * moved.y + motion.carry.y
        let wanted = CGPoint(x: kx == 1 ? location.x : CGFloat(wantX.rounded(.down)),
                             y: ky == 1 ? location.y : CGFloat(wantY.rounded(.down)))
        let point = clampToDisplays(wanted)
        // Stopped at an edge: nothing left to carry that way.
        motion.carry = (kx != 1 && point.x == wanted.x ? wantX - Double(point.x) : 0,
                        ky != 1 && point.y == wanted.y ? wantY - Double(point.y) : 0)

        // The cursor position right now tells whether the previous warp had landed when this event was made.
        if motionLogBudget > 0 {
            let cursor = CGEvent(source: nil)?.location ?? .zero
            logMotion("Pointer: x\(kx) y\(ky), delta (\(field.x), \(field.y)), moved (\(moved.x), \(moved.y)), from (\(Double(target.x)), \(Double(target.y))) at (\(Double(location.x)), \(Double(location.y))) → (\(Double(point.x)), \(Double(point.y))), cursor (\(Double(cursor.x)), \(Double(cursor.y)))")
        }
        if point != location {
            let result = CGWarpMouseCursorPosition(point)
            guard result == .success else {
                logMotion("Pointer: warp failed (\(result.rawValue)): starting over")
                motion.restart(at: location)
                return
            }
            // Without this, macOS ignores the mouse for a moment after a warp.
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        motion.native = location
        motion.target = point
        event.location = point
        event.setDoubleValueField(.mouseEventDeltaX, value: Double(point.x - target.x))
        event.setDoubleValueField(.mouseEventDeltaY, value: Double(point.y - target.y))
    }

    /// Movement of the mouse since the previous event, or nil when something else moved the pointer. It is
    /// measured from where the pointer was last put (`target`), not taken from the delta fields: after a warp those
    /// also hold the warp (seen by Mac Mouse Fix and on the Apple forums), and scaling that would feed back. The
    /// fields still serve as a check, with or without the warp in them; a movement that matches neither is not the
    /// mouse's (an app moved the pointer…), and is not amplified.
    /// Assumes the warp has landed before the next event is made; the log line with the cursor position shows
    /// whether that holds.
    static func movement(location: CGPoint, target: CGPoint, native: CGPoint,
                         field: (x: Double, y: Double)) -> (x: Double, y: Double)? {
        let jump = (x: Double(target.x - native.x), y: Double(target.y - native.y))
        let moved = (x: Double(location.x - target.x), y: Double(location.y - target.y))
        let plain = max(abs(moved.x - field.x), abs(moved.y - field.y))
        let withWarp = max(abs(moved.x + jump.x - field.x), abs(moved.y + jump.y - field.y))
        // Delta fields are whole numbers, and acceleration may round them differently from the position.
        let tolerance = 2 + 0.25 * max(abs(field.x), abs(field.y))
        return min(plain, withWarp) <= tolerance ? moved : nil
    }

    private func logMotion(_ text: String) {
        guard motionLogBudget > 0 else { return }
        motionLogBudget -= 1
        appLog.notice("\(text, privacy: .public)")
    }

    /// Whether the event comes from a Magic Mouse, by its sender ID. Events posted by apps (sender 0) and
    /// unknown senders are left alone. The answer is cached per sender, so IOKit is only asked once per device.
    private func isFromMouse(_ event: CGEvent) -> Bool {
        let raw = event.getIntegerValueField(EventTap.senderIDField)
        guard raw != 0 else { return false }
        let sender = UInt64(bitPattern: raw)
        if let known = senderIsMouse[sender] { return known }
        let isMouse = mouseRegistryIDs.contains(sender)
            || EventTap.parentIDs(of: sender).contains { mouseRegistryIDs.contains($0) }
        senderIsMouse[sender] = isMouse
        appLog.notice("Pointer events from sender \(sender, privacy: .public): Magic Mouse \(isMouse, privacy: .public) (known IDs: \(self.mouseRegistryIDs.sorted(), privacy: .public))")
        return isMouse
    }

    /// Registry entry IDs of a few levels of parents of the entry with this ID (like Mac Mouse Fix, which walks
    /// up from the sender to find its HID device).
    private static func parentIDs(of entryID: UInt64) -> [UInt64] {
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entryID))
        guard entry != 0 else { return [] }
        var ids: [UInt64] = []
        for _ in 0..<5 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(entry)
            entry = parent
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS { ids.append(id) }
        }
        IOObjectRelease(entry)
        return ids
    }

    /// Keeps a point on a display. Off every display (past an edge, or in a gap between displays), it goes to the
    /// nearest point that is on one, so the pointer stops at an outer edge and carries on onto a neighbouring display.
    private func clampToDisplays(_ point: CGPoint) -> CGPoint {
        let screens = activeDisplayBounds()
        if screens.isEmpty || screens.contains(where: { $0.contains(point) }) { return point }
        let candidates = screens.map {
            CGPoint(x: min(max(point.x, $0.minX), $0.maxX - 1), y: min(max(point.y, $0.minY), $0.maxY - 1))
        }
        return candidates.min { hypot($0.x - point.x, $0.y - point.y) < hypot($1.x - point.x, $1.y - point.y) } ?? point
    }

    private func activeDisplayBounds() -> [CGRect] {
        if let displayBounds { return displayBounds }
        let maxDisplays: UInt32 = 16
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(maxDisplays))
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(maxDisplays, &ids, &count) == .success else { return [] }
        let bounds = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        displayBounds = bounds
        return bounds
    }

    private static func scaled(_ value: Double, _ factor: Double, _ remainder: inout Double) -> Int64 {
        let exact = value * factor + remainder
        let whole = exact.rounded(.towardZero)
        remainder = exact - whole
        return Int64(whole)
    }

    private static func classify(_ type: CGEventType) -> (MouseButton, Phase)? {
        switch type {
        case .leftMouseDown: return (.left, .down)
        case .leftMouseDragged: return (.left, .dragged)
        case .leftMouseUp: return (.left, .up)
        case .rightMouseDown: return (.right, .down)
        case .rightMouseDragged: return (.right, .dragged)
        case .rightMouseUp: return (.right, .up)
        default: return nil
        }
    }

    private static func eventType(for button: MouseButton, _ phase: Phase) -> CGEventType {
        switch (button, phase) {
        case (.left, .down): return .leftMouseDown
        case (.left, .dragged): return .leftMouseDragged
        case (.left, .up): return .leftMouseUp
        case (.right, .down): return .rightMouseDown
        case (.right, .dragged): return .rightMouseDragged
        case (.right, .up): return .rightMouseUp
        case (.center, .down): return .otherMouseDown
        case (.center, .dragged): return .otherMouseDragged
        case (.center, .up): return .otherMouseUp
        }
    }

    /// Changes the event's button and keeps everything else (position, click count for double clicks…).
    private static func rewrite(_ event: CGEvent, to button: MouseButton, phase: Phase) {
        event.type = eventType(for: button, phase)
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
    }
}
