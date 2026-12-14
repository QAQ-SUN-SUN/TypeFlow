import Foundation

/// Zero-copy read-only `mmap` reader for TypeFlow iOS binary dictionaries:
/// - `typeflow_dict.bin` (Magic `"TFDICT01"`, Little-Endian)
/// - `typeflow_bigram.bin` (Magic `"TFBIGM01"`, Little-Endian)
///
/// Backed by `Data(contentsOf:options:.mappedIfSafe)` so the OS kernel pages
/// clean read-only pages in and out on demand with near-zero Dirty Memory.
public final class BinaryDictStore {
    public struct ExactMatch {
        public let word: String
        public let weightLog: UInt16
    }

    public struct EnglishEntry {
        public let display: String
        public let priority: UInt8
        public let weightLog: UInt16
    }

    public struct SingleSyllableInfo {
        public let syllable: String
        public let entryCount: Int
        public let maxWeightLog: UInt16
    }

    public struct T9WordBucket {
        public let compactPinyin: String
        public let entries: [ExactMatch]
    }

    public struct Metadata {
        public let exactKeyCount: Int
        public let exactEntryCount: Int
        public let abbrKeyCount: Int
        public let abbrEntryCount: Int
        public let t9KeyCount: Int
        public let enKeyCount: Int
        public let singleSyllableCount: Int
        public let bigramCount: Int
        public let dictByteSize: Int
        public let bigramByteSize: Int
    }

    private let dictData: Data
    private let bigramData: Data?

    // Parsed TFDICT01 section descriptors
    private let exactIndexOffset: Int
    private let exactIndexCount: Int
    private let exactKeyPoolOffset: Int
    private let exactKeyPoolSize: Int

    private let exactEntriesOffset: Int
    private let exactEntriesCount: Int
    private let wordPoolOffset: Int
    private let wordPoolSize: Int

    private let abbrIndexOffset: Int
    private let abbrIndexCount: Int
    private let abbrKeyPoolOffset: Int
    private let abbrKeyPoolSize: Int

    private let abbrEntriesOffset: Int
    private let abbrEntriesCount: Int

    private let t9IndexOffset: Int
    private let t9IndexCount: Int
    private let t9KeyPoolOffset: Int
    private let t9KeyPoolSize: Int

    private let t9RefsOffset: Int
    private let t9RefsCount: Int

    private let enIndexOffset: Int
    private let enIndexCount: Int
    private let enKeyPoolOffset: Int
    private let enKeyPoolSize: Int

    private let enEntriesOffset: Int
    private let enEntriesCount: Int
    private let enDisplayPoolOffset: Int
    private let enDisplayPoolSize: Int

    private let singleSylRefsOffset: Int
    private let singleSylRefsCount: Int

    // Parsed TFBIGM01 descriptor
    private let bigramCount: Int

    public var metadata: Metadata {
        Metadata(
            exactKeyCount: exactIndexCount,
            exactEntryCount: exactEntriesCount,
            abbrKeyCount: abbrIndexCount,
            abbrEntryCount: abbrEntriesCount,
            t9KeyCount: t9IndexCount,
            enKeyCount: enIndexCount,
            singleSyllableCount: singleSylRefsCount,
            bigramCount: bigramCount,
            dictByteSize: dictData.count,
            bigramByteSize: bigramData?.count ?? 0
        )
    }

    public var hasBigram: Bool {
        bigramData != nil && bigramCount > 0
    }

    // MARK: - Initialization

