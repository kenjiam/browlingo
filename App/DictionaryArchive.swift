import Foundation

enum DictionaryImportError: LocalizedError {
    case invalidArchive, limitsExceeded, unsupportedArchive, missingFiles, unsupportedVersion, invalidData, emptyDictionary

    var errorDescription: String? {
        switch self {
        case .invalidArchive: "The ZIP is damaged or has invalid entries."
        case .limitsExceeded: "This dictionary exceeds the import size limits."
        case .unsupportedArchive: "This ZIP uses an unsupported format or compression method."
        case .missingFiles: "The ZIP must contain index.json and at least one term bank at its root."
        case .unsupportedVersion: "Only Yomitan dictionary format 3 is supported."
        case .invalidData: "The dictionary contains invalid metadata or a malformed term bank."
        case .emptyDictionary: "No text definitions were found in this dictionary."
        }
    }
}

struct DictionaryArchive {
    private let archive: BoundedZIP
    let banks: [String]

    init(url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size <= 256 * 1_024 * 1_024 else { throw DictionaryImportError.limitsExceeded }
        try file.seek(toOffset: 0)
        let data = try file.read(upToCount: Int(size) + 1) ?? Data()
        guard data.count == size else { throw DictionaryImportError.invalidArchive }
        try self.init(bytes: data)
    }

    init(bytes: Data) throws {
        let archive = try BoundedZIP(bytes: bytes, expandedLimit: 384 * 1_024 * 1_024, entryLimit: 1_025) { name in
            if name == "index.json" { return 1_024 * 1_024 }
            return Self.bankNumber(name) == nil ? nil : 32 * 1_024 * 1_024
        }
        let banks = archive.names.compactMap { name in Self.bankNumber(name).map { (name, $0) } }
        guard archive.contains("index.json"), !banks.isEmpty else { throw DictionaryImportError.missingFiles }
        self.banks = banks.sorted { $0.1 < $1.1 }.map { $0.0 }
        self.archive = archive
    }

    func read(_ name: String) throws -> Data { try archive.read(name) }

    private static func bankNumber(_ name: String) -> Int? {
        guard name.hasPrefix("term_bank_"), name.hasSuffix(".json") else { return nil }
        let digits = name.dropFirst(10).dropLast(5)
        guard digits.first != "0", digits.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = Int(digits), number > 0 else { return nil }
        return number
    }
}

struct BoundedZIP {
    private struct Entry {
        let flags: Int
        let method: Int
        let crc: UInt32
        let compressed: Int
        let expanded: Int
        let offset: Int
        let exceedsReadLimit: Bool
    }

    private let bytes: Data
    private let directoryOffset: Int
    private let entries: [String: Entry]

    var names: [String] { Array(entries.keys) }
    func contains(_ name: String) -> Bool { entries[name] != nil }
    func expandedSize(of name: String) -> Int? { entries[name]?.expanded }

