import AudioToolbox
import AVFoundation
import CoreAudio
import Darwin
import Foundation

/// Crash-safe streaming uncompressed PCM audio writer on a dedicated serial I/O queue.
///
/// - Uses a canonical RIFF/WAVE PCM `.wav` file for 1–2 channels when `url.pathExtension == "wav"`
///   and `!isFOA`, patching `RIFF` and `data` chunk sizes with `synchronize()` every 2 s and on close.
/// - Uses `AVAudioFile` `.caf` for `.caf`, `channels > 2`, or `isFOA` (writing
///   `kAudioChannelLayoutTag_HOA_ACN_SN3D | 4` when `isFOA && channels == 4`).
final class StreamingWAVWriter: @unchecked Sendable {
    enum WriterError: Swift.Error, LocalizedError {
        case invalidSampleRate(Double)
        case invalidChannelCount(Int)
        case unsupportedBitDepth(Int)
        case createFailed(URL)
        case wavSizeLimitExceeded

        var errorDescription: String? {
            switch self {
            case .invalidSampleRate(let sr): "Invalid audio sample rate: \(sr)"
            case .invalidChannelCount(let ch): "Invalid audio channel count: \(ch)"
            case .unsupportedBitDepth(let bits): "Unsupported PCM bit depth: \(bits) (expected 16, 24, or 32)"
            case .createFailed(let url): "Could not create audio file at \(url.lastPathComponent)"
            case .wavSizeLimitExceeded: "WAV file reached the 4 GiB RIFF size limit"
            }
        }
    }

    let url: URL
    let sampleRate: Double
    let channels: Int
    let bitDepth: Int
    let isFOA: Bool
    let isCAF: Bool

    private static let wavHeaderSize: Int64 = 44
    /// Even upper bound strictly below `UInt32.max - 36` so `riffSize` (`36 + data`) is at most
    /// `0xFFFFFFFE` and never collides with the reserved `0xFFFFFFFF` RF64/unknown-size sentinel.
    private static let maxWAVDataBytes: Int64 = Int64(UInt32.max) - 37
    private static let patchIntervalSeconds: Double = 2.0

    private let queue: DispatchQueue
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let stateLock = NSLock()

    // Protected by `stateLock`.
    private var _framesWritten: Int64 = 0
    private var _bytesWritten: Int64 = 0
    private var _startTHost: Double?
    private var _lastError: Error?
    private var _onError: (@Sendable (Error) -> Void)?
    private var _accepting: Bool = true
    private var _closed: Bool = false

    // Accessed strictly on `queue` (after `init`).
    private var wavHandle: FileHandle?
    private var cafFile: AVAudioFile?
    private var cafScratchBuffer: AVAudioPCMBuffer?
    private var encodeScratch = Data()
    private var dataBytesOnDisk: Int64 = 0
    private var dirtySincePatch: Bool = false
    private var ioFailed: Bool = false
    private var lastPatchHost: Double = 0
    private var patchTimer: DispatchSourceTimer?

