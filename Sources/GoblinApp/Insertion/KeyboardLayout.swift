import AppKit
@preconcurrency import Carbon

enum KeyboardLayout {
    /// Resolve the key that produces V with Command held, including Dvorak-QWERTY Command layouts.
    static func pasteKeyCode() -> CGKeyCode? { keyCode(producing: "v", modifiers: UInt32(cmdKey >> 8)) }

    /// The key that types `character` in the current layout with `modifiers` (Carbon modifier bits shifted right 8).
    static func keyCode(producing character: String, modifiers: UInt32 = 0) -> CGKeyCode? {
        withLayout { layout in
            (0..<128).first { code in
                translate(code, modifiers: modifiers, layout: layout)?.lowercased() == character
            }
        }
    }

    static func keyLabel(for code: UInt16) -> String? {
        withLayout { translate(code, modifiers: 0, layout: $0) }
    }

    private static func withLayout<T>(_ read: (UnsafePointer<UCKeyboardLayout>) -> T?) -> T? {
        let source = TISCopyCurrentKeyboardLayoutInputSource().takeRetainedValue()
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data), CFDataGetLength(data) > 0 else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        return withExtendedLifetime(source) { read(layout) }
    }

    private static func translate(_ code: UInt16, modifiers: UInt32, layout: UnsafePointer<UCKeyboardLayout>) -> String? {
        var deadKeyState: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let result = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDown), modifiers,
                                    UInt32(LMGetKbdType()), OptionBits(1 << kUCKeyTranslateNoDeadKeysBit), &deadKeyState,
                                    characters.count, &length, &characters)
        guard result == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }
}
