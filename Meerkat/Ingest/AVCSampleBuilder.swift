import CoreMedia
import Foundation

struct AVCSampleBuilder {
    private(set) var format: CMVideoFormatDescription?
    private(set) var nalLengthSize = 4
    private var needsKeyframe = true
    private var lastTimestamp: UInt32?
    private var timestampEpoch: Int64 = 0

    mutating func configure(sps: Data, pps: Data) throws {
        guard !sps.isEmpty, !pps.isEmpty,
              sps.byte(at: 0) & 31 == 7,
              pps.byte(at: 0) & 31 == 8 else {
            throw FLVError.invalidAVC
        }
        var description: CMFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return kCMFormatDescriptionError_InvalidParameter
                }
                let pointers = [spsPtr, ppsPtr]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &description
                )
            }
        }
        try check(status)
        format = description
        nalLengthSize = 4
        needsKeyframe = true
    }

    mutating func sample(
        nalUnits: [Data],
        timestamp: UInt32,
        compositionOffset: Int32 = 0,
        isKeyframe: Bool
    ) throws -> CMSampleBuffer? {
        guard let format, nalLengthSize == 4 else { return nil }
        guard !nalUnits.isEmpty else { return nil }
        guard !needsKeyframe || isKeyframe else { return nil }

        var totalLength = 0
        for nal in nalUnits {
            guard !nal.isEmpty, nal.count <= Int(UInt32.max) else { throw FLVError.invalidAVC }
            let (nextLength, overflow) = totalLength.addingReportingOverflow(4 + nal.count)
            guard !overflow else { throw FLVError.invalidAVC }
            totalLength = nextLength
        }

        let (timing, nextEpoch) = try nextTiming(timestamp: timestamp, compositionOffset: compositionOffset)
        let block = try makeBlockBuffer(length: totalLength) { destination in
            var writeOffset = 0
            for nal in nalUnits {
                var bigEndianLength = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &bigEndianLength) { lengthBytes in
                    memcpy(destination.advanced(by: writeOffset), lengthBytes.baseAddress!, 4)
                }
                writeOffset += 4
                try nal.withUnsafeBytes { nalBytes in
                    guard let base = nalBytes.baseAddress else { throw FLVError.invalidAVC }
                    memcpy(destination.advanced(by: writeOffset), base, nal.count)
                }
                writeOffset += nal.count
            }
        }

        let sample = try makeSampleBuffer(
            block: block,
            length: totalLength,
            format: format,
            timing: timing,
            isSync: isKeyframe
        )
        needsKeyframe = false
        lastTimestamp = timestamp
        timestampEpoch = nextEpoch
        return sample
    }

    mutating func sample(for tag: FLVTag) throws -> CMSampleBuffer? {
        guard tag.type == FLVTag.video else { return nil }
        let data = tag.payload
        guard data.count >= 5 else { throw FLVError.invalidAVC }
        let firstByte = data.byte(at: 0)
        guard firstByte & 15 == FLVTag.avcCodec else { throw FLVError.unsupportedCodec }
        switch data.byte(at: 1) {
        case 0:
            try configure(data.dropFirst(5))
            needsKeyframe = true
            return nil
        case 2:
            needsKeyframe = true
            return nil
        case 1: break
        default: throw FLVError.invalidAVC
        }
        guard let format else { return nil }
        let keyframe = firstByte >> 4 == 1
        guard !needsKeyframe || keyframe else { return nil }
        let payload = data.dropFirst(5)
        guard !payload.isEmpty else { throw FLVError.invalidAVC }

        let nalLengthSize = self.nalLengthSize
        let hasIDR: Bool = try payload.withUnsafeBytes { raw in
            var offset = 0
            let count = raw.count
            var foundIDR = false
            while offset < count {
                guard count - offset >= nalLengthSize else { throw FLVError.invalidAVC }
                var size = 0
                for index in 0..<nalLengthSize {
                    size = (size << 8) | Int(raw[offset + index])
                }
                offset += nalLengthSize
                guard size > 0, size <= count - offset else { throw FLVError.invalidAVC }
                if !foundIDR, raw[offset] & 31 == 5 {
                    foundIDR = true
                }
                offset += size
            }
            return foundIDR
        }
        guard !needsKeyframe || hasIDR else { return nil }

        let unsignedOffset = Int32(data.integer(at: 2, count: 3))
        let compositionOffset = unsignedOffset & 0x800000 == 0 ? unsignedOffset : unsignedOffset - 0x1000000
        let (timing, nextEpoch) = try nextTiming(timestamp: tag.timestamp, compositionOffset: compositionOffset)

        let block = try makeBlockBuffer(length: payload.count) { destination in
            try payload.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { throw FLVError.invalidAVC }
                memcpy(destination, base, payload.count)
            }
        }
        let sample = try makeSampleBuffer(
            block: block,
            length: payload.count,
            format: format,
            timing: timing,
            isSync: hasIDR
        )
        needsKeyframe = false
        lastTimestamp = tag.timestamp
        timestampEpoch = nextEpoch
        return sample
    }

    private func nextTiming(timestamp: UInt32, compositionOffset: Int32) throws -> (CMSampleTimingInfo, Int64) {
        var nextEpoch = timestampEpoch
        if let lastTimestamp, timestamp < lastTimestamp {
            guard lastTimestamp - timestamp > UInt32.max / 2 else { throw FLVError.invalidAVC }
            nextEpoch += 1 << 32
        }
        let decodeTime = nextEpoch + Int64(timestamp)
        let timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: decodeTime + Int64(compositionOffset), timescale: 1000),
            decodeTimeStamp: CMTime(value: decodeTime, timescale: 1000)
        )
        return (timing, nextEpoch)
    }

    private func makeBlockBuffer(
        length: Int,
        write: (UnsafeMutablePointer<CChar>) throws -> Void
    ) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ))
        guard let block else { throw FLVError.invalidAVC }
        var lengthAtOffset = 0
        var destination: UnsafeMutablePointer<CChar>?
        try check(CMBlockBufferGetDataPointer(
            block,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: nil,
            dataPointerOut: &destination
        ))
        guard let destination, lengthAtOffset >= length else { throw FLVError.invalidAVC }
        try write(destination)
        return block
    }

    private func makeSampleBuffer(
        block: CMBlockBuffer,
        length: Int,
        format: CMVideoFormatDescription,
        timing: CMSampleTimingInfo,
        isSync: Bool
    ) throws -> CMSampleBuffer {
        var timing = timing
        var size = length
        var sample: CMSampleBuffer?
        try check(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &size,
            sampleBufferOut: &sample
        ))
        guard let sample,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0,
              let rawDictionary = CFArrayGetValueAtIndex(attachments, 0) else {
            throw FLVError.invalidAVC
        }
        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(rawDictionary).takeUnretainedValue()
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
            Unmanaged.passUnretained(isSync ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
        )
        return sample
    }

    private mutating func configure(_ data: Data) throws {
        guard data.count >= 7, data.byte(at: 0) == 1 else { throw FLVError.invalidAVC }
        let length = Int(data.byte(at: 4) & 3) + 1
        guard [1, 2, 4].contains(length) else { throw FLVError.invalidAVC }
        var offset = 6
        var ranges = [Range<Int>]()
        func readSets(_ count: Int, type: UInt8) throws {
            guard count > 0 else { throw FLVError.invalidAVC }
            for _ in 0..<count {
                guard offset + 2 <= data.count else { throw FLVError.invalidAVC }
                let size = Int(data.integer(at: offset, count: 2))
                offset += 2
                guard size > 0, size <= data.count - offset, data.byte(at: offset) & 31 == type else {
                    throw FLVError.invalidAVC
                }
                ranges.append(offset..<(offset + size))
                offset += size
            }
        }
        try readSets(Int(data.byte(at: 5) & 31), type: 7)
        guard offset < data.count else { throw FLVError.invalidAVC }
        let count = Int(data.byte(at: offset))
        offset += 1
        try readSets(count, type: 8)
        var description: CMFormatDescription?
        let status: OSStatus = data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            let pointers = ranges.map { UnsafePointer(base.advanced(by: $0.lowerBound)) }
            let sizes = ranges.map(\.count)
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: ranges.count,
                parameterSetPointers: pointers,
                parameterSetSizes: sizes,
                nalUnitHeaderLength: Int32(length),
                formatDescriptionOut: &description
            )
        }
        try check(status)
        format = description
        nalLengthSize = length
    }

    private func check(_ status: OSStatus) throws {
        guard status == noErr else { throw FLVError.coreMedia(status) }
    }
}
