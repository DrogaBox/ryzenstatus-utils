// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 RyzenStatus

import Foundation

/// How a read-only system check came out. Ordered so the worst finding of a
/// section is its `max()`. `info` is for facts with no verdict (a choice the
/// user made, a key set that only matters on another macOS version).
enum SystemCheckLevel: Int, Comparable, Sendable {
    case info
    case good
    case check
    case problem

    static func < (lhs: SystemCheckLevel, rhs: SystemCheckLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Small readers for IORegistry property values as `ioreg -a` and
/// `IORegistryEntryCreateCFProperties` both hand them over: numbers arrive as
/// NSNumber or as little-endian data, names as String or NUL-terminated data.
enum RegistryValue {
    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber:
            return number.intValue
        case let data as Data:
            guard !data.isEmpty else { return nil }
            var result: UInt64 = 0
            for (index, byte) in data.prefix(8).enumerated() {
                result |= UInt64(byte) << (8 * UInt64(index))
            }
            return Int(truncatingIfNeeded: result)
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("0x") { return Int(trimmed.dropFirst(2), radix: 16) }
            return Int(trimmed)
        default:
            return nil
        }
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let data as Data:
            let bytes = data.prefix { $0 != 0 }
            guard let text = String(data: bytes, encoding: .utf8) else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }

    static func children(_ node: [String: Any]) -> [[String: Any]] {
        node["IORegistryEntryChildren"] as? [[String: Any]] ?? []
    }
}
