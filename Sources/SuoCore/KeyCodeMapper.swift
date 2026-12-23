import Foundation

public enum KeyStrokeSpec: Equatable {
    case virtualKey(code: UInt16, shift: Bool)
    case unicode([UInt16])
}

/// Maps arbitrary password characters to macOS US-ANSI virtual keycodes (`CGKeyCode`) with Unicode fallback.
public enum KeyCodeMapper {
    public static let kVK_Return: UInt16 = 0x24
    public static let kVK_Delete: UInt16 = 0x33
    public static let kVK_Shift: UInt16 = 0x38
    public static let kVK_ANSI_A: UInt16 = 0x00
    public static let kVK_ANSI_Q: UInt16 = 0x0C

    private static let unshiftedMap: [Character: UInt16] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07,
        "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10,
        "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17, "=": 0x18,
        "9": 0x19, "7": 0x1A, "-": 0x1B, "8": 0x1C, "0": 0x1D, "]": 0x1E, "o": 0x1F, "u": 0x20,
        "[": 0x21, "i": 0x22, "p": 0x23, "l": 0x25, "j": 0x26, "'": 0x27, "k": 0x28, ";": 0x29,
        "\\": 0x2A, ",": 0x2B, "/": 0x2C, "n": 0x2D, "m": 0x2E, ".": 0x2F, " ": 0x31, "`": 0x32
    ]

    private static let shiftedMap: [Character: UInt16] = [
        "A": 0x00, "S": 0x01, "D": 0x02, "F": 0x03, "H": 0x04, "G": 0x05, "Z": 0x06, "X": 0x07,
        "C": 0x08, "V": 0x09, "B": 0x0B, "Q": 0x0C, "W": 0x0D, "E": 0x0E, "R": 0x0F, "Y": 0x10,
        "T": 0x11, "!": 0x12, "@": 0x13, "#": 0x14, "$": 0x15, "^": 0x16, "%": 0x17, "+": 0x18,
        "(": 0x19, "&": 0x1A, "_": 0x1B, "*": 0x1C, ")": 0x1D, "}": 0x1E, "O": 0x1F, "U": 0x20,
        "{": 0x21, "I": 0x22, "P": 0x23, "L": 0x25, "J": 0x26, "\"": 0x27, "K": 0x28, ":": 0x29,
        "|": 0x2A, "<": 0x2B, "?": 0x2C, "N": 0x2D, "M": 0x2E, ">": 0x2F, "~": 0x32
    ]

    public static func map(_ character: Character) -> KeyStrokeSpec {
        if let code = unshiftedMap[character] {
            return .virtualKey(code: code, shift: false)
        }
        if let code = shiftedMap[character] {
            return .virtualKey(code: code, shift: true)
        }
        return .unicode(Array(String(character).utf16))
    }

    public static func mapPassword(_ password: String) -> [KeyStrokeSpec] {
        password.map { map($0) }
    }
}
