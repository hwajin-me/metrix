// QRPayload.swift (this fork's overlay)
//
// The bytes of a QR code. A sign-in code is binary, and neither Vision nor
// AVFoundation hands those out: they give a string, which is nil here, or the
// code's data words, which this reads (ISO/IEC 18004, section 7.4).

import Foundation

public nonisolated enum QRPayload {
    /// - Parameters:
    ///   - codewords: The error-corrected data words.
    ///   - version: The code's version, 1 to 40.
    /// - Returns: Nil for a code that uses kanji or is damaged.
    public static func bytes(codewords: Data, version: Int) -> Data? {
        guard (1...40).contains(version) else { return nil }
        var bits = Bits(data: codewords)
        let size = version < 10 ? 0 : version < 27 ? 1 : 2
        var result = Data()
        while bits.left >= 4, let mode = bits.read(4) {
            switch mode {
            case 0: // terminator
                return result.isEmpty ? nil : result
            case 1: // digits, three to ten bits
                guard var count = bits.read([10, 12, 14][size]) else { return nil }
                while count > 0 {
                    let digits = min(count, 3)
                    guard let value = bits.read([0, 4, 7, 10][digits]), value < [1, 10, 100, 1000][digits] else { return nil }
                    let text = String(value)
                    result.append(Data((String(repeating: "0", count: digits - text.count) + text).utf8))
                    count -= digits
                }
            case 2: // capitals and digits, two to eleven bits
                let table = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ $%*+-./:".utf8)
                guard var count = bits.read([9, 11, 13][size]) else { return nil }
                while count > 0 {
                    if count == 1 {
                        guard let value = bits.read(6), value < 45 else { return nil }
                        result.append(table[value])
                        count = 0
                    } else {
                        guard let value = bits.read(11), value < 45 * 45 else { return nil }
                        result.append(contentsOf: [table[value / 45], table[value % 45]])
                        count -= 2
                    }
                }
            case 4: // bytes
                guard let count = bits.read(size == 0 ? 8 : 16), bits.left >= count * 8 else { return nil }
                for _ in 0..<count { result.append(UInt8(bits.read(8) ?? 0)) }
            case 7: // the character set that follows; bytes stay bytes
                guard let first = bits.read(8) else { return nil }
                let more = first & 0x80 == 0 ? 0 : first & 0x40 == 0 ? 8 : 16
                guard more == 0 || bits.read(more) != nil else { return nil }
            default:
                return nil
            }
        }
        return result.isEmpty ? nil : result
    }

    private struct Bits {
        let data: [UInt8]
        var position = 0

        init(data: Data) { self.data = Array(data) }

        var left: Int { data.count * 8 - position }

        mutating func read(_ count: Int) -> Int? {
            guard count <= left else { return nil }
            var value = 0
            for _ in 0..<count {
                value = value << 1 | Int(data[position / 8] >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }
    }
}