    init(
        url: URL,
        sampleRate: Double = 48_000,
        channels: Int = 1,
        bitDepth: Int = 24,
        isFOA: Bool = false
    ) throws {
        guard sampleRate > 0, sampleRate.isFinite, sampleRate <= 384_000 else {
            throw WriterError.invalidSampleRate(sampleRate)
        }
        guard channels >= 1, channels <= 64 else {
            throw WriterError.invalidChannelCount(channels)
        }
        guard bitDepth == 16 || bitDepth == 24 || bitDepth == 32 else {
            throw WriterError.unsupportedBitDepth(bitDepth)
        }

        self.url = url
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitDepth = bitDepth
        self.isFOA = isFOA

        let ext = url.pathExtension.lowercased()
        let useCAF = isFOA || channels > 2 || ext != "wav"
        self.isCAF = useCAF

        let q = DispatchQueue(label: "anomaly.witness.wav.\(url.lastPathComponent)", qos: .userInitiated)
        q.setSpecific(key: queueKey, value: 1)
        self.queue = q

        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        if useCAF {
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
            let layoutTag: AudioChannelLayoutTag
            if isFOA && channels == 4 {
                layoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
            } else if channels == 1 {
                layoutTag = kAudioChannelLayoutTag_Mono
            } else if channels == 2 {
                layoutTag = kAudioChannelLayoutTag_Stereo
            } else {
                layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
            }
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = layoutTag
            layout.mChannelBitmap = AudioChannelBitmap()
            layout.mNumberChannelDescriptions = 0
            let layoutData = withUnsafeBytes(of: &layout) { Data($0) }

            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVAudioFileTypeKey: kAudioFileCAFType,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsFloatKey: (bitDepth == 32),
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVChannelLayoutKey: layoutData,
            ]
            self.cafFile = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            self._bytesWritten = 0
        } else {
            let header = Self.makeWAVHeader(
                sampleRate: sampleRate,
                channels: channels,
                bitDepth: bitDepth,
                dataSize: 0
            )
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
            guard fm.createFile(atPath: url.path, contents: header) else {
                throw WriterError.createFailed(url)
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seek(toOffset: UInt64(Self.wavHeaderSize))
            self.wavHandle = handle
            self._bytesWritten = Self.wavHeaderSize
            self.lastPatchHost = ClockSync.hostTimeNow()

            let timer = DispatchSource.makeTimerSource(queue: q)
            timer.schedule(
                deadline: .now() + Self.patchIntervalSeconds,
                repeating: Self.patchIntervalSeconds,
                leeway: .milliseconds(200)
            )
            timer.setEventHandler { [weak self] in
                self?.patchWAVHeaderIfNeededOnQueue(force: false)
            }
            timer.resume()
            self.patchTimer = timer
        }
    }

    deinit {
        closeSync()
    }

    // MARK: - Thread-Safe Properties

    var framesWritten: Int64 {
        stateLock.withLock { _framesWritten }
    }

    var bytesWritten: Int64 {
        stateLock.withLock { _bytesWritten }
    }

    var startTHost: Double? {
        stateLock.withLock { _startTHost }
    }

    var lastError: Error? {
        stateLock.withLock { _lastError }
    }

    /// Optional callback invoked once (outside `stateLock`, on the writer queue) when the first
    /// write/size-limit error is recorded, allowing callers to surface failures mid-take.
    var onError: (@Sendable (Error) -> Void)? {
        get { stateLock.withLock { _onError } }
        set { stateLock.withLock { _onError = newValue } }
    }

    var isClosed: Bool {
        stateLock.withLock { _closed }
    }

    // MARK: - Appending

    /// Enqueues planar normalized `Float` samples (`planar[ch][frame]`) for writing on the serial I/O queue.
    func append(planar: [[Float]], tHost: Double? = nil) {
        guard !planar.isEmpty else { return }
        let frameCount = planar.prefix(channels).map(\.count).min() ?? 0
        guard frameCount > 0 else { return }

        let accepted = stateLock.withLock { () -> Bool in
            guard _accepting else { return false }
            if _startTHost == nil, let tHost, tHost.isFinite {
                _startTHost = tHost
            }
            return true
        }
        guard accepted else { return }

        queue.async { [self] in
            self.writeOnQueue(planar: planar, frameCount: frameCount)
        }
    }

    /// Convenience for appending a single mono channel.
    func append(mono: [Float], tHost: Double? = nil) {
        guard !mono.isEmpty else { return }
        append(planar: [mono], tHost: tHost)
    }

