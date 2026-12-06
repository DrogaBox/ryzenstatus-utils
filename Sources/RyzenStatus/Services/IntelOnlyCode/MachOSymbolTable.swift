// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// A minimal, read-only reader for the symbol table of the x86_64 image in a
/// Mach-O file, thin or universal. The files come from other apps, so every
/// offset and count is checked against the buffer before it is used: a
/// truncated or hostile file gives `nil`, never a crash.
enum MachOSymbolTable {
    static let cpuTypeX86_64: UInt32 = 0x0100_0007

    static let thinMagic64: UInt32 = 0xFEED_FACF   // MH_MAGIC_64, read little-endian
    static let fatMagic: UInt32 = 0xCAFE_BABE      // FAT_MAGIC, read big-endian
    static let fatMagic64: UInt32 = 0xCAFE_BABF    // FAT_MAGIC_64, read big-endian

    private static let loadCommandSymtab: UInt32 = 0x2
    private static let header64Size = 32
    private static let nlist64Size = 16
    /// Java class files share the universal magic; their version field reads
    /// as a slice count of 45 or more, far above any real universal binary.
    private static let maxFatSlices: UInt32 = 32

    struct Symbol: Equatable, Sendable {
        let name: String
        /// Defined in this image (a section, absolute or common symbol), as
        /// opposed to imported from another one.
        let isDefined: Bool
    }

    /// True when the first four bytes are a 64-bit Mach-O or universal header.
    static func hasMachOMagic(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let little = le32(bytes, 0), let big = be32(bytes, 0) else { return false }
        return little == thinMagic64 || big == fatMagic || big == fatMagic64
    }

    /// The byte range of the x86_64 image: the whole buffer for a thin file,
    /// the matching slice for a universal one, `nil` when there is none.
    static func x86_64Image(in bytes: UnsafeRawBufferPointer) -> Range<Int>? {
        guard let little = le32(bytes, 0), let big = be32(bytes, 0) else { return nil }
        if little == thinMagic64 {
            return isX86_64Header(bytes, at: 0) ? 0..<bytes.count : nil
        }
        guard big == fatMagic || big == fatMagic64, let count = be32(bytes, 4),
              count > 0, count <= maxFatSlices else { return nil }
        let is64 = big == fatMagic64
        let entrySize = is64 ? 32 : 20
        for index in 0..<Int(count) {
            let entry = 8 + index * entrySize
            guard let cpuType = be32(bytes, entry) else { return nil }
            guard cpuType == cpuTypeX86_64 else { continue }
            let offset: UInt64
            let size: UInt64
            if is64 {
                guard let o = be64(bytes, entry + 8), let s = be64(bytes, entry + 16) else { return nil }
                offset = o
                size = s
            } else {
                guard let o = be32(bytes, entry + 8), let s = be32(bytes, entry + 12) else { return nil }
                offset = UInt64(o)
                size = UInt64(s)
            }
            guard offset <= UInt64(bytes.count), size <= UInt64(bytes.count) - offset else { return nil }
            let start = Int(offset)
            guard isX86_64Header(bytes, at: start) else { return nil }
            return start..<(start + Int(size))
        }
        return nil
    }

    /// The string table of the x86_64 image, for a cheap byte search before
    /// any symbol is decoded. `nil` without an x86_64 image or a symbol table.
    static func x86_64StringTable(in bytes: UnsafeRawBufferPointer) -> Range<Int>? {
        guard let image = x86_64Image(in: bytes), let table = symtab(bytes, image: image) else { return nil }
        return table.strings
    }

    /// The x86_64 image's symbols whose name passes `include`. Debugging
    /// (stab) entries are skipped. `nil` without an x86_64 image or with a
    /// symbol table that does not fit the file.
    static func x86_64Symbols(in bytes: UnsafeRawBufferPointer,
                              where include: (String) -> Bool) -> [Symbol]? {
        guard let image = x86_64Image(in: bytes), let table = symtab(bytes, image: image) else { return nil }
        var symbols: [Symbol] = []
        for index in 0..<table.count {
            let entry = table.symbols + index * nlist64Size
            guard let strx = le32(bytes, entry), let type = byte(bytes, entry + 4),
                  let value = le64(bytes, entry + 8) else { return nil }
            if type & 0xE0 != 0 { continue }                       // N_STAB
            guard strx > 0, Int(strx) < table.strings.count else { continue }
            let name = cString(bytes, from: table.strings.lowerBound + Int(strx), end: table.strings.upperBound)
            guard !name.isEmpty, include(name) else { continue }
            // N_UNDF with a value is a common symbol, which this image defines.
            let undefined = type & 0x0E == 0 && value == 0
            symbols.append(Symbol(name: name, isDefined: !undefined))
        }
        return symbols
    }

    // MARK: - Internals

    private struct Symtab {
        let symbols: Int
        let count: Int
        let strings: Range<Int>
    }

    private static func isX86_64Header(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        le32(bytes, offset) == thinMagic64 && le32(bytes, offset + 4) == cpuTypeX86_64
    }

    private static func symtab(_ bytes: UnsafeRawBufferPointer, image: Range<Int>) -> Symtab? {
        let base = image.lowerBound
        guard let commandCount = le32(bytes, base + 16), let commandsSize = le32(bytes, base + 20) else { return nil }
        let commandsEnd = base + header64Size + Int(commandsSize)
        guard commandsEnd <= image.upperBound else { return nil }
        var cursor = base + header64Size
        for _ in 0..<commandCount {
            guard let command = le32(bytes, cursor), let size = le32(bytes, cursor + 4),
                  size >= 8, cursor + Int(size) <= commandsEnd else { return nil }
            if command == loadCommandSymtab {
                guard size >= 24,
                      let symbolOffset = le32(bytes, cursor + 8), let symbolCount = le32(bytes, cursor + 12),
                      let stringOffset = le32(bytes, cursor + 16), let stringSize = le32(bytes, cursor + 20)
                else { return nil }
                let imageSize = image.count
                let symbolsEnd = Int(symbolOffset) + Int(symbolCount) * nlist64Size
                let stringsEnd = Int(stringOffset) + Int(stringSize)
                guard symbolsEnd <= imageSize, stringsEnd <= imageSize else { return nil }
                return Symtab(symbols: base + Int(symbolOffset), count: Int(symbolCount),
                              strings: (base + Int(stringOffset))..<(base + stringsEnd))
            }
            cursor += Int(size)
        }
        return nil
    }

    private static func cString(_ bytes: UnsafeRawBufferPointer, from start: Int, end: Int) -> String {
        var stop = start
        while stop < end, bytes[stop] != 0 { stop += 1 }
        return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[start..<stop]), as: UTF8.self)
    }

    private static func byte(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt8? {
        offset >= 0 && offset < bytes.count ? bytes[offset] : nil
    }

    private static func le32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset <= bytes.count - 4 else { return nil }
        return UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func be32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt32? {
        guard offset >= 0, offset <= bytes.count - 4 else { return nil }
        return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func le64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64? {
        guard offset >= 0, offset <= bytes.count - 8 else { return nil }
        return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    private static func be64(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> UInt64? {
        guard offset >= 0, offset <= bytes.count - 8 else { return nil }
        return UInt64(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }
}