    init(bytes input: Data, expandedLimit: Int, entryLimit: Int,
         retainOversizeMember: (String) -> Bool = { _ in false },
         limitForMember: (String) throws -> Int?) throws {
        guard input.count <= 256 * 1_024 * 1_024 else { throw DictionaryImportError.limitsExceeded }
        let bytes = input.startIndex == 0 ? input : input.subdata(in: input.startIndex..<input.endIndex)
        guard bytes.count >= 22, let end = stride(
            from: bytes.count - 22,
            through: max(0, bytes.count - 22 - 65_535),
            by: -1
        ).first(where: { bytes.u32($0) == 0x06054b50 && $0 + 22 + bytes.u16($0 + 20) == bytes.count }) else {
            throw DictionaryImportError.invalidArchive
        }

        let count = bytes.u16(end + 10)
        let directorySize = Int(bytes.u32(end + 12))
        let start = Int(bytes.u32(end + 16))
        guard bytes.u16(end + 4) == 0, bytes.u16(end + 6) == 0,
              bytes.u16(end + 8) == count, count != 65_535,
              directorySize != Int(UInt32.max), start != Int(UInt32.max) else {
            throw DictionaryImportError.unsupportedArchive
        }
        guard start + directorySize == end else { throw DictionaryImportError.invalidArchive }
        guard count <= 30_000 else { throw DictionaryImportError.limitsExceeded }

        var entries: [String: Entry] = [:]
        var total = 0
        var cursor = start
        for _ in 0..<count {
            guard cursor + 46 <= end, bytes.u32(cursor) == 0x02014b50 else {
                throw DictionaryImportError.invalidArchive
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + bytes.u16(cursor + 28)
            let next = nameEnd + bytes.u16(cursor + 30) + bytes.u16(cursor + 32)
            guard next <= end else { throw DictionaryImportError.invalidArchive }

            let name = String(bytes: bytes[nameStart..<nameEnd], encoding: .utf8)
            if let name, let limit = try limitForMember(name) {
                let compressed = Int(bytes.u32(cursor + 20))
                let expanded = Int(bytes.u32(cursor + 24))
                let optional = retainOversizeMember(name)
                let entry = Entry(
                    flags: bytes.u16(cursor + 8), method: bytes.u16(cursor + 10),
                    crc: bytes.u32(cursor + 16), compressed: compressed,
                    expanded: expanded, offset: Int(bytes.u32(cursor + 42)),
                    exceedsReadLimit: expanded > limit || (optional && compressed > limit)
                )
                // Allow DEFLATE option bits, data descriptors and UTF-8 names.
                guard bytes.u16(cursor + 34) == 0, entry.flags & ~0x080e == 0,
                      entry.method == 0 || entry.method == 8,
                      entry.compressed != Int(UInt32.max), entry.expanded != Int(UInt32.max),
                      entry.offset != Int(UInt32.max) else { throw DictionaryImportError.unsupportedArchive }
                let kind = (bytes.u32(cursor + 38) >> 16) & 0xf000
                guard entries[name] == nil, kind == 0 || kind == 0x8000 else {
                    throw DictionaryImportError.invalidArchive
                }
                total += entry.expanded
                // Optional entries still count toward the archive limits and can be identified without reading them.
                guard (!entry.exceedsReadLimit || optional), total <= expandedLimit, entries.count < entryLimit else {
                    throw DictionaryImportError.limitsExceeded
                }
                entries[name] = entry
            }
            cursor = next
        }

        guard cursor == end else { throw DictionaryImportError.invalidArchive }
        self.bytes = bytes
        directoryOffset = start
        self.entries = entries
    }

    func read(_ name: String, limit: Int = Int.max) throws -> Data {
        guard let entry = entries[name] else { throw DictionaryImportError.missingFiles }
        guard !entry.exceedsReadLimit, entry.expanded <= limit else { throw DictionaryImportError.limitsExceeded }
        let offset = entry.offset
        guard offset + 30 <= directoryOffset, bytes.u32(offset) == 0x04034b50,
              bytes.u16(offset + 6) == entry.flags, bytes.u16(offset + 8) == entry.method else {
            throw DictionaryImportError.invalidArchive
        }
        let nameStart = offset + 30
        let nameEnd = nameStart + bytes.u16(offset + 26)
        let start = nameEnd + bytes.u16(offset + 28)
        guard start + entry.compressed <= directoryOffset,
              bytes[nameStart..<nameEnd].elementsEqual(name.utf8) else {
            throw DictionaryImportError.invalidArchive
        }
        if entry.flags & 8 == 0 {
            guard bytes.u32(offset + 14) == entry.crc, bytes.u32(offset + 18) == entry.compressed,
                  bytes.u32(offset + 22) == entry.expanded else { throw DictionaryImportError.invalidArchive }
        }

        let output: Data
        if entry.method == 0 {
            guard entry.compressed == entry.expanded else { throw DictionaryImportError.invalidArchive }
            output = bytes.subdata(in: start..<(start + entry.compressed))
        } else {
            var expanded = Data(count: entry.expanded)
            let success = expanded.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                bytes.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                    BLInflate(source.baseAddress?.advanced(by: start), UInt32(entry.compressed),
                              destination.baseAddress, UInt32(entry.expanded))
                }
            }
            guard success else { throw DictionaryImportError.invalidArchive }
            output = expanded
        }
        let checksum = output.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            BLCRC32(buffer.baseAddress, UInt32(buffer.count))
        }
        guard checksum == entry.crc else { throw DictionaryImportError.invalidArchive }
        return output
    }
}

private extension Data {
    func u16(_ index: Int) -> Int {
        Int(self[index]) | (Int(self[index + 1]) << 8)
    }

    func u32(_ index: Int) -> UInt32 {
        UInt32(u16(index)) | (UInt32(u16(index + 2)) << 16)
    }
}