    /// Waits for all previously queued buffers to hit disk, optionally patching & synchronizing the WAV header.
    func flush(sync: Bool = true) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if sync {
                    self.patchWAVHeaderIfNeededOnQueue(force: true)
                }
                cont.resume()
            }
        }
    }

    /// Stops accepting new samples, drains queued writes, patches & syncs headers, and closes the file.
    func close() async {
        stateLock.withLock { _accepting = false }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                self.closeOnQueue()
                cont.resume()
            }
        }
    }

    /// Synchronous counterpart to `close()`. Safe to call from any queue (including `deinit`).
    func closeSync() {
        let alreadyClosed = stateLock.withLock { () -> Bool in
            _accepting = false
            return _closed
        }
        if alreadyClosed { return }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            closeOnQueue()
        } else {
            queue.sync {
                self.closeOnQueue()
            }
        }
    }

    // MARK: - Queue-Confined I/O

    private func writeOnQueue(planar: [[Float]], frameCount: Int) {
        if ioFailed || stateLock.withLock({ _closed }) { return }

        if isCAF {
            writeCAFOnQueue(planar: planar, frameCount: frameCount)
        } else {
            writeWAVOnQueue(planar: planar, frameCount: frameCount)
        }
    }

    private func writeWAVOnQueue(planar: [[Float]], frameCount: Int) {
        guard !ioFailed, let handle = wavHandle else { return }
        let bytesPerSample = bitDepth / 8
        let blockAlign = channels * bytesPerSample
        let remaining = max(0, Self.maxWAVDataBytes - dataBytesOnDisk)
        let maxFrames = Int(min(Int64(frameCount), remaining / Int64(blockAlign)))
        guard maxFrames > 0 else {
            failIOOnQueue(WriterError.wavSizeLimitExceeded)
            return
        }

        let byteCount = maxFrames * blockAlign
        if encodeScratch.count != byteCount {
            encodeScratch.count = byteCount
        }
        encodeScratch.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            Self.encodeInterleavedPCM(
                planar: planar,
                channels: channels,
                frameCount: maxFrames,
                bitDepth: bitDepth,
                into: base
            )
        }

        do {
            try handle.write(contentsOf: encodeScratch)
            dataBytesOnDisk += Int64(byteCount)
            dirtySincePatch = true
            let totalBytes = Self.wavHeaderSize + dataBytesOnDisk
            stateLock.withLock {
                _framesWritten += Int64(maxFrames)
                _bytesWritten = totalBytes
            }
            if maxFrames < frameCount {
                failIOOnQueue(WriterError.wavSizeLimitExceeded)
                patchWAVHeaderIfNeededOnQueue(force: true)
            } else {
                patchWAVHeaderIfNeededOnQueue(force: false)
            }
        } catch {
            failIOOnQueue(error)
            let validEnd = UInt64(Self.wavHeaderSize + dataBytesOnDisk)
            try? handle.truncate(atOffset: validEnd)
            try? handle.seek(toOffset: validEnd)
        }
    }

    private func writeCAFOnQueue(planar: [[Float]], frameCount: Int) {
        guard !ioFailed, let file = cafFile else { return }
        let needed = AVAudioFrameCount(frameCount)
        let buffer: AVAudioPCMBuffer
        if let existing = cafScratchBuffer, existing.frameCapacity >= needed {
            buffer = existing
        } else {
            guard let created = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: max(needed, 4096)
            ) else {
                return
            }
            cafScratchBuffer = created
            buffer = created
        }
        buffer.frameLength = needed
        guard let floatData = buffer.floatChannelData else { return }

        for ch in 0..<channels {
            let dst = floatData[ch]
            if ch < planar.count, planar[ch].count >= frameCount {
                planar[ch].withUnsafeBufferPointer { src in
                    guard let base = src.baseAddress else { return }
                    memcpy(dst, base, frameCount * MemoryLayout<Float>.size)
                }
                for i in 0..<frameCount where !dst[i].isFinite {
                    dst[i] = 0
                }
            } else {
                memset(dst, 0, frameCount * MemoryLayout<Float>.size)
            }
        }

        do {
            try file.write(from: buffer)
            let payloadBytes = Int64(frameCount * channels * (bitDepth / 8))
            dataBytesOnDisk += payloadBytes
            let written = dataBytesOnDisk
            stateLock.withLock {
                _framesWritten += Int64(frameCount)
                _bytesWritten = written
            }
        } catch {
            failIOOnQueue(error)
        }
    }

    private func patchWAVHeaderIfNeededOnQueue(force: Bool) {
        guard let handle = wavHandle else { return }
        if ioFailed && !(force && dirtySincePatch) { return }
        guard dirtySincePatch || force else { return }
        let now = ClockSync.hostTimeNow()
        if !force && (now - lastPatchHost) < Self.patchIntervalSeconds {
            return
        }
        let clampedData = UInt32(min(max(0, dataBytesOnDisk), Self.maxWAVDataBytes))
        let riffSize = UInt32(36) &+ clampedData
        let fd = handle.fileDescriptor
        do {
            // Use POSIX pwrite so header updates never move the append file offset.
            try Self.pwriteUInt32LE(fd: fd, value: riffSize, offset: 4)
            try Self.pwriteUInt32LE(fd: fd, value: clampedData, offset: 40)
            try handle.synchronize()
            dirtySincePatch = false
            lastPatchHost = now
        } catch {
            failIOOnQueue(error)
        }
    }

    private static func pwriteUInt32LE(fd: Int32, value: UInt32, offset: off_t) throws {
        var le = value.littleEndian
        try withUnsafeBytes(of: &le) { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, offset + off_t(written))
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    let code = n < 0 ? Int(errno) : Int(EIO)
                    throw NSError(domain: NSPOSIXErrorDomain, code: code)
                }
            }
        }
    }

    private func closeOnQueue() {
        if stateLock.withLock({ _closed }) { return }

        patchTimer?.cancel()
        patchTimer = nil

        if let handle = wavHandle {
            patchWAVHeaderIfNeededOnQueue(force: true)
            do {
                try handle.close()
            } catch {
                recordError(error)
            }
            wavHandle = nil
            let finalBytes = Self.wavHeaderSize + dataBytesOnDisk
            stateLock.withLock {
                _bytesWritten = finalBytes
                _closed = true
            }
        } else if let file = cafFile {
            file.close()
            cafFile = nil
            cafScratchBuffer = nil
            let diskSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            stateLock.withLock {
                if let diskSize { _bytesWritten = diskSize }
                _closed = true
            }
        } else {
            stateLock.withLock { _closed = true }
        }
    }

    private func failIOOnQueue(_ error: Error) {
        ioFailed = true
        recordError(error, stopAccepting: true)
    }

    private func recordError(_ error: Error, stopAccepting: Bool = false) {
        let (shouldLog, callback) = stateLock.withLock { () -> (Bool, (@Sendable (Error) -> Void)?) in
            if stopAccepting {
                _accepting = false
            }
            guard _lastError == nil else { return (false, nil) }
            _lastError = error
            return (true, _onError)
        }
        if shouldLog {
            AppLogger.error("wav", "write error on \(url.lastPathComponent): \(error.localizedDescription)")
            callback?(error)
        }
    }

    // MARK: - One-Shot WAV Encoding

    /// Builds a complete in-memory RIFF/WAVE PCM `Data` (16-bit int, 24-bit int, or 32-bit IEEE float).
    static func makeWAVData(
        planar: [[Float]],
        sampleRate: Double = 48_000,
        bitDepth: Int = 24
    ) throws -> Data {
        guard sampleRate > 0, sampleRate.isFinite, sampleRate <= 384_000 else {
            throw WriterError.invalidSampleRate(sampleRate)
        }
        let channels = planar.count
        guard channels >= 1, channels <= 64 else {
            throw WriterError.invalidChannelCount(channels)
        }
        guard bitDepth == 16 || bitDepth == 24 || bitDepth == 32 else {
            throw WriterError.unsupportedBitDepth(bitDepth)
        }
        let frameCount = planar.map(\.count).min() ?? 0
        let blockAlign = channels * (bitDepth / 8)
        let dataBytes64 = Int64(frameCount) * Int64(blockAlign)
        guard dataBytes64 <= maxWAVDataBytes else {
            throw WriterError.wavSizeLimitExceeded
        }
        let dataBytes = Int(dataBytes64)
        var out = Data(count: Int(wavHeaderSize) + dataBytes)
        let header = makeWAVHeader(
            sampleRate: sampleRate,
            channels: channels,
            bitDepth: bitDepth,
            dataSize: UInt32(dataBytes)
        )
        out.replaceSubrange(0..<Int(wavHeaderSize), with: header)
        if dataBytes > 0 {
            out.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                encodeInterleavedPCM(
                    planar: planar,
                    channels: channels,
                    frameCount: frameCount,
                    bitDepth: bitDepth,
                    into: base.advanced(by: Int(wavHeaderSize))
                )
            }
        }
        return out
    }

    /// Convenience one-shot writer for 1–2 ch `.wav` (atomic) or `.caf` / >2 ch audio.
    static func writeWAV(
        url: URL,
        planar: [[Float]],
        sampleRate: Double = 48_000,
        bitDepth: Int = 24
    ) throws {
        guard !planar.isEmpty else {
            throw WriterError.invalidChannelCount(0)
        }
        let ext = url.pathExtension.lowercased()
        if ext == "wav" && planar.count <= 2 {
            let data = try makeWAVData(planar: planar, sampleRate: sampleRate, bitDepth: bitDepth)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return
        }
        let writer = try StreamingWAVWriter(
            url: url,
            sampleRate: sampleRate,
            channels: planar.count,
            bitDepth: bitDepth,
            isFOA: false
        )
        writer.append(planar: planar)
        writer.closeSync()
        if let err = writer.lastError {
            throw err
        }
    }

    // MARK: - Crash Recovery

    /// Inspects and repairs a RIFF/WAVE PCM or IEEE-float file whose `RIFF`/`data` sizes are stale
    /// or whose trailing frame is incomplete (supports arbitrary non-44-byte headers with extra chunks).
    ///
    /// - Returns: `true` if the file was truncated and/or patched, `false` if already valid or not a valid RIFF/WAVE PCM file.
    @discardableResult
    static func repairWAVHeader(at url: URL) throws -> Bool {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 44 else { return false }

        try handle.seek(toOffset: 0)
        guard let top = try handle.read(upToCount: 12), top.count == 12 else { return false }
        guard fourCC(top, at: 0) == "RIFF", fourCC(top, at: 8) == "WAVE" else { return false }
        let storedRiffSize = readU32LE(top, at: 4)

        var offset: UInt64 = 12
        var foundFmt = false
        var blockAlign: UInt16 = 0
        var dataChunkOffset: UInt64?
        var storedDataSize: UInt32 = 0
        var dataPayloadOffset: UInt64 = 0

        while offset + 8 <= fileSize {
            try handle.seek(toOffset: offset)
            guard let hdr = try handle.read(upToCount: 8), hdr.count == 8 else { return false }
            guard isPrintableFourCC(hdr, at: 0) else { return false }
            let id = fourCC(hdr, at: 0)
            let chunkSize = readU32LE(hdr, at: 4)
            let payloadOffset = offset + 8

            if id == "fmt " {
                guard chunkSize >= 16, payloadOffset + UInt64(chunkSize) <= fileSize else { return false }
                let readLen = min(Int(chunkSize), 40)
                guard let fmt = try handle.read(upToCount: readLen), fmt.count >= 16 else { return false }
                let audioFormat = readU16LE(fmt, at: 0)
                let numChannels = readU16LE(fmt, at: 2)
                let sampleRate = readU32LE(fmt, at: 4)
                let align = readU16LE(fmt, at: 12)
                let bitsPerSample = readU16LE(fmt, at: 14)

                let isSupportedFormat: Bool
                if audioFormat == 1 || audioFormat == 3 {
                    isSupportedFormat = true
                } else if audioFormat == 0xFFFE, fmt.count >= 40 {
                    // WAVEFORMATEXTENSIBLE: SubFormat GUID starts at byte 24; first UInt16 is 1 (PCM) or 3 (float).
                    let subTag = readU16LE(fmt, at: 24)
                    isSupportedFormat = (subTag == 1 || subTag == 3)
                } else {
                    isSupportedFormat = false
                }
                guard isSupportedFormat,
                      numChannels > 0,
                      sampleRate > 0,
                      bitsPerSample > 0,
                      align > 0 else {
                    return false
                }
                let minAlign = UInt32(numChannels) * UInt32((Int(bitsPerSample) + 7) / 8)
                guard UInt32(align) >= minAlign else { return false }

                blockAlign = align
                foundFmt = true
            } else if id == "data" {
                dataChunkOffset = offset
                storedDataSize = chunkSize
                dataPayloadOffset = payloadOffset
                break
            }

            let padded = UInt64(chunkSize) + (UInt64(chunkSize) & 1)
            let (next, overflow) = payloadOffset.addingReportingOverflow(padded)
            guard !overflow, next <= fileSize else { return false }
            offset = next
        }

        guard foundFmt, let dataOffset = dataChunkOffset, blockAlign > 0 else {
            return false
        }

        // Preserve already-valid WAVs, including odd-length `data` chunks with a 1-byte RIFF pad
        // and files carrying valid trailing metadata chunks (e.g. LIST/INFO, JUNK, id3 ).
        let align64 = UInt64(blockAlign)
        if UInt64(storedRiffSize) == fileSize - 8,
           UInt64(storedDataSize) % align64 == 0 {
            let exactEnd = dataPayloadOffset + UInt64(storedDataSize)
            let paddedEnd = exactEnd + (UInt64(storedDataSize) & 1)
            if exactEnd == fileSize || paddedEnd == fileSize {
                return false
            }
            if storedDataSize > 0, paddedEnd < fileSize,
               try hasValidTrailingChunks(handle: handle, from: paddedEnd, fileSize: fileSize) {
                return false
            }
        }

        let rawPayload = fileSize - dataPayloadOffset
        let remainder = rawPayload % align64
        let alignedPayload = rawPayload - remainder
        let targetFileSize = dataPayloadOffset + alignedPayload

        guard targetFileSize >= 8,
              targetFileSize - 8 < UInt64(UInt32.max),
              alignedPayload < UInt64(UInt32.max) else {
            return false
        }

        let expectedRiffSize = UInt32(targetFileSize - 8)
        let expectedDataSize = UInt32(alignedPayload)
        var modified = false

        if remainder > 0 {
            try handle.truncate(atOffset: targetFileSize)
            modified = true
        }
        if storedRiffSize != expectedRiffSize {
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: leBytes(expectedRiffSize))
            modified = true
        }
        if storedDataSize != expectedDataSize {
            try handle.seek(toOffset: dataOffset + 4)
            try handle.write(contentsOf: leBytes(expectedDataSize))
            modified = true
        }
        if modified {
            try handle.synchronize()
        }
        return modified
    }

    private static func hasValidTrailingChunks(
        handle: FileHandle,
        from startOffset: UInt64,
        fileSize: UInt64
    ) throws -> Bool {
        var cur = startOffset
        var count = 0
        while cur < fileSize {
            guard cur + 8 <= fileSize, count < 64 else { return false }
            try handle.seek(toOffset: cur)
            guard let hdr = try handle.read(upToCount: 8), hdr.count == 8,
                  isPrintableFourCC(hdr, at: 0) else {
                return false
            }
            let sz = UInt64(readU32LE(hdr, at: 4))
            let exact = cur + 8 + sz
            let padded = exact + (sz & 1)
            if exact == fileSize || padded == fileSize {
                return true
            }
            guard padded < fileSize else { return false }
            cur = padded
            count += 1
        }
        return cur == fileSize
    }

    // MARK: - Binary Helpers

    private static func makeWAVHeader(
        sampleRate: Double,
        channels: Int,
        bitDepth: Int,
        dataSize: UInt32
    ) -> Data {
        let audioFormat: UInt16 = (bitDepth == 32) ? 3 : 1 // 3 = IEEE float, 1 = PCM int
        let ch = UInt16(channels)
        let sr = UInt32(max(1, sampleRate.rounded()))
        let bits = UInt16(bitDepth)
        let blockAlign = ch * (bits / 8)
        let byteRate = sr * UInt32(blockAlign)
        let riffSize = UInt32(36) &+ dataSize

        var d = Data(capacity: 44)
        d.append(contentsOf: "RIFF".utf8)
        d.append(leBytes(riffSize))
        d.append(contentsOf: "WAVEfmt ".utf8)
        d.append(leBytes(UInt32(16)))
        d.append(leBytes(audioFormat))
        d.append(leBytes(ch))
        d.append(leBytes(sr))
        d.append(leBytes(byteRate))
        d.append(leBytes(blockAlign))
        d.append(leBytes(bits))
        d.append(contentsOf: "data".utf8)
        d.append(leBytes(dataSize))
        return d
    }

    private static func encodeInterleavedPCM(
        planar: [[Float]],
        channels: Int,
        frameCount: Int,
        bitDepth: Int,
        into dstRaw: UnsafeMutableRawPointer
    ) {
        let dst = dstRaw.assumingMemoryBound(to: UInt8.self)
        let availableChannels = planar.count
        switch bitDepth {
        case 16:
            var off = 0
            for f in 0..<frameCount {
                for ch in 0..<channels {
                    let s: Float = ch < availableChannels ? planar[ch][f] : 0
                    let u = UInt16(bitPattern: PCMConverter.quantize16Bit(s))
                    dst[off] = UInt8(truncatingIfNeeded: u)
                    dst[off + 1] = UInt8(truncatingIfNeeded: u >> 8)
                    off += 2
                }
            }
        case 24:
            var off = 0
            for f in 0..<frameCount {
                for ch in 0..<channels {
                    let s: Float = ch < availableChannels ? planar[ch][f] : 0
                    let u = PCMConverter.quantize24BitLE(s)
                    dst[off] = UInt8(truncatingIfNeeded: u)
                    dst[off + 1] = UInt8(truncatingIfNeeded: u >> 8)
                    dst[off + 2] = UInt8(truncatingIfNeeded: u >> 16)
                    off += 3
                }
            }
        default:
            // 32-bit IEEE float little-endian.
            var off = 0
            for f in 0..<frameCount {
                for ch in 0..<channels {
                    let raw: Float = ch < availableChannels ? planar[ch][f] : 0
                    let s: Float = raw.isFinite ? raw : 0
                    let u = s.bitPattern
                    dst[off] = UInt8(truncatingIfNeeded: u)
                    dst[off + 1] = UInt8(truncatingIfNeeded: u >> 8)
                    dst[off + 2] = UInt8(truncatingIfNeeded: u >> 16)
                    dst[off + 3] = UInt8(truncatingIfNeeded: u >> 24)
                    off += 4
                }
            }
        }
    }

    @inline(__always)
    private static func leBytes<T: FixedWidthInteger>(_ value: T) -> Data {
        var le = value.littleEndian
        return withUnsafeBytes(of: &le) { Data($0) }
    }

    @inline(__always)
    private static func readU16LE(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return UInt16(data[i]) | (UInt16(data[i + 1]) << 8)
    }

    @inline(__always)
    private static func readU32LE(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i])
            | (UInt32(data[i + 1]) << 8)
            | (UInt32(data[i + 2]) << 16)
            | (UInt32(data[i + 3]) << 24)
    }

    private static func isPrintableFourCC(_ data: Data, at offset: Int) -> Bool {
        let i = data.startIndex + offset
        for k in 0..<4 {
            let b = data[i + k]
            if b < 0x20 || b > 0x7E { return false }
        }
        return true
    }

    private static func fourCC(_ data: Data, at offset: Int) -> String {
        let i = data.startIndex + offset
        return String(decoding: data[i..<(i + 4)], as: UTF8.self)
    }
}
