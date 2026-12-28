import Accelerate
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Top-level alias matching cross-module callers using either `DecodedPCM` or `PCMConverter.DecodedPCM`.
typealias DecodedPCM = PCMConverter.DecodedPCM

/// Universal, lock-protected, scratch-reusing Linear PCM decoder/encoder and sync-tone generator.
///
/// Supports 16-bit signed int, 24-bit packed int (3 B/sample) and 24-bit-in-32-bit-container
/// (4 B/sample, respecting `kAudioFormatFlagIsAlignedHigh`), 32-bit signed int, 32-bit float,
/// and 64-bit float, in both little-endian and big-endian, interleaved and non-interleaved layouts.
final class PCMConverter: @unchecked Sendable {
    struct DecodedPCM: Sendable, Equatable {
        /// Planar samples `channels[ch][frame]`, normalized to `-1...1` (float inputs preserve >0 dBFS peaks; non-finite values become 0).
        var channels: [[Float]]
        var sampleRate: Double
        var frameCount: Int
        var channelCount: Int
        var sourceBitDepth: Int
    }

    /// Canonical axis documentation written into `audio/info.json` (`foa_axis_note`).
    static let foaAxisNote: String =
        "ACN/SN3D [W, Y, Z, X]; +X faces the capture port's sourceDevicePosition (back/room by default, front/face when sourceFacingFront is true). Virtual cardioids: back = (W + sign*X)*0.5, front = (W - sign*X)*0.5, where sign = (flipX != sourceFacingFront) ? -1 : 1. Toggle foaFlipX if a directional clap test shows front/back swapped."

    private let lock = NSLock()
    private var ablScratch: UnsafeMutableRawPointer?
    private var ablScratchCapacity: Int = 0
    private var copyScratch = Data()
    private var channelScratch: [[Float]] = []

