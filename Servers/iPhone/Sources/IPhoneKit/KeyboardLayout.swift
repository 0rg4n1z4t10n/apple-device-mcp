import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Maps characters to the key presses that type them on the Mac's current keyboard layout, so
/// text reaches iPhone Mirroring as ordinary key strokes.
public enum KeyboardLayout {
    public struct Stroke: Equatable {
        public let keyCode: UInt16
        public let flags: CGEventFlags
    }

    public static func currentMap() -> [Character: Stroke] {
        var map = ansiMap()
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return map }
        let layoutData = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var live: [Character: Stroke] = [:]
        // Carbon modifier state for UCKeyTranslate is (EventModifiers >> 8) & 0xFF.
        let states: [(UInt32, CGEventFlags)] = [
            (0, []),
            (UInt32((shiftKey >> 8) & 0xFF), .maskShift),
            (UInt32((optionKey >> 8) & 0xFF), .maskAlternate),
            (UInt32(((shiftKey | optionKey) >> 8) & 0xFF), [.maskShift, .maskAlternate]),
        ]
        layoutData.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
            for code in 0..<128 {
                for (state, flags) in states {
                    var deadKeys: UInt32 = 0
                    var length = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), state,
                                                UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                                &deadKeys, 4, &length, &chars)
                    guard status == noErr, length == 1 else { continue }
                    let s = String(utf16CodeUnits: chars, count: length)
                    guard let ch = s.first, s.count == 1,
                          let scalar = ch.unicodeScalars.first, scalar.value >= 0x20, scalar.value != 0x7F
                    else { continue }
                    // Keep the simplest stroke for each character.
                    if live[ch] == nil { live[ch] = Stroke(keyCode: UInt16(code), flags: flags) }
                }
            }
        }
        if !live.isEmpty { map = live }
        return map
    }

    static func ansiMap() -> [Character: Stroke] {
        var map: [Character: Stroke] = [:]
        for (c, k) in ANSIKeyMap.unshifted { map[c] = Stroke(keyCode: k, flags: []) }
        for (c, base) in ANSIKeyMap.shifted {
            if let k = ANSIKeyMap.unshifted[base] { map[c] = Stroke(keyCode: k, flags: .maskShift) }
        }
        for c in "abcdefghijklmnopqrstuvwxyz" {
            if let k = ANSIKeyMap.unshifted[c], let up = c.uppercased().first { map[up] = Stroke(keyCode: k, flags: .maskShift) }
        }
        return map
    }
}
