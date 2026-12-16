import AppKit
import CoreGraphics
import CyclopLogic
import Foundation

/// Remote mouse and keyboard from the Windows viewer, posted as if typed here.
///
/// Called on the server's queue, never the main thread: a mouse move is
/// posted within the same hop that read it off the socket. The lock is
/// there for `setDisplay` and `reset`, which come from the main thread, and
/// is otherwise uncontended.
/// Posting needs Accessibility permission; without it macOS drops the events
/// quietly, which is the right failure — the store warns about it.
final class DeskBeamInput: @unchecked Sendable {
    private let lock = NSLock()
    private var displayID: CGDirectDisplayID?
    /// Fresh per event, never one made at launch: a source created before
    /// Accessibility was granted kept events from landing after it was.
    private var source: CGEventSource? { CGEventSource(stateID: .hidSystemState) }
    /// Buttons held right now, bit per `CGMouseButton`: moves become drags.
    private var pressed: UInt32 = 0
    /// Modifiers from the last key event, carried onto clicks: Cmd-click.
    private var flags: CGEventFlags = []
    private var lastPoint = CGPoint.zero
    private var lastDown: (button: CGMouseButton, at: TimeInterval, point: CGPoint)?
    private var clickCount: Int64 = 1
    /// Read once, on the main thread, where AppKit wants it read.
    private let doubleClickInterval = NSEvent.doubleClickInterval
    /// One log line per share: did input arrive, and could it be posted?
    private var loggedFirstInput = false

    /// The display the viewer is looking at; nil when not streaming.
    func setDisplay(_ id: CGDirectDisplayID?) {
        lock.withLock {
            displayID = id
            loggedFirstInput = false
        }
    }

    /// Lets go of anything still held, so a dropped viewer never leaves a
    /// drag or a modifier stuck down.
    func reset() {
        lock.withLock {
            for raw in [CGMouseButton.left, .right, .center] where pressed & (1 << raw.rawValue) != 0 {
                post(mouse: upType(raw), at: lastPoint, button: raw)
            }
            pressed = 0
            flags = []
        }
    }

    func handle(_ message: [String: Any]) {
        lock.withLock {
            guard let displayID, let kind = message["kind"] as? String else { return }
            if !loggedFirstInput {
                loggedFirstInput = true
                NSLog("Cyclop: DeskBeam remote input arrived (\(kind)); accessibility=\(AXIsProcessTrusted()) postEvent=\(CGPreflightPostEventAccess())")
            }
            switch kind {
            case "mouse_move", "mouse_down", "mouse_up", "wheel":
                let point = DeskBeamInputMap.point(
                    x: Self.double(message["x"]) ?? 0.5,
                    y: Self.double(message["y"]) ?? 0.5,
                    in: CGDisplayBounds(displayID)
                )
                lastPoint = point
                mouse(kind, message, at: point)
            case "key_down", "key_up":
                key(message, down: kind == "key_down")
            default:
                break
            }
        }
    }

    // MARK: - Mouse

    private func mouse(_ kind: String, _ message: [String: Any], at point: CGPoint) {
        switch kind {
        case "mouse_move":
            if pressed & 1 << CGMouseButton.left.rawValue != 0 {
                post(mouse: .leftMouseDragged, at: point, button: .left)
            } else if pressed & 1 << CGMouseButton.right.rawValue != 0 {
                post(mouse: .rightMouseDragged, at: point, button: .right)
            } else if pressed != 0 {
                post(mouse: .otherMouseDragged, at: point, button: .center)
            } else {
                post(mouse: .mouseMoved, at: point, button: .left)
            }
        case "mouse_down":
            let button = Self.button(message["button"])
            let now = ProcessInfo.processInfo.systemUptime
            // Double and triple clicks are a count macOS reads off the event,
            // not something it works out from timing.
            if let last = lastDown, last.button == button, now - last.at <= doubleClickInterval,
               abs(last.point.x - point.x) <= 4, abs(last.point.y - point.y) <= 4 {
                clickCount = min(clickCount + 1, 3)
            } else {
                clickCount = 1
            }
            lastDown = (button, now, point)
            pressed |= 1 << button.rawValue
            post(mouse: button == .left ? .leftMouseDown : button == .right ? .rightMouseDown : .otherMouseDown, at: point, button: button)
        case "mouse_up":
            let button = Self.button(message["button"])
            pressed &= ~(1 << button.rawValue)
            post(mouse: upType(button), at: point, button: button)
        case "wheel":
            // DOM deltas grow downward and rightward; a Mac wheel the other way.
            func pixels(_ value: Any?) -> Int32 {
                let v = -(Self.double(value) ?? 0)
                return v.isFinite ? Int32(max(min(v, 10_000), -10_000)) : 0
            }
            guard let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                wheel1: pixels(message["dy"]), wheel2: pixels(message["dx"]), wheel3: 0
            ) else { return }
            event.location = point
            event.flags = flags
            event.post(tap: .cghidEventTap)
        default:
            break
        }
    }

    private func upType(_ button: CGMouseButton) -> CGEventType {
        button == .left ? .leftMouseUp : button == .right ? .rightMouseUp : .otherMouseUp
    }

    private func post(mouse type: CGEventType, at point: CGPoint, button: CGMouseButton) {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
        if type != .mouseMoved {
            event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Keyboard

    private func key(_ message: [String: Any], down: Bool) {
        var flags: CGEventFlags = []
        if message["shift"] as? Bool == true { flags.insert(.maskShift) }
        if message["ctrl"] as? Bool == true { flags.insert(.maskControl) }
        if message["alt"] as? Bool == true { flags.insert(.maskAlternate) }
        if message["meta"] as? Bool == true { flags.insert(.maskCommand) }
        self.flags = flags
        guard let code = message["code"] as? String,
              let keyCode = DeskBeamInputMap.keyCode(forDOMCode: code),
              let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down)
        else { return }
        event.flags = flags
        if message["repeat"] as? Bool == true {
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        }
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Parsing

    /// DOM numbering: 0 left, 1 middle, 2 right.
    private static func button(_ value: Any?) -> CGMouseButton {
        switch (value as? NSNumber)?.intValue {
        case 1: return .center
        case 2: return .right
        default: return .left
        }
    }

    private static func double(_ value: Any?) -> Double? {
        (value as? NSNumber)?.doubleValue
    }
}
