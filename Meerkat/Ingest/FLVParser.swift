import Foundation

enum FLVError: Error {
    case invalidHeader, invalidTag, unsupportedCodec, invalidAVC, coreMedia(OSStatus)
}

struct FLVTag {
    static let video: UInt8 = 9
    static let avcCodec: UInt8 = 7

    let type: UInt8
    let timestamp: UInt32
    let payload: Data
}

struct CompactingByteBuffer {
    private static let compactionThreshold = 64 * 1024

    private var storage = Data()
    private(set) var readOffset = 0

    var count: Int { storage.count }
    var unreadCount: Int { storage.count - readOffset }
    var startIndex: Int { storage.startIndex }

    mutating func append(_ data: Data) {
        compactIfNeeded()
        storage.append(data)
    }

    mutating func consume(to offset: Int) {
        readOffset = offset
    }

    @inline(__always)
    func byte(at offset: Int) -> UInt8 {
        storage.byte(at: offset)
    }

    @inline(__always)
    func integer(at offset: Int, count: Int) -> UInt32 {
        storage.integer(at: offset, count: count)
    }

    @inline(__always)
    func slice(_ range: Range<Int>) -> Data {
        let base = storage.startIndex
        return storage[(base + range.lowerBound)..<(base + range.upperBound)]
    }

    func range(of target: Data, from offset: Int) -> Range<Int>? {
        let base = storage.startIndex
        guard let found = storage.range(of: target, in: (base + offset)..<(base + storage.count)) else {
            return nil
        }
        return (found.lowerBound - base)..<(found.upperBound - base)
    }

    private mutating func compactIfNeeded() {
        guard readOffset > 0 else { return }
        if readOffset >= storage.count {
            storage.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= Self.compactionThreshold || readOffset * 2 >= storage.count {
            let remaining = storage.count - readOffset
            let offset = readOffset
            let moved = storage.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                memmove(base, base.advanced(by: offset), remaining)
                return true
            }
            if moved {
                storage.count = remaining
                readOffset = 0
            }
        }
    }
}

struct FLVParser {
    private var bytes = CompactingByteBuffer()
    private var hasHeader = false
    static let maximumTagSize = 2 * 1024 * 1024

    mutating func append(_ data: Data) throws -> [FLVTag] {
        bytes.append(data)
        var offset = bytes.readOffset
        defer { bytes.consume(to: offset) }
        if !hasHeader {
            guard bytes.count - offset >= 9 else { return [] }
            guard bytes.byte(at: offset) == 0x46,
                  bytes.byte(at: offset + 1) == 0x4c,
                  bytes.byte(at: offset + 2) == 0x56,
                  bytes.byte(at: offset + 3) == 1,
                  bytes.byte(at: offset + 4) & 0xfa == 0 else {
                throw FLVError.invalidHeader
            }
            let size = Int(bytes.integer(at: offset + 5, count: 4))
            guard size >= 9, size <= 4096 else { throw FLVError.invalidHeader }
            guard bytes.count - offset >= size + 4 else { return [] }
            guard bytes.integer(at: offset + size, count: 4) == 0 else { throw FLVError.invalidHeader }
            offset += size + 4
            hasHeader = true
        }
        var tags = [FLVTag]()
        while bytes.count - offset >= 11 {
            let size = Int(bytes.integer(at: offset + 1, count: 3))
            guard size <= Self.maximumTagSize,
                  bytes.byte(at: offset) & 0xe0 == 0,
                  bytes.integer(at: offset + 8, count: 3) == 0 else { throw FLVError.invalidTag }
            guard bytes.count - offset >= size + 15 else { break }
            guard bytes.integer(at: offset + 11 + size, count: 4) == size + 11 else {
                throw FLVError.invalidTag
            }
            let timestamp = bytes.integer(at: offset + 4, count: 3) | UInt32(bytes.byte(at: offset + 7)) << 24
            if bytes.byte(at: offset) == FLVTag.video {
                tags.append(FLVTag(type: FLVTag.video, timestamp: timestamp,
                                   payload: bytes.slice((offset + 11)..<(offset + 11 + size))))
            }
            offset += size + 15
        }
        return tags
    }
}

extension Data {
    @inline(__always)
    func byte(at offset: Int) -> UInt8 {
        self[startIndex + offset]
    }

    @inline(__always)
    func integer(at offset: Int, count: Int) -> UInt32 {
        precondition(offset >= 0 && (0...4).contains(count) && count <= self.count - offset)
        return withUnsafeBytes { raw in
            var value: UInt32 = 0
            for index in 0..<count {
                value = (value << 8) | UInt32(raw[offset + index])
            }
            return value
        }
    }
}