    private static let ablBuffersOffset: Int = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) ?? 8
    private static let audioBufferStride: Int = MemoryLayout<AudioBuffer>.stride

    init() {}

    deinit {
        ablScratch?.deallocate()
    }

    // MARK: - Decoding

    /// Decodes a Linear PCM `CMSampleBuffer` (including multi-buffer non-interleaved buffers) into planar `Float`.
    func decode(_ sampleBuffer: CMSampleBuffer) -> DecodedPCM? {
        guard CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let frameCount = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              frameCount > 0,
              asbd.mChannelsPerFrame > 0,
              asbd.mChannelsPerFrame <= 64,
              asbd.mSampleRate > 0,
              asbd.mSampleRate.isFinite else {
            return nil
        }

        lock.lock()
        defer { lock.unlock() }

        let flags = UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let expectedBuffers = isNonInterleaved ? Int(asbd.mChannelsPerFrame) : 1
        let minABLSize = max(
            MemoryLayout<AudioBufferList>.size,
            Self.ablBuffersOffset + expectedBuffers * Self.audioBufferStride
        )

        var neededSize = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: flags,
            blockBufferOut: nil
        )
        let targetSize = (probeStatus == noErr && neededSize > 0) ? max(neededSize, minABLSize) : minABLSize
        guard var rawABL = ensureABLScratchLocked(byteCount: targetSize) else { return nil }
        memset(rawABL, 0, targetSize)

        var blockBuffer: CMBlockBuffer?
        var ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
        var status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: ablPtr,
            bufferListSize: ablScratchCapacity,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: flags,
            blockBufferOut: &blockBuffer
        )

        if status == kCMSampleBufferError_ArrayTooSmall, neededSize > ablScratchCapacity {
            guard let grown = ensureABLScratchLocked(byteCount: neededSize) else { return nil }
            rawABL = grown
            memset(rawABL, 0, neededSize)
            ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
            blockBuffer = nil
            status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: &neededSize,
                bufferListOut: ablPtr,
                bufferListSize: ablScratchCapacity,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: flags,
                blockBufferOut: &blockBuffer
            )
        }

        if status == noErr {
            return withExtendedLifetime(blockBuffer) {
                decodeLocked(audioBufferList: UnsafePointer(ablPtr), asbd: asbd, frameCount: frameCount)
            }
        }

        // Fallback: copy PCM bytes into our own scratch AudioBufferList.
        return decodeViaCopyLocked(sampleBuffer: sampleBuffer, asbd: asbd, frameCount: frameCount)
    }

    /// Decodes a Linear PCM `AudioBufferList` described by `asbd` into planar `Float`.
    func decode(
        audioBufferList: UnsafePointer<AudioBufferList>,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> DecodedPCM? {
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              frameCount > 0,
              asbd.mChannelsPerFrame > 0,
              asbd.mChannelsPerFrame <= 64,
              asbd.mSampleRate > 0,
              asbd.mSampleRate.isFinite else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return decodeLocked(audioBufferList: audioBufferList, asbd: asbd, frameCount: frameCount)
    }

    private func ensureABLScratchLocked(byteCount: Int) -> UnsafeMutableRawPointer? {
        guard byteCount > 0 else { return nil }
        if byteCount <= ablScratchCapacity, let existing = ablScratch {
            return existing
        }
        let aligned = max(byteCount, 64)
        ablScratch?.deallocate()
        let ptr = UnsafeMutableRawPointer.allocate(
            byteCount: aligned,
            alignment: max(16, MemoryLayout<AudioBufferList>.alignment)
        )
        ablScratch = ptr
        ablScratchCapacity = aligned
        return ptr
    }

    private func decodeViaCopyLocked(
        sampleBuffer: CMSampleBuffer,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> DecodedPCM? {
        guard frameCount <= Int(Int32.max) else { return nil }
        let channels = Int(asbd.mChannelsPerFrame)
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bufferCount = isNonInterleaved ? channels : 1
        let fallbackBytesPerSample = max(1, (Int(asbd.mBitsPerChannel) + 7) / 8)
        let bytesPerFrame = asbd.mBytesPerFrame > 0
            ? Int(asbd.mBytesPerFrame)
            : (isNonInterleaved ? fallbackBytesPerSample : fallbackBytesPerSample * channels)
        let (bytesPerBuffer, bufOverflow) = bytesPerFrame.multipliedReportingOverflow(by: frameCount)
        let (totalBytes, totalOverflow) = bytesPerBuffer.multipliedReportingOverflow(by: bufferCount)
        guard !bufOverflow,
              !totalOverflow,
              bytesPerBuffer > 0,
              bytesPerBuffer <= Int(UInt32.max) else {
            return nil
        }

        let ablBytes = max(
            MemoryLayout<AudioBufferList>.size,
            Self.ablBuffersOffset + bufferCount * Self.audioBufferStride
        )
        guard let rawABL = ensureABLScratchLocked(byteCount: ablBytes) else { return nil }
        memset(rawABL, 0, ablBytes)

        if copyScratch.count < totalBytes {
            copyScratch.count = totalBytes
        }

        return copyScratch.withUnsafeMutableBytes { rawData -> DecodedPCM? in
            guard let base = rawData.baseAddress else { return nil }
            rawABL.storeBytes(of: UInt32(bufferCount), toByteOffset: 0, as: UInt32.self)
            let chPerBuf = UInt32(isNonInterleaved ? 1 : channels)
            for i in 0..<bufferCount {
                let buf = AudioBuffer(
                    mNumberChannels: chPerBuf,
                    mDataByteSize: UInt32(bytesPerBuffer),
                    mData: base.advanced(by: i * bytesPerBuffer)
                )
                rawABL.storeBytes(
                    of: buf,
                    toByteOffset: Self.ablBuffersOffset + i * Self.audioBufferStride,
                    as: AudioBuffer.self
                )
            }
            let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
            let copyStatus = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                sampleBuffer,
                at: 0,
                frameCount: Int32(frameCount),
                into: ablPtr
            )
            guard copyStatus == noErr else { return nil }
            return decodeLocked(audioBufferList: UnsafePointer(ablPtr), asbd: asbd, frameCount: frameCount)
        }
    }

    private func decodeLocked(
        audioBufferList: UnsafePointer<AudioBufferList>,
        asbd: AudioStreamBasicDescription,
        frameCount: Int
    ) -> DecodedPCM? {
        let flags = asbd.mFormatFlags
        let isFloat = (flags & kAudioFormatFlagIsFloat) != 0
        let isBigEndian = (flags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
        let isAlignedHigh = (flags & kAudioFormatFlagIsAlignedHigh) != 0
        let isSignedInt = (flags & kAudioFormatFlagIsSignedInteger) != 0
        let bits = Int(asbd.mBitsPerChannel)
        let channels = Int(asbd.mChannelsPerFrame)
        let rawBytesPerFrame = Int(asbd.mBytesPerFrame)

        let rawABL = UnsafeRawPointer(audioBufferList)
        let numBuffers = Int(audioBufferList.pointee.mNumberBuffers)
        guard numBuffers > 0 else { return nil }

        func buffer(at index: Int) -> AudioBuffer {
            rawABL.load(
                fromByteOffset: Self.ablBuffersOffset + index * Self.audioBufferStride,
                as: AudioBuffer.self
            )
        }

        let minSampleBytes = (bits + 7) / 8
        guard minSampleBytes > 0 else { return nil }

        let bytesPerSample: Int
        let frameStride: Int
        if isNonInterleaved {
            bytesPerSample = rawBytesPerFrame > 0 ? rawBytesPerFrame : minSampleBytes
            frameStride = bytesPerSample
        } else {
            if rawBytesPerFrame > 0 {
                guard rawBytesPerFrame >= channels * minSampleBytes else { return nil }
                bytesPerSample = rawBytesPerFrame / channels
                frameStride = rawBytesPerFrame
            } else {
                bytesPerSample = minSampleBytes
                frameStride = minSampleBytes * channels
            }
        }

        guard Self.isSupportedFormat(isFloat: isFloat, bits: bits, bytesPerSample: bytesPerSample) else {
            return nil
        }

        if isNonInterleaved {
            if numBuffers >= channels {
                var actualFrames = frameCount
                for ch in 0..<channels {
                    let b = buffer(at: ch)
                    guard b.mData != nil else { return nil }
                    actualFrames = min(actualFrames, Int(b.mDataByteSize) / frameStride)
                }
                guard actualFrames > 0 else { return nil }
                prepareChannelScratchLocked(channels: channels, frames: actualFrames)
                for ch in 0..<channels {
                    guard let src = buffer(at: ch).mData else { return nil }
                    channelScratch[ch].withUnsafeMutableBufferPointer { dst in
                        guard let dstBase = dst.baseAddress else { return }
                        Self.decodeStrided(
                            src: UnsafeRawPointer(src),
                            byteStride: frameStride,
                            frames: actualFrames,
                            isFloat: isFloat,
                            isSignedInt: isSignedInt,
                            isBigEndian: isBigEndian,
                            isAlignedHigh: isAlignedHigh,
                            bits: bits,
                            bytesPerSample: bytesPerSample,
                            dst: dstBase
                        )
                    }
                }
                return DecodedPCM(
                    channels: channelScratch,
                    sampleRate: asbd.mSampleRate,
                    frameCount: actualFrames,
                    channelCount: channels,
                    sourceBitDepth: bits
                )
            } else if numBuffers == 1 {
                // Contiguous planar fallback: all channel planes packed sequentially in buffer 0.
                let b = buffer(at: 0)
                guard let src = b.mData else { return nil }
                let planeBytes = frameCount * frameStride
                guard Int(b.mDataByteSize) >= planeBytes * channels else { return nil }
                prepareChannelScratchLocked(channels: channels, frames: frameCount)
                let srcRaw = UnsafeRawPointer(src)
                for ch in 0..<channels {
                    channelScratch[ch].withUnsafeMutableBufferPointer { dst in
                        guard let dstBase = dst.baseAddress else { return }
                        Self.decodeStrided(
                            src: srcRaw.advanced(by: ch * planeBytes),
                            byteStride: frameStride,
                            frames: frameCount,
                            isFloat: isFloat,
                            isSignedInt: isSignedInt,
                            isBigEndian: isBigEndian,
                            isAlignedHigh: isAlignedHigh,
                            bits: bits,
                            bytesPerSample: bytesPerSample,
                            dst: dstBase
                        )
                    }
                }
                return DecodedPCM(
                    channels: channelScratch,
                    sampleRate: asbd.mSampleRate,
                    frameCount: frameCount,
                    channelCount: channels,
                    sourceBitDepth: bits
                )
            } else {
                return nil
            }
        } else {
            let b = buffer(at: 0)
            guard let src = b.mData else { return nil }
            let actualFrames = min(frameCount, Int(b.mDataByteSize) / frameStride)
            guard actualFrames > 0 else { return nil }
            prepareChannelScratchLocked(channels: channels, frames: actualFrames)
            let srcRaw = UnsafeRawPointer(src)
            for ch in 0..<channels {
                let chSrc = srcRaw.advanced(by: ch * bytesPerSample)
                channelScratch[ch].withUnsafeMutableBufferPointer { dst in
                    guard let dstBase = dst.baseAddress else { return }
                    Self.decodeStrided(
                        src: chSrc,
                        byteStride: frameStride,
                        frames: actualFrames,
                        isFloat: isFloat,
                        isSignedInt: isSignedInt,
                        isBigEndian: isBigEndian,
                        isAlignedHigh: isAlignedHigh,
                        bits: bits,
                        bytesPerSample: bytesPerSample,
                        dst: dstBase
                    )
                }
            }
            return DecodedPCM(
                channels: channelScratch,
                sampleRate: asbd.mSampleRate,
                frameCount: actualFrames,
                channelCount: channels,
                sourceBitDepth: bits
            )
        }
    }

    private func prepareChannelScratchLocked(channels: Int, frames: Int) {
        if channelScratch.count != channels {
            channelScratch = (0..<channels).map { _ in [Float](repeating: 0, count: frames) }
            return
        }
        for ch in 0..<channels {
            if channelScratch[ch].count != frames {
                if channelScratch[ch].count > frames {
                    channelScratch[ch].removeLast(channelScratch[ch].count - frames)
                } else {
                    channelScratch[ch].append(contentsOf: repeatElement(0, count: frames - channelScratch[ch].count))
                }
            }
        }
    }

    private static func isSupportedFormat(isFloat: Bool, bits: Int, bytesPerSample: Int) -> Bool {
        if isFloat {
            return (bits == 32 && bytesPerSample >= 4) || (bits == 64 && bytesPerSample >= 8)
        }
        switch bits {
        case 8: return bytesPerSample >= 1
        case 16: return bytesPerSample == 2 || bytesPerSample == 4
        case 24: return bytesPerSample == 3 || bytesPerSample == 4
        case 32: return bytesPerSample >= 4
        default: return false
        }
    }

    private static func decodeStrided(
        src: UnsafeRawPointer,
        byteStride: Int,
        frames: Int,
        isFloat: Bool,
        isSignedInt: Bool,
        isBigEndian: Bool,
        isAlignedHigh: Bool,
        bits: Int,
        bytesPerSample: Int,
        dst: UnsafeMutablePointer<Float>
    ) {
        if isFloat {
            if bits == 32 {
                if !isBigEndian && byteStride == 4 {
                    memcpy(dst, src, frames * 4)
                    for i in 0..<frames where !dst[i].isFinite {
                        dst[i] = 0
                    }
                } else if !isBigEndian {
                    var off = 0
                    for i in 0..<frames {
                        let u = UInt32(littleEndian: src.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                        let v = Float(bitPattern: u)
                        dst[i] = v.isFinite ? v : 0
                        off += byteStride
                    }
                } else {
                    var off = 0
                    for i in 0..<frames {
                        let u = UInt32(bigEndian: src.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                        let v = Float(bitPattern: u)
                        dst[i] = v.isFinite ? v : 0
                        off += byteStride
                    }
                }
            } else {
                // 64-bit IEEE float
                var off = 0
                for i in 0..<frames {
                    let raw = src.loadUnaligned(fromByteOffset: off, as: UInt64.self)
                    let u = isBigEndian ? UInt64(bigEndian: raw) : UInt64(littleEndian: raw)
                    let d = Double(bitPattern: u)
                    let v = Float(d)
                    dst[i] = v.isFinite ? v : 0
                    off += byteStride
                }
            }
            return
        }

        switch bits {
        case 8:
            var off = 0
            let inv: Float = 1.0 / 128.0
            for i in 0..<frames {
                let b = src.load(fromByteOffset: off, as: UInt8.self)
                if isSignedInt {
                    dst[i] = Float(Int8(bitPattern: b)) * inv
                } else {
                    dst[i] = (Float(b) - 128.0) * inv
                }
                off += byteStride
            }

        case 16:
            let inv: Float = 1.0 / 32_768.0
            if bytesPerSample == 2 {
                if !isBigEndian && byteStride == 2 && (Int(bitPattern: src) & 1) == 0 {
                    let i16 = src.assumingMemoryBound(to: Int16.self)
                    vDSP_vflt16(i16, 1, dst, 1, vDSP_Length(frames))
                    var scale = inv
                    vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(frames))
                } else {
                    var off = 0
                    for i in 0..<frames {
                        let raw = src.loadUnaligned(fromByteOffset: off, as: UInt16.self)
                        let u = isBigEndian ? UInt16(bigEndian: raw) : UInt16(littleEndian: raw)
                        dst[i] = Float(Int16(bitPattern: u)) * inv
                        off += byteStride
                    }
                }
            } else {
                // 16-bit sample inside a 32-bit container.
                var off = 0
                for i in 0..<frames {
                    let raw = src.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                    let u = isBigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
                    let signed: Int32 = isAlignedHigh
                        ? (Int32(bitPattern: u) >> 16)
                        : (Int32(bitPattern: u << 16) >> 16)
                    dst[i] = Float(signed) * inv
                    off += byteStride
                }
            }

        case 24:
            // 2^23 = 8,388,608 is exact in IEEE-754 Float.
            let inv: Float = 1.0 / 8_388_608.0
            if bytesPerSample == 3 {
                var off = 0
                if !isBigEndian {
                    for i in 0..<frames {
                        let b0 = UInt32(src.load(fromByteOffset: off, as: UInt8.self))
                        let b1 = UInt32(src.load(fromByteOffset: off + 1, as: UInt8.self))
                        let b2 = UInt32(src.load(fromByteOffset: off + 2, as: UInt8.self))
                        let u = b0 | (b1 << 8) | (b2 << 16)
                        let signed = Int32(bitPattern: u << 8) >> 8
                        dst[i] = Float(signed) * inv
                        off += byteStride
                    }
                } else {
                    for i in 0..<frames {
                        let b0 = UInt32(src.load(fromByteOffset: off, as: UInt8.self))
                        let b1 = UInt32(src.load(fromByteOffset: off + 1, as: UInt8.self))
                        let b2 = UInt32(src.load(fromByteOffset: off + 2, as: UInt8.self))
                        let u = (b0 << 16) | (b1 << 8) | b2
                        let signed = Int32(bitPattern: u << 8) >> 8
                        dst[i] = Float(signed) * inv
                        off += byteStride
                    }
                }
            } else {
                // 24-bit sample inside a 32-bit container.
                var off = 0
                for i in 0..<frames {
                    let raw = src.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                    let u = isBigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
                    let signed: Int32 = isAlignedHigh
                        ? (Int32(bitPattern: u) >> 8)
                        : (Int32(bitPattern: u << 8) >> 8)
                    dst[i] = Float(signed) * inv
                    off += byteStride
                }
            }

        case 32:
            let inv = 1.0 / 2_147_483_648.0
            if !isBigEndian && byteStride == 4 && (Int(bitPattern: src) & 3) == 0 {
                let i32 = src.assumingMemoryBound(to: Int32.self)
                vDSP_vflt32(i32, 1, dst, 1, vDSP_Length(frames))
                var scale = Float(inv)
                vDSP_vsmul(dst, 1, &scale, dst, 1, vDSP_Length(frames))
            } else {
                var off = 0
                for i in 0..<frames {
                    let raw = src.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                    let u = isBigEndian ? UInt32(bigEndian: raw) : UInt32(littleEndian: raw)
                    dst[i] = Float(Double(Int32(bitPattern: u)) * inv)
                    off += byteStride
                }
            }

        default:
            break
        }
    }

    // MARK: - First-Order Ambisonics (ACN / SN3D)

    /// Decodes 4-channel FOA ACN/SN3D `[W, Y, Z, X]` into opposite-facing virtual cardioids.
    ///
    /// With default back-facing capture (`sourceFacingFront == false`, `flipX == false`),
    /// `back = (W + X) * 0.5` and `front = (W - X) * 0.5`.
    static func decodeFOACardioids(
        channels: [[Float]],
        flipX: Bool,
        sourceFacingFront: Bool = false
    ) -> (front: [Float], back: [Float])? {
        guard channels.count >= 4 else { return nil }
        let n = min(min(channels[0].count, channels[1].count), min(channels[2].count, channels[3].count))
        guard n > 0 else { return nil }

        let sign: Float = (flipX != sourceFacingFront) ? -1.0 : 1.0
        var front = [Float](repeating: 0, count: n)
        var back = [Float](repeating: 0, count: n)

        channels[0].withUnsafeBufferPointer { wBuf in
            channels[3].withUnsafeBufferPointer { xBuf in
                front.withUnsafeMutableBufferPointer { fBuf in
                    back.withUnsafeMutableBufferPointer { bBuf in
                        guard let w = wBuf.baseAddress,
                              let x = xBuf.baseAddress,
                              let f = fBuf.baseAddress,
                              let b = bBuf.baseAddress else { return }
                        var posSign = sign
                        var negSign = -sign
                        var half: Float = 0.5
                        let len = vDSP_Length(n)
                        // back = (W + sign * X) * 0.5
                        vDSP_vsma(x, 1, &posSign, w, 1, b, 1, len)
                        vDSP_vsmul(b, 1, &half, b, 1, len)
                        // front = (W - sign * X) * 0.5
                        vDSP_vsma(x, 1, &negSign, w, 1, f, 1, len)
                        vDSP_vsmul(f, 1, &half, f, 1, len)
                    }
                }
            }
        }
        return (front: front, back: back)
    }

    // MARK: - CMSampleBuffer Encoding

    /// Builds an interleaved 24-bit packed LE signed-int or 32-bit native float `CMSampleBuffer`
    /// suitable for appending to `.mov` `AVAssetWriterInput` audio tracks.
    static func makeSampleBuffer(
        channels: [[Float]],
        sampleRate: Double,
        pts: CMTime,
        as24BitInt: Bool = false
    ) -> CMSampleBuffer? {
        let chCount = channels.count
        guard chCount > 0,
              chCount <= 64,
              sampleRate > 0,
              sampleRate.isFinite,
              pts.isValid else {
            return nil
        }
        let frameCount = channels.map(\.count).min() ?? 0
        guard frameCount > 0 else { return nil }

        let bytesPerSample = as24BitInt ? 3 : 4
        let bytesPerFrame = chCount * bytesPerSample
        let (totalBytes, overflow) = frameCount.multipliedReportingOverflow(by: bytesPerFrame)
        guard !overflow, totalBytes > 0 else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: as24BitInt
                ? (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked)
                : kAudioFormatFlagsNativeFloatPacked,
            mBytesPerPacket: UInt32(bytesPerFrame),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerFrame),
            mChannelsPerFrame: UInt32(chCount),
            mBitsPerChannel: as24BitInt ? 24 : 32,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus: OSStatus
        if chCount > 2 {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(chCount)
            layout.mChannelBitmap = AudioChannelBitmap()
            layout.mNumberChannelDescriptions = 0
            fmtStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: MemoryLayout<AudioChannelLayout>.size,
                layout: &layout,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        } else {
            fmtStatus = CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        }
        guard fmtStatus == noErr, let formatDesc else { return nil }

        var blockBuffer: CMBlockBuffer?
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalBytes,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalBytes,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == noErr, let blockBuffer else { return nil }

        var lengthAtOffset = 0
        var totalLength = 0
        var dataPtr: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPtr
        ) == noErr, let dataPtr, lengthAtOffset >= totalBytes else {
            return nil
        }

        let dstRaw = UnsafeMutableRawPointer(dataPtr)
        if as24BitInt {
            let dst = dstRaw.assumingMemoryBound(to: UInt8.self)
            var outIdx = 0
            for f in 0..<frameCount {
                for ch in 0..<chCount {
                    let s = channels[ch][f]
                    let u = quantize24BitLE(s)
                    dst[outIdx] = UInt8(truncatingIfNeeded: u)
                    dst[outIdx + 1] = UInt8(truncatingIfNeeded: u >> 8)
                    dst[outIdx + 2] = UInt8(truncatingIfNeeded: u >> 16)
                    outIdx += 3
                }
            }
        } else if chCount == 1 {
            channels[0].withUnsafeBufferPointer { src in
                guard let base = src.baseAddress else { return }
                let dst = dstRaw.assumingMemoryBound(to: Float.self)
                memcpy(dst, base, totalBytes)
                for i in 0..<frameCount where !dst[i].isFinite {
                    dst[i] = 0
                }
            }
        } else {
            let dst = dstRaw.assumingMemoryBound(to: Float.self)
            var outIdx = 0
            for f in 0..<frameCount {
                for ch in 0..<chCount {
                    let s = channels[ch][f]
                    dst[outIdx] = s.isFinite ? s : 0
                    outIdx += 1
                }
            }
        }

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: CMItemCount(frameCount),
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
    }

    /// Builds a mono 32-bit float `CMSampleBuffer` at `pts`.
    static func makeMonoSampleBuffer(_ samples: [Float], sampleRate: Double, pts: CMTime) -> CMSampleBuffer? {
        makeSampleBuffer(channels: [samples], sampleRate: sampleRate, pts: pts, as24BitInt: false)
    }

    /// Quantizes a normalized sample to signed 24-bit two's complement stored in the low 24 bits of `UInt32`.
    @inline(__always)
    static func quantize24BitLE(_ sample: Float) -> UInt32 {
        guard sample.isFinite else { return 0 }
        let clamped = max(-1.0, min(1.0, Double(sample)))
        let scaled = (clamped * 8_388_608.0).rounded()
        let bounded = max(-8_388_608.0, min(8_388_607.0, scaled))
        return UInt32(bitPattern: Int32(bounded))
    }

    /// Quantizes a normalized sample to signed 16-bit two's complement.
    @inline(__always)
    static func quantize16Bit(_ sample: Float) -> Int16 {
        guard sample.isFinite else { return 0 }
        let clamped = max(-1.0, min(1.0, Double(sample)))
        let scaled = (clamped * 32_768.0).rounded()
        let bounded = max(-32_768.0, min(32_767.0, scaled))
        return Int16(bounded)
    }

    // MARK: - Sync Tones

    /// Generates the 0.35 s 1→6 kHz linear sweep with raised-cosine fades:
    /// `0.5 * (1 - cos(.pi * t / fadeS))`.
    static func makeChirpSamples(
        sampleRate: Double = 48_000,
        duration: Double = 0.35,
        f0: Double = 1000,
        f1: Double = 6000,
        fadeS: Double = 0.01,
        amplitude: Float = 0.8
    ) -> [Float] {
        guard sampleRate > 0, sampleRate.isFinite,
              duration > 0, duration.isFinite,
              f0.isFinite, f1.isFinite,
              amplitude.isFinite else {
            return []
        }
        let count = max(1, Int((sampleRate * duration).rounded()))
        let k = (f1 - f0) / duration
        let fade = max(0.0, min(fadeS.isFinite ? fadeS : 0.0, duration * 0.5))
        let amp = Double(amplitude)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let tail = Double(count - 1 - i) / sampleRate
            let edge = min(t, tail)
            let env: Double = (fade > 0 && edge < fade)
                ? 0.5 * (1.0 - cos(.pi * edge / fade))
                : 1.0
            let phase = 2.0 * .pi * (f0 * t + 0.5 * k * t * t)
            out[i] = Float(sin(phase) * env * amp)
        }
        return out
    }

    /// Generates a 1-frame 1 kHz sync pop with a 1 ms raised-cosine fade-in/out.
    static func makePopSamples(
        sampleRate: Double = 48_000,
        fps: Double = 30,
        freqHz: Double = 1000,
        amplitude: Float = 0.8
    ) -> [Float] {
        guard sampleRate > 0, sampleRate.isFinite,
              freqHz > 0, freqHz.isFinite,
              amplitude.isFinite else {
            return []
        }
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 30.0
        let duration = 1.0 / safeFPS
        let count = max(1, Int((sampleRate * duration).rounded()))
        let fade = min(0.001, duration * 0.25)
        let amp = Double(amplitude)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let t = Double(i) / sampleRate
            let tail = Double(count - 1 - i) / sampleRate
            let edge = min(t, tail)
            let env: Double = (fade > 0 && edge < fade)
                ? 0.5 * (1.0 - cos(.pi * edge / fade))
                : 1.0
            out[i] = Float(sin(2.0 * .pi * freqHz * t) * env * amp)
        }
        return out
    }
}