    public init?(directory: URL? = nil) {
        let dictURL: URL?
        let bigramURL: URL?
        if let dir = directory {
            dictURL = dir.appendingPathComponent("typeflow_dict.bin")
            bigramURL = dir.appendingPathComponent("typeflow_bigram.bin")
        } else {
            dictURL = Self.locateResourceURL(name: "typeflow_dict", ext: "bin")
            bigramURL = Self.locateResourceURL(name: "typeflow_bigram", ext: "bin")
        }

        guard let dictURL,
              let mappedDict = try? Data(contentsOf: dictURL, options: .mappedIfSafe),
              mappedDict.count >= 144 else {
            return nil
        }

        // Validate TFDICT01 magic & header
        var ok = false
        var exIdxOff = 0, exIdxCnt = 0, exKeyOff = 0, exKeySize = 0
        var exEntOff = 0, exEntCnt = 0, wPoolOff = 0, wPoolSize = 0
        var abIdxOff = 0, abIdxCnt = 0, abKeyOff = 0, abKeySize = 0
        var abEntOff = 0, abEntCnt = 0
        var t9IdxOff = 0, t9IdxCnt = 0, t9KeyOff = 0, t9KeySize = 0
        var t9RefOff = 0, t9RefCnt = 0
        var enIdxOff = 0, enIdxCnt = 0, enKeyOff = 0, enKeySize = 0
        var enEntOff = 0, enEntCnt = 0, enDispOff = 0, enDispSize = 0
        var sylRefOff = 0, sylRefCnt = 0

        mappedDict.withUnsafeBytes { buf in
            let magic: [UInt8] = [0x54, 0x46, 0x44, 0x49, 0x43, 0x54, 0x30, 0x31] // "TFDICT01"
            for i in 0..<8 {
                if buf[i] != magic[i] { return }
            }
            let version = Self.readUInt32LE(buf, at: 8)
            guard version == 1 else { return }

            exIdxOff  = Int(Self.readUInt32LE(buf, at: 16))
            exIdxCnt  = Int(Self.readUInt32LE(buf, at: 20))
            exKeyOff  = Int(Self.readUInt32LE(buf, at: 24))
            exKeySize = Int(Self.readUInt32LE(buf, at: 28))

            exEntOff  = Int(Self.readUInt32LE(buf, at: 32))
            exEntCnt  = Int(Self.readUInt32LE(buf, at: 36))
            wPoolOff  = Int(Self.readUInt32LE(buf, at: 40))
            wPoolSize = Int(Self.readUInt32LE(buf, at: 44))

            abIdxOff  = Int(Self.readUInt32LE(buf, at: 48))
            abIdxCnt  = Int(Self.readUInt32LE(buf, at: 52))
            abKeyOff  = Int(Self.readUInt32LE(buf, at: 56))
            abKeySize = Int(Self.readUInt32LE(buf, at: 60))

            abEntOff  = Int(Self.readUInt32LE(buf, at: 64))
            abEntCnt  = Int(Self.readUInt32LE(buf, at: 68))

            t9IdxOff  = Int(Self.readUInt32LE(buf, at: 72))
            t9IdxCnt  = Int(Self.readUInt32LE(buf, at: 76))
            t9KeyOff  = Int(Self.readUInt32LE(buf, at: 80))
            t9KeySize = Int(Self.readUInt32LE(buf, at: 84))

            t9RefOff  = Int(Self.readUInt32LE(buf, at: 88))
            t9RefCnt  = Int(Self.readUInt32LE(buf, at: 92))

            enIdxOff  = Int(Self.readUInt32LE(buf, at: 96))
            enIdxCnt  = Int(Self.readUInt32LE(buf, at: 100))
            enKeyOff  = Int(Self.readUInt32LE(buf, at: 104))
            enKeySize = Int(Self.readUInt32LE(buf, at: 108))

            enEntOff  = Int(Self.readUInt32LE(buf, at: 112))
            enEntCnt  = Int(Self.readUInt32LE(buf, at: 116))
            enDispOff = Int(Self.readUInt32LE(buf, at: 120))
            enDispSize = Int(Self.readUInt32LE(buf, at: 124))

            sylRefOff = Int(Self.readUInt32LE(buf, at: 128))
            sylRefCnt = Int(Self.readUInt32LE(buf, at: 132))

            let n = buf.count
            guard exIdxOff + (exIdxCnt + 1) * 8 <= n,
                  exKeyOff + exKeySize <= n,
                  exEntOff + exEntCnt * 6 <= n,
                  wPoolOff + wPoolSize <= n,
                  abIdxOff + (abIdxCnt + 1) * 8 <= n,
                  abKeyOff + abKeySize <= n,
                  abEntOff + abEntCnt * 10 <= n,
                  t9IdxOff + (t9IdxCnt + 1) * 8 <= n,
                  t9KeyOff + t9KeySize <= n,
                  t9RefOff + t9RefCnt * 4 <= n,
                  enIdxOff + (enIdxCnt + 1) * 8 <= n,
                  enKeyOff + enKeySize <= n,
                  enEntOff + enEntCnt * 8 <= n,
                  enDispOff + enDispSize <= n,
                  sylRefOff + sylRefCnt * 4 <= n else {
                return
            }
            ok = true
        }

        guard ok else { return nil }

        self.dictData = mappedDict
        self.exactIndexOffset = exIdxOff
        self.exactIndexCount = exIdxCnt
        self.exactKeyPoolOffset = exKeyOff
        self.exactKeyPoolSize = exKeySize
        self.exactEntriesOffset = exEntOff
        self.exactEntriesCount = exEntCnt
        self.wordPoolOffset = wPoolOff
        self.wordPoolSize = wPoolSize
        self.abbrIndexOffset = abIdxOff
        self.abbrIndexCount = abIdxCnt
        self.abbrKeyPoolOffset = abKeyOff
        self.abbrKeyPoolSize = abKeySize
        self.abbrEntriesOffset = abEntOff
        self.abbrEntriesCount = abEntCnt
        self.t9IndexOffset = t9IdxOff
        self.t9IndexCount = t9IdxCnt
        self.t9KeyPoolOffset = t9KeyOff
        self.t9KeyPoolSize = t9KeySize
        self.t9RefsOffset = t9RefOff
        self.t9RefsCount = t9RefCnt
        self.enIndexOffset = enIdxOff
        self.enIndexCount = enIdxCnt
        self.enKeyPoolOffset = enKeyOff
        self.enKeyPoolSize = enKeySize
        self.enEntriesOffset = enEntOff
        self.enEntriesCount = enEntCnt
        self.enDisplayPoolOffset = enDispOff
        self.enDisplayPoolSize = enDispSize
        self.singleSylRefsOffset = sylRefOff
        self.singleSylRefsCount = sylRefCnt

        // Optionally map typeflow_bigram.bin (TFBIGM01)
        var parsedBigramData: Data? = nil
        var parsedBigramCount = 0
        if let bigramURL,
           let mappedBigram = try? Data(contentsOf: bigramURL, options: .mappedIfSafe),
           mappedBigram.count >= 32 {
            mappedBigram.withUnsafeBytes { buf in
                let magic: [UInt8] = [0x54, 0x46, 0x42, 0x49, 0x47, 0x4D, 0x30, 0x31] // "TFBIGM01"
                for i in 0..<8 {
                    if buf[i] != magic[i] { return }
                }
                let version = Self.readUInt32LE(buf, at: 8)
                let cnt = Int(Self.readUInt32LE(buf, at: 12))
                guard version == 1, 32 + cnt * 10 <= buf.count else { return }
                parsedBigramData = mappedBigram
                parsedBigramCount = cnt
            }
        }
        self.bigramData = parsedBigramData
        self.bigramCount = parsedBigramCount
    }

