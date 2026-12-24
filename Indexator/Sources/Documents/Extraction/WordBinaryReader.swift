// SPDX-License-Identifier: GPL-3.0-or-later
//
// Text of old Word files (.doc, Word 97-2003): a minimal reader of the OLE compound
// file container and of the document's piece table. No formatting, no Word 6/95.

import Foundation

enum WordBinaryReader {
    enum ReadError: Error, Equatable { case notWord, encrypted, damaged }

    static func text(from data: Data) throws -> String {
        let file = try CompoundFile([UInt8](data))
        guard let doc = file.stream("WordDocument"), doc.count > 0x1AA, u16(doc, 0) == 0xA5EC else { throw ReadError.notWord }
        let flags = u16(doc, 0x0A)
        if flags & 0x0100 != 0 { throw ReadError.encrypted }
        guard u16(doc, 2) >= 0x00C1 else { throw ReadError.notWord }   // older layouts have no piece table here
        guard let table = file.stream(flags & 0x0200 != 0 ? "1Table" : "0Table") else { throw ReadError.damaged }

        var p = Int(u32(doc, 0x01A2))
        let end = p + Int(u32(doc, 0x01A6))
        guard end <= table.count else { throw ReadError.damaged }
        while p < end, table[p] == 1 {               // formatting runs before the piece table
            guard p + 3 <= end else { throw ReadError.damaged }
            p += 3 + Int(u16(table, p + 1))
        }
        guard p + 5 <= end, table[p] == 2 else { throw ReadError.damaged }
        let size = Int(u32(table, p + 1))
        p += 5
        guard size >= 16, p + size <= table.count else { throw ReadError.damaged }
        let pieces = (size - 4) / 12

        var out = String.UnicodeScalarView()
        for i in 0..<pieces {
            let from = Int(u32(table, p + i * 4)), to = Int(u32(table, p + (i + 1) * 4))
            guard to > from else { continue }
            let raw = u32(table, p + (pieces + 1) * 4 + i * 8 + 2)
            let offset = Int(raw & 0x3FFF_FFFF)
            if raw & 0x4000_0000 != 0 {
                let start = offset / 2, stop = min(start + to - from, doc.count)
                guard start < stop else { continue }
                let s = String(data: Data(doc[start..<stop]), encoding: .windowsCP1252)
                    ?? String(decoding: doc[start..<stop].map { $0 < 0x80 ? $0 : 0x20 }, as: UTF8.self)
                out.append(contentsOf: s.unicodeScalars)
            } else {
                let stop = min(offset + (to - from) * 2, doc.count)
                guard offset < stop else { continue }
                var units: [UInt16] = []
                units.reserveCapacity((stop - offset) / 2)
                var q = offset
                while q + 1 < stop { units.append(u16(doc, q)); q += 2 }
                out.append(contentsOf: String(decoding: units, as: UTF16.self).unicodeScalars)
            }
        }
        return clean(out)
    }

    /// Paragraph and cell marks become line breaks and tabs; field codes (HYPERLINK …) go away.
    private static func clean(_ scalars: String.UnicodeScalarView) -> String {
        var result = String.UnicodeScalarView()
        var fields: [Bool] = []       // one per open field: true while inside its code
        for s in scalars {
            switch s.value {
            case 0x13: fields.append(true)
            case 0x14: if !fields.isEmpty { fields[fields.count - 1] = false }
            case 0x15: _ = fields.popLast()
            default:
                if fields.contains(true) { continue }
                switch s.value {
                case 0x0D, 0x0B, 0x0C, 0x0A: result.append("\n")
                case 0x07, 0x09: result.append("\t")
                case 0x1E: result.append("-")
                case 0..<0x20: break
                default: result.append(s)
                }
            }
        }
        return String(result).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    fileprivate static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    fileprivate static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }

    /// OLE compound file: a tiny FAT file system with named streams.
    private struct CompoundFile {
        private let bytes: [UInt8]
        private let sectorSize: Int
        private let miniSize: Int
        private let miniCutoff: Int
        private var fat: [UInt32] = []
        private var miniFat: [UInt32] = []
        private var miniStream: [UInt8] = []
        private var entries: [String: (start: UInt32, size: Int)] = [:]

        init(_ b: [UInt8]) throws {
            guard b.count >= 1024, Array(b[0..<8]) == [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] else { throw ReadError.notWord }
            let shift = Int(u16(b, 30)), miniShift = Int(u16(b, 32))
            guard shift == 9 || shift == 12, miniShift == 6 else { throw ReadError.damaged }
            bytes = b
            sectorSize = 1 << shift
            miniSize = 1 << miniShift
            miniCutoff = Int(u32(b, 56))

            // Sectors that hold the FAT: 109 in the header, the rest in a chain.
            var fatSectors = (0..<109).map { u32(b, 76 + $0 * 4) }
            var next = u32(b, 68), guardCount = 0
            while next < 0xFFFF_FFF0, guardCount < 10_000, let s = Self.sector(next, b, sectorSize) {
                let n = sectorSize / 4
                for i in 0..<(n - 1) { fatSectors.append(u32(b, s + i * 4)) }
                next = u32(b, s + (n - 1) * 4)
                guardCount += 1
            }
            for id in fatSectors where id < 0xFFFF_FFF0 {
                guard let s = Self.sector(id, b, sectorSize) else { throw ReadError.damaged }
                for i in 0..<(sectorSize / 4) { fat.append(u32(b, s + i * 4)) }
            }
            let mini = chain(u32(b, 60))
            miniFat = stride(from: 0, to: mini.count - mini.count % 4, by: 4).map { u32(mini, $0) }

            let directory = chain(u32(b, 48))
            for i in stride(from: 0, to: directory.count - directory.count % 128, by: 128) {
                let length = Int(u16(directory, i + 64)), type = directory[i + 66]
                guard length >= 2, length <= 64 else { continue }
                let units = stride(from: 0, to: length - 2, by: 2).map { u16(directory, i + $0) }
                let start = u32(directory, i + 116), size = Int(u32(directory, i + 120))
                if type == 5 { miniStream = Array(chain(start).prefix(size)) }
                if type == 2 { entries[String(decoding: units, as: UTF16.self)] = (start, size) }
            }
        }

        func stream(_ name: String) -> [UInt8]? {
            guard let e = entries[name] else { return nil }
            if e.size >= miniCutoff { return Array(chain(e.start).prefix(e.size)) }
            var out: [UInt8] = [], id = e.start
            while id < 0xFFFF_FFF0, Int(id) < miniFat.count, out.count < e.size {
                let from = Int(id) * miniSize
                guard from + miniSize <= miniStream.count else { break }
                out += miniStream[from..<(from + miniSize)]
                id = miniFat[Int(id)]
            }
            return Array(out.prefix(e.size))
        }

        private func chain(_ first: UInt32) -> [UInt8] {
            var out: [UInt8] = [], id = first
            while id < 0xFFFF_FFF0, Int(id) < fat.count, out.count <= bytes.count, let s = Self.sector(id, bytes, sectorSize) {
                out += bytes[s..<(s + sectorSize)]
                id = fat[Int(id)]
            }
            return out
        }

        private static func sector(_ id: UInt32, _ b: [UInt8], _ size: Int) -> Int? {
            let start = (Int(id) + 1) * size
            // The last sector of some files is cut short; such a tail is not needed for text.
            return start + size <= b.count ? start : nil
        }
    }
}
