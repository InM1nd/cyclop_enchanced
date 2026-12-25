import Carbon.HIToolbox
import CoreGraphics

/// Remote input from the Windows viewer, in terms macOS posts.
public enum DeskBeamInputMap {
    /// W3C `KeyboardEvent.code` — the physical key, whatever the layout —
    /// to the Mac virtual key in the same place on an ANSI keyboard.
    public static func keyCode(forDOMCode code: String) -> CGKeyCode? {
        keyCodes[code].map { CGKeyCode($0) }
    }

    /// Normalized viewer coordinates to a global point inside `bounds`,
    /// clamped so a stray value never lands the pointer on another screen.
    public static func point(x: Double, y: Double, in bounds: CGRect) -> CGPoint {
        func clamp(_ v: Double) -> Double { v.isFinite ? min(max(v, 0), 1) : 0.5 }
        // One point short of the far edge: maxX itself belongs to the next display.
        return CGPoint(
            x: bounds.minX + min(clamp(x) * bounds.width, max(bounds.width - 1, 0)),
            y: bounds.minY + min(clamp(y) * bounds.height, max(bounds.height - 1, 0))
        )
    }

    /// The other way, for Open PC: a key pressed here to the key the PC should
    /// see. By position, except the modifiers: Command does what Control
    /// does on a PC, so copy is still ⌘C; Control becomes the Windows key.
    ///
    /// `isISO`: on an ISO Mac keyboard the codes of the key left of 1 and
    /// the one beside the left Shift are swapped against their position.
    public static func pcCode(forKeyCode key: CGKeyCode, isISO: Bool) -> String? {
        switch Int(key) {
        case kVK_Command: return "ControlLeft"
        case kVK_RightCommand: return "ControlRight"
        case kVK_Control: return "MetaLeft"
        case kVK_RightControl: return "MetaRight"
        case kVK_ISO_Section where isISO: return "Backquote"
        case kVK_ANSI_Grave where isISO: return "IntlBackslash"
        default: return domCodes[Int(key)]
        }
    }

    private static let domCodes = Dictionary(keyCodes.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })

    private static let keyCodes: [String: Int] = {
        var map: [String: Int] = [
            "KeyA": kVK_ANSI_A, "KeyB": kVK_ANSI_B, "KeyC": kVK_ANSI_C, "KeyD": kVK_ANSI_D,
            "KeyE": kVK_ANSI_E, "KeyF": kVK_ANSI_F, "KeyG": kVK_ANSI_G, "KeyH": kVK_ANSI_H,
            "KeyI": kVK_ANSI_I, "KeyJ": kVK_ANSI_J, "KeyK": kVK_ANSI_K, "KeyL": kVK_ANSI_L,
            "KeyM": kVK_ANSI_M, "KeyN": kVK_ANSI_N, "KeyO": kVK_ANSI_O, "KeyP": kVK_ANSI_P,
            "KeyQ": kVK_ANSI_Q, "KeyR": kVK_ANSI_R, "KeyS": kVK_ANSI_S, "KeyT": kVK_ANSI_T,
            "KeyU": kVK_ANSI_U, "KeyV": kVK_ANSI_V, "KeyW": kVK_ANSI_W, "KeyX": kVK_ANSI_X,
            "KeyY": kVK_ANSI_Y, "KeyZ": kVK_ANSI_Z,
            "Digit0": kVK_ANSI_0, "Digit1": kVK_ANSI_1, "Digit2": kVK_ANSI_2, "Digit3": kVK_ANSI_3,
            "Digit4": kVK_ANSI_4, "Digit5": kVK_ANSI_5, "Digit6": kVK_ANSI_6, "Digit7": kVK_ANSI_7,
            "Digit8": kVK_ANSI_8, "Digit9": kVK_ANSI_9,
            "Enter": kVK_Return, "Tab": kVK_Tab, "Space": kVK_Space, "Escape": kVK_Escape,
            // The Mac "delete" key is Backspace; forward delete is Delete.
            "Backspace": kVK_Delete, "Delete": kVK_ForwardDelete,
            "Home": kVK_Home, "End": kVK_End, "PageUp": kVK_PageUp, "PageDown": kVK_PageDown,
            "ArrowUp": kVK_UpArrow, "ArrowDown": kVK_DownArrow, "ArrowLeft": kVK_LeftArrow, "ArrowRight": kVK_RightArrow,
            "Minus": kVK_ANSI_Minus, "Equal": kVK_ANSI_Equal,
            "BracketLeft": kVK_ANSI_LeftBracket, "BracketRight": kVK_ANSI_RightBracket,
            "Backslash": kVK_ANSI_Backslash, "Semicolon": kVK_ANSI_Semicolon, "Quote": kVK_ANSI_Quote,
            "Backquote": kVK_ANSI_Grave, "Comma": kVK_ANSI_Comma, "Period": kVK_ANSI_Period, "Slash": kVK_ANSI_Slash,
            "IntlBackslash": kVK_ISO_Section,
            "F1": kVK_F1, "F2": kVK_F2, "F3": kVK_F3, "F4": kVK_F4, "F5": kVK_F5, "F6": kVK_F6,
            "F7": kVK_F7, "F8": kVK_F8, "F9": kVK_F9, "F10": kVK_F10, "F11": kVK_F11, "F12": kVK_F12,
            "ShiftLeft": kVK_Shift, "ShiftRight": kVK_RightShift,
            "ControlLeft": kVK_Control, "ControlRight": kVK_RightControl,
            "AltLeft": kVK_Option, "AltRight": kVK_RightOption,
            "MetaLeft": kVK_Command, "MetaRight": kVK_RightCommand,
            "CapsLock": kVK_CapsLock,
            "NumpadDecimal": kVK_ANSI_KeypadDecimal, "NumpadMultiply": kVK_ANSI_KeypadMultiply,
            "NumpadAdd": kVK_ANSI_KeypadPlus, "NumpadDivide": kVK_ANSI_KeypadDivide,
            "NumpadSubtract": kVK_ANSI_KeypadMinus, "NumpadEnter": kVK_ANSI_KeypadEnter,
            "NumpadEqual": kVK_ANSI_KeypadEquals, "NumLock": kVK_ANSI_KeypadClear,
        ]
        let keypad = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4,
                      kVK_ANSI_Keypad5, kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9]
        for (digit, key) in keypad.enumerated() { map["Numpad\(digit)"] = key }
        return map
    }()
}