    private static func locateResourceURL(name: String, ext: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }
        if let url = Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Resources") {
            return url
        }
        let bundle = Bundle(for: BinaryDictStore.self)
        return bundle.url(forResource: name, withExtension: ext)
            ?? bundle.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }

    // MARK: - Low-Level Unaligned Little-Endian Helpers

    @inline(__always)
    private static func readUInt16LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt16 {
        UInt16(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    @inline(__always)
    private static func readUInt32LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt32 {
        UInt32(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    @inline(__always)
    private static func readUInt64LE(_ buf: UnsafeRawBufferPointer, at offset: Int) -> UInt64 {
        UInt64(littleEndian: buf.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    @inline(__always)
    private static func withUTF8Bytes<T>(_ string: String, _ body: (UnsafeBufferPointer<UInt8>) -> T) -> T {
        if let result = string.utf8.withContiguousStorageIfAvailable(body) {
            return result
        }
        let arr = Array(string.utf8)
        return arr.withUnsafeBufferPointer(body)
    }

    @inline(__always)
    private static func compareBytes(
        _ buf: UnsafeRawBufferPointer,
        offset: Int,
        length: Int,
        against target: UnsafeBufferPointer<UInt8>
    ) -> Int {
        let minLen = min(length, target.count)
        for i in 0..<minLen {
            let a = buf[offset + i]
            let b = target[i]
            if a != b { return a < b ? -1 : 1 }
        }
        if length != target.count { return length < target.count ? -1 : 1 }
        return 0
    }

    @inline(__always)
    private static func hasPrefixBytes(
        _ buf: UnsafeRawBufferPointer,
        offset: Int,
        length: Int,
        prefix: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        guard length >= prefix.count else { return false }
        for i in 0..<prefix.count {
            if buf[offset + i] != prefix[i] { return false }
        }
        return true
    }

    @inline(__always)
    private static func decodeString(_ buf: UnsafeRawBufferPointer, offset: Int, length: Int) -> String {
        guard length > 0, offset >= 0, offset + length <= buf.count else { return "" }
        let slice = UnsafeBufferPointer(
            start: buf.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
            count: length
        )
        return String(decoding: slice, as: UTF8.self)
    }

    @inline(__always)
    private func indexKeyRange(
        _ buf: UnsafeRawBufferPointer,
        indexOffset: Int,
        keyPoolOffset: Int,
        keyPoolSize: Int,
        idx: Int
    ) -> (offset: Int, length: Int) {
        let recOff = indexOffset + idx * 8
        let k0 = Int(Self.readUInt32LE(buf, at: recOff))
        let k1 = Int(Self.readUInt32LE(buf, at: recOff + 8))
        guard k0 >= 0, k1 >= k0, k1 <= keyPoolSize else { return (keyPoolOffset, 0) }
        return (keyPoolOffset + k0, k1 - k0)
    }

    @inline(__always)
    private func indexEntryRange(
        _ buf: UnsafeRawBufferPointer,
        indexOffset: Int,
        idx: Int
    ) -> (start: Int, count: Int) {
        let recOff = indexOffset + idx * 8
        let e0 = Int(Self.readUInt32LE(buf, at: recOff + 4))
        let e1 = Int(Self.readUInt32LE(buf, at: recOff + 12))
        return (e0, max(0, e1 - e0))
    }

    private func binarySearchExact(
        _ buf: UnsafeRawBufferPointer,
        indexOffset: Int,
        count: Int,
        keyPoolOffset: Int,
        keyPoolSize: Int,
        target: UnsafeBufferPointer<UInt8>
    ) -> Int? {
        var lo = 0
        var hi = count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let range = indexKeyRange(buf, indexOffset: indexOffset, keyPoolOffset: keyPoolOffset, keyPoolSize: keyPoolSize, idx: mid)
            let cmp = Self.compareBytes(buf, offset: range.offset, length: range.length, against: target)
            if cmp == 0 { return mid }
            if cmp < 0 { lo = mid + 1 } else { hi = mid - 1 }
        }
        return nil
    }

    private func lowerBound(
        _ buf: UnsafeRawBufferPointer,
        indexOffset: Int,
        count: Int,
        keyPoolOffset: Int,
        keyPoolSize: Int,
        target: UnsafeBufferPointer<UInt8>
    ) -> Int {
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = (lo + hi) >> 1
            let range = indexKeyRange(buf, indexOffset: indexOffset, keyPoolOffset: keyPoolOffset, keyPoolSize: keyPoolSize, idx: mid)
            let cmp = Self.compareBytes(buf, offset: range.offset, length: range.length, against: target)
            if cmp < 0 { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    @inline(__always)
    private func readExactEntry(_ buf: UnsafeRawBufferPointer, entryIdx: Int) -> ExactMatch? {
        guard entryIdx >= 0 && entryIdx < exactEntriesCount else { return nil }
        let off = exactEntriesOffset + entryIdx * 6
        let packed = Self.readUInt32LE(buf, at: off)
        let wOff = Int(packed & 0x00FF_FFFF)
        let wLen = Int(packed >> 24)
        let wLog = Self.readUInt16LE(buf, at: off + 4)
        guard wOff + wLen <= wordPoolSize else { return nil }
        let word = Self.decodeString(buf, offset: wordPoolOffset + wOff, length: wLen)
        return ExactMatch(word: word, weightLog: wLog)
    }

    // MARK: - Exact Pinyin Queries

    public func hasExact(compactPinyin: String) -> Bool {
        guard !compactPinyin.isEmpty, exactIndexCount > 0 else { return false }
        return Self.withUTF8Bytes(compactPinyin) { target in
            dictData.withUnsafeBytes { buf in
                binarySearchExact(
                    buf,
                    indexOffset: exactIndexOffset,
                    count: exactIndexCount,
                    keyPoolOffset: exactKeyPoolOffset,
                    keyPoolSize: exactKeyPoolSize,
                    target: target
                ) != nil
            }
        }
    }

    public func lookupExact(compactPinyin: String, limit: Int = 64) -> [ExactMatch] {
        guard !compactPinyin.isEmpty, limit > 0, exactIndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(compactPinyin) { target in
            dictData.withUnsafeBytes { buf in
                guard let idx = binarySearchExact(
                    buf,
                    indexOffset: exactIndexOffset,
                    count: exactIndexCount,
                    keyPoolOffset: exactKeyPoolOffset,
                    keyPoolSize: exactKeyPoolSize,
                    target: target
                ) else {
                    return []
                }
                let range = indexEntryRange(buf, indexOffset: exactIndexOffset, idx: idx)
                let take = min(limit, range.count)
                var out: [ExactMatch] = []
                out.reserveCapacity(take)
                for i in 0..<take {
                    if let m = readExactEntry(buf, entryIdx: range.start + i) {
                        out.append(m)
                    }
                }
                return out
            }
        }
    }

    public func exactPrefixKeys(prefix: String, limit: Int = 8) -> [String] {
        guard !prefix.isEmpty, limit > 0, exactIndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(prefix) { preBytes in
            dictData.withUnsafeBytes { buf in
                let start = lowerBound(
                    buf,
                    indexOffset: exactIndexOffset,
                    count: exactIndexCount,
                    keyPoolOffset: exactKeyPoolOffset,
                    keyPoolSize: exactKeyPoolSize,
                    target: preBytes
                )
                var out: [String] = []
                out.reserveCapacity(limit)
                var i = start
                while i < exactIndexCount && out.count < limit {
                    let kr = indexKeyRange(buf, indexOffset: exactIndexOffset, keyPoolOffset: exactKeyPoolOffset, keyPoolSize: exactKeyPoolSize, idx: i)
                    guard Self.hasPrefixBytes(buf, offset: kr.offset, length: kr.length, prefix: preBytes) else {
                        break
                    }
                    out.append(Self.decodeString(buf, offset: kr.offset, length: kr.length))
                    i += 1
                }
                return out
            }
        }
    }

    // MARK: - Initials & Mixed Full+Initial Queries

    public func lookupInitials(abbr: String, limit: Int = 24) -> [ExactMatch] {
        guard abbr.count >= 2 && abbr.count <= 5, limit > 0, abbrIndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(abbr) { target in
            dictData.withUnsafeBytes { buf in
                guard let idx = binarySearchExact(
                    buf,
                    indexOffset: abbrIndexOffset,
                    count: abbrIndexCount,
                    keyPoolOffset: abbrKeyPoolOffset,
                    keyPoolSize: abbrKeyPoolSize,
                    target: target
                ) else {
                    return []
                }
                let range = indexEntryRange(buf, indexOffset: abbrIndexOffset, idx: idx)
                var out: [ExactMatch] = []
                out.reserveCapacity(min(limit, range.count))
                var seen = Set<String>()
                for i in 0..<range.count {
                    let recOff = abbrEntriesOffset + (range.start + i) * 10
                    let exactEntryIdx = Int(Self.readUInt32LE(buf, at: recOff + 4))
                    if let m = readExactEntry(buf, entryIdx: exactEntryIdx),
                       seen.insert(m.word).inserted {
                        out.append(m)
                        if out.count >= limit { break }
                    }
                }
                return out
            }
        }
    }

    public func lookupMixedInitials(segments: [String], limit: Int = 16) -> [ExactMatch] {
        let segCount = segments.count
        guard segCount >= 2 && segCount <= 5, limit > 0, abbrIndexCount > 0 else { return [] }
        var abbrBytes = [UInt8]()
        abbrBytes.reserveCapacity(segCount)
        var segUTF8: [[UInt8]] = []
        segUTF8.reserveCapacity(segCount)
        for seg in segments {
            let bytes = Array(seg.utf8)
            guard let first = bytes.first else { return [] }
            abbrBytes.append(first)
            segUTF8.append(bytes)
        }

        if segUTF8.allSatisfy({ $0.count == 1 }) {
            let abbr = String(decoding: abbrBytes, as: UTF8.self)
            return lookupInitials(abbr: abbr, limit: limit)
        }

        return abbrBytes.withUnsafeBufferPointer { abbrTarget in
            dictData.withUnsafeBytes { buf in
                guard let idx = binarySearchExact(
                    buf,
                    indexOffset: abbrIndexOffset,
                    count: abbrIndexCount,
                    keyPoolOffset: abbrKeyPoolOffset,
                    keyPoolSize: abbrKeyPoolSize,
                    target: abbrTarget
                ) else {
                    return []
                }
                let range = indexEntryRange(buf, indexOffset: abbrIndexOffset, idx: idx)
                var out: [ExactMatch] = []
                out.reserveCapacity(min(limit, range.count))
                var seen = Set<String>()

                for i in 0..<range.count {
                    let recOff = abbrEntriesOffset + (range.start + i) * 10
                    let exactIdxId = Int(Self.readUInt32LE(buf, at: recOff))
                    let exactEntryIdx = Int(Self.readUInt32LE(buf, at: recOff + 4))
                    let packed = Self.readUInt16LE(buf, at: recOff + 8)
                    guard exactIdxId < exactIndexCount else { continue }

                    let kr = indexKeyRange(buf, indexOffset: exactIndexOffset, keyPoolOffset: exactKeyPoolOffset, keyPoolSize: exactKeyPoolSize, idx: exactIdxId)
                    var cursor = kr.offset
                    let keyEnd = kr.offset + kr.length
                    var matched = true

                    for k in 0..<segCount {
                        let sylLen = Int((packed >> (k * 3)) & 0x7)
                        let segBytes = segUTF8[k]
                        if sylLen < segBytes.count || cursor + sylLen > keyEnd {
                            matched = false
                            break
                        }
                        for j in 0..<segBytes.count {
                            if buf[cursor + j] != segBytes[j] {
                                matched = false
                                break
                            }
                        }
                        if !matched { break }
                        cursor += sylLen
                    }
                    guard matched && cursor == keyEnd else { continue }

                    if let m = readExactEntry(buf, entryIdx: exactEntryIdx),
                       seen.insert(m.word).inserted {
                        out.append(m)
                        if out.count >= limit { break }
                    }
                }
                return out
            }
        }
    }

    // MARK: - T9 Queries

    public func lookupT9Words(digits: String, limit: Int = 10, maxWordsPerCode: Int = 6) -> [T9WordBucket] {
        guard !digits.isEmpty, limit > 0, t9IndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(digits) { target in
            dictData.withUnsafeBytes { buf in
                guard let idx = binarySearchExact(
                    buf,
                    indexOffset: t9IndexOffset,
                    count: t9IndexCount,
                    keyPoolOffset: t9KeyPoolOffset,
                    keyPoolSize: t9KeyPoolSize,
                    target: target
                ) else {
                    return []
                }
                let range = indexEntryRange(buf, indexOffset: t9IndexOffset, idx: idx)
                let takeCodes = min(limit, range.count)
                var out: [T9WordBucket] = []
                out.reserveCapacity(takeCodes)

                for i in 0..<takeCodes {
                    let refIdx = range.start + i
                    guard refIdx < t9RefsCount else { break }
                    let exactIdxId = Int(Self.readUInt32LE(buf, at: t9RefsOffset + refIdx * 4))
                    guard exactIdxId < exactIndexCount else { continue }
                    let kr = indexKeyRange(buf, indexOffset: exactIndexOffset, keyPoolOffset: exactKeyPoolOffset, keyPoolSize: exactKeyPoolSize, idx: exactIdxId)
                    let compactPy = Self.decodeString(buf, offset: kr.offset, length: kr.length)
                    let er = indexEntryRange(buf, indexOffset: exactIndexOffset, idx: exactIdxId)
                    let takeW = min(maxWordsPerCode, er.count)
                    var matches: [ExactMatch] = []
                    matches.reserveCapacity(takeW)
                    for wIdx in 0..<takeW {
                        if let m = readExactEntry(buf, entryIdx: er.start + wIdx) {
                            matches.append(m)
                        }
                    }
                    if !matches.isEmpty {
                        out.append(T9WordBucket(compactPinyin: compactPy, entries: matches))
                    }
                }
                return out
            }
        }
    }

    // MARK: - English Queries

    public func lookupEnglishExact(lowercase: String) -> [EnglishEntry] {
        guard lowercase.count >= 2, enIndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(lowercase) { target in
            dictData.withUnsafeBytes { buf in
                guard let idx = binarySearchExact(
                    buf,
                    indexOffset: enIndexOffset,
                    count: enIndexCount,
                    keyPoolOffset: enKeyPoolOffset,
                    keyPoolSize: enKeyPoolSize,
                    target: target
                ) else {
                    return []
                }
                let range = indexEntryRange(buf, indexOffset: enIndexOffset, idx: idx)
                var out: [EnglishEntry] = []
                out.reserveCapacity(range.count)
                for i in 0..<range.count {
                    let entIdx = range.start + i
                    guard entIdx < enEntriesCount else { break }
                    let off = enEntriesOffset + entIdx * 8
                    let dOff = Int(Self.readUInt32LE(buf, at: off))
                    let dLen = Int(buf[off + 4])
                    let prio = buf[off + 5]
                    let wLog = Self.readUInt16LE(buf, at: off + 6)
                    guard dOff + dLen <= enDisplayPoolSize else { continue }
                    let disp = Self.decodeString(buf, offset: enDisplayPoolOffset + dOff, length: dLen)
                    out.append(EnglishEntry(display: disp, priority: prio, weightLog: wLog))
                }
                return out
            }
        }
    }

    public func lookupEnglishPrefix(prefix: String, limit: Int = 4) -> [EnglishEntry] {
        guard prefix.count >= 2, limit > 0, enIndexCount > 0 else { return [] }
        return Self.withUTF8Bytes(prefix) { preBytes in
            dictData.withUnsafeBytes { buf in
                let start = lowerBound(
                    buf,
                    indexOffset: enIndexOffset,
                    count: enIndexCount,
                    keyPoolOffset: enKeyPoolOffset,
                    keyPoolSize: enKeyPoolSize,
                    target: preBytes
                )

                struct RawCandidate {
                    let prio: UInt8
                    let weightLog: UInt16
                    let keyLen: Int
                    let dispOff: Int
                    let dispLen: Int
                }

                var candidates: [RawCandidate] = []
                candidates.reserveCapacity(64)
                let maxScan = 512
                var i = start
                var scanned = 0
                while i < enIndexCount && scanned < maxScan {
                    let kr = indexKeyRange(buf, indexOffset: enIndexOffset, keyPoolOffset: enKeyPoolOffset, keyPoolSize: enKeyPoolSize, idx: i)
                    guard Self.hasPrefixBytes(buf, offset: kr.offset, length: kr.length, prefix: preBytes) else {
                        break
                    }
                    scanned += 1
                    // Skip exact match (handled by lookupEnglishExact)
                    if kr.length > preBytes.count {
                        let er = indexEntryRange(buf, indexOffset: enIndexOffset, idx: i)
                        if er.count > 0 && er.start < enEntriesCount {
                            let off = enEntriesOffset + er.start * 8
                            let dOff = Int(Self.readUInt32LE(buf, at: off))
                            let dLen = Int(buf[off + 4])
                            let prio = buf[off + 5]
                            let wLog = Self.readUInt16LE(buf, at: off + 6)
                            if dOff + dLen <= enDisplayPoolSize {
                                candidates.append(
                                    RawCandidate(
                                        prio: prio,
                                        weightLog: wLog,
                                        keyLen: kr.length,
                                        dispOff: dOff,
                                        dispLen: dLen
                                    )
                                )
                            }
                        }
                    }
                    i += 1
                }

                candidates.sort { lhs, rhs in
                    if lhs.prio != rhs.prio { return lhs.prio < rhs.prio }
                    if lhs.weightLog != rhs.weightLog { return lhs.weightLog > rhs.weightLog }
                    return lhs.keyLen < rhs.keyLen
                }

                var out: [EnglishEntry] = []
                out.reserveCapacity(limit)
                var seen = Set<String>()
                for c in candidates {
                    let disp = Self.decodeString(buf, offset: enDisplayPoolOffset + c.dispOff, length: c.dispLen)
                    if seen.insert(disp).inserted {
                        out.append(EnglishEntry(display: disp, priority: c.prio, weightLog: c.weightLog))
                        if out.count >= limit { break }
                    }
                }
                return out
            }
        }
    }

    // MARK: - Wanxiang Bigram / Collocation Lookup (O(log N) via 64-bit FNV-1a)

    @inline(__always)
    public static func fnv1a64(_ text: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash
    }

    public func lookupBigramScore(text: String) -> UInt16? {
        guard let bigramData, bigramCount > 0, !text.isEmpty else { return nil }
        let targetHash = Self.fnv1a64(text)
        return bigramData.withUnsafeBytes { buf in
            var lo = 0
            var hi = bigramCount - 1
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let off = 32 + mid * 10
                let h = Self.readUInt64LE(buf, at: off)
                if h == targetHash {
                    return Self.readUInt16LE(buf, at: off + 8)
                }
                if h < targetHash {
                    lo = mid + 1
                } else {
                    hi = mid - 1
                }
            }
            return nil
        }
    }

    // MARK: - Cold-Start Lightweight Index Enumerators

    public func allSingleSyllables() -> [SingleSyllableInfo] {
        guard singleSylRefsCount > 0 else { return [] }
        return dictData.withUnsafeBytes { buf in
            var out: [SingleSyllableInfo] = []
            out.reserveCapacity(singleSylRefsCount)
            for i in 0..<singleSylRefsCount {
                let exactIdxId = Int(Self.readUInt32LE(buf, at: singleSylRefsOffset + i * 4))
                guard exactIdxId < exactIndexCount else { continue }
                let kr = indexKeyRange(buf, indexOffset: exactIndexOffset, keyPoolOffset: exactKeyPoolOffset, keyPoolSize: exactKeyPoolSize, idx: exactIdxId)
                let er = indexEntryRange(buf, indexOffset: exactIndexOffset, idx: exactIdxId)
                let syl = Self.decodeString(buf, offset: kr.offset, length: kr.length)
                var maxW: UInt16 = 1
                if er.count > 0 && er.start < exactEntriesCount {
                    maxW = Self.readUInt16LE(buf, at: exactEntriesOffset + er.start * 6 + 4)
                }
                out.append(SingleSyllableInfo(syllable: syl, entryCount: er.count, maxWeightLog: maxW))
            }
            return out
        }
    }

    /// Zero-copy iterator over English lowercase keys and primary uppercase flag for adaptive hit-target tables.
    public func forEachEnglishKey(_ body: (UnsafeBufferPointer<UInt8>, Bool, UInt8) -> Void) {
        guard enIndexCount > 0 else { return }
        dictData.withUnsafeBytes { buf in
            guard let basePtr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<enIndexCount {
                let kr = indexKeyRange(buf, indexOffset: enIndexOffset, keyPoolOffset: enKeyPoolOffset, keyPoolSize: enKeyPoolSize, idx: i)
                guard kr.length >= 2 else { continue }
                let er = indexEntryRange(buf, indexOffset: enIndexOffset, idx: i)
                var hasUpper = false
                var prio: UInt8 = 6
                if er.count > 0 && er.start < enEntriesCount {
                    let off = enEntriesOffset + er.start * 8
                    let dOff = Int(Self.readUInt32LE(buf, at: off))
                    let dLen = Int(buf[off + 4])
                    prio = buf[off + 5]
                    if dOff + dLen <= enDisplayPoolSize {
                        for j in 0..<dLen {
                            let b = buf[enDisplayPoolOffset + dOff + j]
                            if b >= 65 && b <= 90 {
                                hasUpper = true
                                break
                            }
                        }
                    }
                }
                let keyBuf = UnsafeBufferPointer(start: basePtr.advanced(by: kr.offset), count: kr.length)
                body(keyBuf, hasUpper, prio)
            }
        }
    }

    /// Lazily builds a compact dictionary continuation index from top-frequency 2..4-char words
    /// stored in the abbr table without retaining any large heap structures.
    public func buildCompactContinuations(maxKeys: Int = 6000) -> [String: [String]] {
        guard abbrEntriesCount > 0 else { return [:] }
        return dictData.withUnsafeBytes { buf in
            // Collect high-weight entries (weightLog >= 12288 => weight >= ~4096) sorted by weightLog desc
            var topItems: [(entryIdx: Int, weightLog: UInt16)] = []
            topItems.reserveCapacity(min(abbrEntriesCount, 24000))
            for i in 0..<abbrEntriesCount {
                let recOff = abbrEntriesOffset + i * 10
                let exactEntryIdx = Int(Self.readUInt32LE(buf, at: recOff + 4))
                guard exactEntryIdx < exactEntriesCount else { continue }
                let wLog = Self.readUInt16LE(buf, at: exactEntriesOffset + exactEntryIdx * 6 + 4)
                if wLog >= 11264 { // weight >= ~2048
                    topItems.append((exactEntryIdx, wLog))
                }
            }
            topItems.sort { $0.weightLog > $1.weightLog }

            var continuations: [String: [String]] = [:]
            continuations.reserveCapacity(min(maxKeys, 4096))
            for item in topItems {
                guard let m = readExactEntry(buf, entryIdx: item.entryIdx) else { continue }
                let chars = Array(m.word)
                if chars.count == 2 {
                    let key = String(chars[0])
                    let suffix = String(chars[1])
                    var bucket = continuations[key] ?? []
                    if bucket.count < 6 && !bucket.contains(suffix) {
                        bucket.append(suffix)
                        continuations[key] = bucket
                    }
                } else if chars.count >= 3 && chars.count <= 4 && continuations.count < maxKeys {
                    let key2 = String(chars[0..<2])
                    let suffix = String(chars[2...])
                    var bucket = continuations[key2] ?? []
                    if bucket.count < 6 && !bucket.contains(suffix) {
                        bucket.append(suffix)
                        continuations[key2] = bucket
                    }
                }
            }
            return continuations
        }
    }
}
